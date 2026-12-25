package com.droiddock.app

import android.app.KeyguardManager
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.PowerManager
import android.os.SystemClock
import android.provider.Settings
import org.json.JSONObject

/**
 * Continue browsing: `{"type":"open-url","url","title"?}` in both directions, behind the `openurl` cap.
 *
 * Phone to Mac: the "Open on Mac" share target ([OpenOnMacActivity]) pulls the first link out of
 * the shared text and sends it. Mac to phone: [openFromMac] opens the link in the phone's browser,
 * or posts a notification to tap when Android will not let a background app start an activity.
 *
 * Both ends validate the same way ([validate] mirrors `open_url.rs` on the Mac, rule for rule, so
 * neither side sends what the other will refuse): http or https only, at most [MAX_BYTES], a real
 * host, no `user@` part, no whitespace or control characters. The link is a WIFI-class message on
 * both sides (it is in neither Bluetooth list), so it never rides Bluetooth.
 */
object OpenUrl {
    /** Advertised in `hello.caps`; the Mac answers with the same cap in `welcome.caps`. */
    const val CAP = "openurl"

    /** Longest link either side accepts. Counted in UTF-8 bytes, which is never looser than characters. */
    const val MAX_BYTES = 2048

    private const val MAX_TITLE = 200
    private const val CHANNEL = "open-url"
    private const val NOTIF_ID = 45

    /** A link that passed [validate]: the text to send or open, and the host to show the user. */
    data class Link(val url: String, val host: String)

    // ── Pure parts (unit-tested) ────────────────────────────────────────────

    /**
     * The link if [raw] is one this feature may open, else null.
     *
     * The host is worked out by hand instead of with a URL class, so that the host shown to the
     * user is the host a browser will really go to. Two disguises are refused outright: a
     * `user@` part (`https://bank.com@evil.example/` goes to evil.example) and a backslash in
     * the authority (a path separator to some browsers, part of the host to others).
     */
    fun validate(raw: String?): Link? {
        val s = raw?.trim().orEmpty()
        if (s.isEmpty() || s.toByteArray(Charsets.UTF_8).size > MAX_BYTES) return null
        if (s.any { it.isWhitespace() || it.isISOControl() }) return null
        val scheme = when {
            s.startsWith("https://", ignoreCase = true) -> "https"
            s.startsWith("http://", ignoreCase = true) -> "http"
            else -> return null
        }
        val rest = s.substring(scheme.length + 3)
        val end = rest.indexOfFirst { it == '/' || it == '?' || it == '#' }.let { if (it < 0) rest.length else it }
        val authority = rest.substring(0, end)
        if (authority.contains('@') || authority.contains('\\')) return null
        val host = hostOf(authority) ?: return null
        // Lower-case scheme, so a receiver that compares the prefix exactly still accepts it.
        return Link("$scheme://$rest", host)
    }

    /** The host out of `host`, `host:port` or `[v6]:port`, lower-cased; null if it is not one. */
    private fun hostOf(authority: String): String? {
        if (authority.startsWith("[")) {
            val close = authority.indexOf(']')
            if (close < 0) return null
            val addr = authority.substring(1, close)
            val after = authority.substring(close + 1)
            val portOk = after.isEmpty() || (after.startsWith(":") && isPort(after.substring(1)))
            val addrOk = addr.isNotEmpty() && addr.all { it.isHex() || it == ':' || it == '.' }
            return if (portOk && addrOk) "[${addr.lowercase()}]" else null
        }
        val colon = authority.lastIndexOf(':')
        val host = if (colon >= 0) {
            if (!isPort(authority.substring(colon + 1))) return null
            authority.substring(0, colon)
        } else authority
        // A trailing dot is a fully qualified name; any other empty label is not a host.
        val labels = host.removeSuffix(".")
        if (labels.isEmpty()) return null
        val labelOk = { l: String -> l.isNotEmpty() && l.all { it.isLetterOrDigit() || it == '-' || it == '_' } }
        if (!labels.split('.').all(labelOk)) return null
        return host.lowercase()
    }

    private fun isPort(p: String): Boolean =
        p.isEmpty() || (p.length <= 5 && p.all { it in '0'..'9' } && p.toInt() <= 65535)

    private fun Char.isHex() = this in '0'..'9' || this in 'a'..'f' || this in 'A'..'F'

    private val CANDIDATE = Regex("""(?:https?://|(?<![\w@./-])www\.)[^\s<>"]+""", RegexOption.IGNORE_CASE)

    /**
     * The first usable link in [text]: what a share sheet hands over is often "Page title https://…"
     * or a sentence ending in a link. A bare `www.` address counts and is opened over https.
     */
    fun firstUrl(text: String?): Link? {
        if (text.isNullOrBlank()) return null
        for (m in CANDIDATE.findAll(text)) {
            val raw = trimTrailing(m.value)
            val candidate = if (raw.startsWith("www.", ignoreCase = true)) "https://$raw" else raw
            validate(candidate)?.let { return it }
        }
        return null
    }

    /** Drops punctuation that belongs to the sentence around a link, not to the link. */
    internal fun trimTrailing(url: String): String {
        var s = url
        while (s.isNotEmpty()) {
            val last = s.last()
            val drop = when (last) {
                '.', ',', ';', ':', '!', '?', '\'', '"', '\u2026', '>' -> true
                ')' -> s.count { it == ')' } > s.count { it == '(' }
                ']' -> s.count { it == ']' } > s.count { it == '[' }
                '}' -> s.count { it == '}' } > s.count { it == '{' }
                else -> false
            }
            if (!drop) break
            s = s.dropLast(1)
        }
        return s
    }

    /** A page title fit to send or show: one line, bounded, and null when it says nothing new. */
    internal fun cleanTitle(title: String?, url: String): String? {
        val one = title.orEmpty().map { if (it.isISOControl()) ' ' else it }.joinToString("")
            .replace(Regex("\\s+"), " ").trim()
        if (one.isEmpty() || one == url || validate(one) != null) return null
        return if (one.length > MAX_TITLE) one.take(MAX_TITLE - 1).trimEnd() + "\u2026" else one
    }

    internal fun message(link: Link, title: String?): JSONObject {
        val out = JSONObject().put("type", "open-url").put("url", link.url)
        cleanTitle(title, link.url)?.let { out.put("title", it) }
        return out
    }

    /**
     * At most [burst] links per [windowMs] are acted on; the rest are dropped. The same numbers
     * as the Mac uses for links from the phone: a Mac that misbehaves must not be able to fill
     * the phone with browser tabs.
     */
    internal class Limiter(private val burst: Int = 4, private val windowMs: Long = 10_000) {
        private val recent = ArrayDeque<Long>()

        @Synchronized
        fun allow(nowMs: Long): Boolean {
            while (recent.isNotEmpty() && nowMs - recent.first() >= windowMs) recent.removeFirst()
            if (recent.size >= burst) return false
            recent.addLast(nowMs)
            return true
        }
    }

    private val limiter = Limiter()

    enum class Route { OPEN, NOTIFY }

    /**
     * How a link from the Mac reaches the screen. Android 10+ lets a background app start an
     * activity only with "Display over other apps", and an activity started behind the lock
     * screen or on a dark screen is not seen, so everything else becomes a notification.
     */
    internal fun route(canDrawOverlays: Boolean, locked: Boolean, screenOn: Boolean): Route =
        if (canDrawOverlays && !locked && screenOn) Route.OPEN else Route.NOTIFY

    // ── Phone to Mac ────────────────────────────────────────────────────────

    enum class SendResult { SENT, NO_LINK, MAC_TOO_OLD, NOT_SENT }

    /**
     * Whether [OpenOnMacActivity] was started by a share. The activity has to be exported, so any app
     * can start it with any intent; whatever is not a share is ignored. An app that imitates a share
     * exactly cannot be told from one (Android starts the target in the sharing app's name either way),
     * which is why the Mac asks before it opens a link.
     */
    internal fun isShare(action: String?): Boolean = action == Intent.ACTION_SEND

    /** What [send] does with these facts; split out so the order of the checks is testable. */
    internal fun sendDecision(link: Link?, connected: Boolean, macHasCap: Boolean): SendResult = when {
        link == null -> SendResult.NO_LINK
        !connected -> SendResult.NOT_SENT
        !macHasCap -> SendResult.MAC_TOO_OLD
        else -> SendResult.SENT
    }

    /** Send the first link in [text] to the Mac. [title] is the page title, when the sharing app gave one. */
    fun send(text: String?, title: String?): SendResult {
        val link = firstUrl(text)
        val cm = ConnectionManager
        val decision = sendDecision(link, cm.connected.value, cm.macCaps.value.contains(CAP))
        if (decision != SendResult.SENT || link == null) return decision
        if (!cm.send(message(link, title))) return SendResult.NOT_SENT
        cm.lastEvent.value = "link \u2192 Mac"
        return SendResult.SENT
    }

    // ── Mac to phone ────────────────────────────────────────────────────────

    private fun viewIntent(link: Link): Intent =
        Intent(Intent.ACTION_VIEW, Uri.parse(link.url))
            // Only activities that declare themselves safe to open from a link.
            .addCategory(Intent.CATEGORY_BROWSABLE)
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)

    /** Handle `open-url` from the Mac. Anything that does not validate is dropped. */
    fun openFromMac(ctx: Context, msg: JSONObject) {
        val cm = ConnectionManager
        val link = validate(msg.optString("url")) ?: run {
            cm.lastEvent.value = "link from Mac ignored"
            return
        }
        if (!limiter.allow(SystemClock.elapsedRealtime())) {
            cm.lastEvent.value = "too many links from Mac"
            return
        }
        val app = ctx.applicationContext
        val title = cleanTitle(msg.optString("title"), link.url)
        val locked = runCatching {
            (app.getSystemService(Context.KEYGUARD_SERVICE) as KeyguardManager).isKeyguardLocked
        }.getOrDefault(true)
        val screenOn = runCatching {
            (app.getSystemService(Context.POWER_SERVICE) as PowerManager).isInteractive
        }.getOrDefault(false)
        val overlays = runCatching { Settings.canDrawOverlays(app) }.getOrDefault(false)
        if (route(overlays, locked, screenOn) == Route.OPEN &&
            runCatching { app.startActivity(viewIntent(link)) }.isSuccess
        ) {
            cm.lastEvent.value = "link \u2190 Mac"
            return
        }
        if (notify(app, link, title)) {
            cm.lastEvent.value = "link \u2190 Mac (tap the notification)"
            return
        }
        // Notifications are off for the app. A direct start still works while DroidDock is on
        // screen; in the background Android drops it without an error, so do not claim success.
        runCatching { app.startActivity(viewIntent(link)) }
        cm.lastEvent.value = "link from Mac needs notifications"
    }

    /** Heads-up notification that opens the link when tapped. False when it could not be shown. */
    private fun notify(app: Context, link: Link, title: String?): Boolean {
        return try {
            val nm = app.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            if (!nm.areNotificationsEnabled()) return false
            nm.createNotificationChannel(
                NotificationChannel(CHANNEL, t("Links from Mac"), NotificationManager.IMPORTANCE_HIGH)
            )
            if (nm.getNotificationChannel(CHANNEL)?.importance == NotificationManager.IMPORTANCE_NONE) return false
            val pi = PendingIntent.getActivity(
                app, 0, viewIntent(link),
                PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
            )
            val n = Notification.Builder(app, CHANNEL)
                .setSmallIcon(R.drawable.ic_stat)
                .setContentTitle(t("Open link from Mac"))
                // The host is always shown, so a title cannot dress up where the link goes.
                .setContentText(if (title != null) "${link.host} \u00B7 $title" else link.host)
                .setContentIntent(pi)
                .setAutoCancel(true)
                .build()
            // One id: a newer link replaces an older one that was never tapped.
            nm.notify(NOTIF_ID, n)
            true
        } catch (e: Exception) {
            false
        }
    }
}
