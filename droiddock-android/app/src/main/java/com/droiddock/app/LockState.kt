package com.droiddock.app

import android.app.KeyguardManager
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.os.SystemClock
import androidx.core.content.ContextCompat
import org.json.JSONObject

/**
 * Tells the Mac whether this phone is locked and whether its screen is on (`lock-state`).
 *
 * Sent when a link comes up and whenever the state changes, and only to a Mac that
 * advertises the `lockstate` cap, so an older Mac never receives a message it does not know.
 *
 * Event-driven: SCREEN_ON, SCREEN_OFF and USER_PRESENT are protected system broadcasts.
 * The one thing no broadcast reports is the keyguard engaging some seconds after the
 * screen went dark ("lock after screen timeout"), and the listener for that
 * (`KeyguardManager.addKeyguardLockedStateListener`) needs a permission only the assistant
 * role and system apps can hold. So after SCREEN_OFF the keyguard is re-read a few times,
 * at the delays Android offers for that setting, and the re-reads stop as soon as it is
 * locked or the screen is back on. The timers run on the main looper's uptime clock:
 * they never wake a sleeping phone, and whatever they missed is sent at the next
 * screen-on or link-up.
 */
object LockState {
    /** Advertised in `hello.caps`, and the cap the Mac answers with in `welcome.caps`. */
    const val CAP = "lockstate"

    /** Re-read delays after SCREEN_OFF: just past each "lock after" choice Android offers. */
    internal val RECHECK_MS = longArrayOf(1_000, 6_000, 16_000, 31_000, 61_000, 121_000, 301_000, 601_000, 1_801_000)

    /** An unlock brings the next connect attempt forward at most this often. */
    internal const val NUDGE_GAP_MS = 120_000L

    @Volatile private var lastNudgeAt = 0L

    /**
     * Whether this unlock may wake the connect loop. Never while linked. While not linked, at most
     * once per [NUDGE_GAP_MS]: a phone is unlocked a hundred times a day, mostly far from the Mac,
     * and each wake-up costs a discovery round (TCP dials, a broadcast, an mDNS browse).
     * [lastNudgeAt] 0 = never. Times are from one monotonic clock.
     */
    internal fun shouldNudge(linked: Boolean, lastNudgeAt: Long, now: Long): Boolean =
        !linked && (lastNudgeAt == 0L || now - lastNudgeAt >= NUDGE_GAP_MS)

    private val handler by lazy { Handler(Looper.getMainLooper()) }
    @Volatile private var started = false
    @Volatile private var lastSent: Pair<Boolean, Boolean>? = null
    private var rechecks: List<Runnable> = emptyList()

    internal fun message(locked: Boolean, screenOn: Boolean): JSONObject =
        JSONObject().put("type", "lock-state").put("locked", locked).put("screenOn", screenOn)

    /** Whether a reading has to go out: always on a fresh link, otherwise only when it changed. */
    internal fun shouldSend(last: Pair<Boolean, Boolean>?, now: Pair<Boolean, Boolean>, force: Boolean): Boolean =
        force || last != now

    private fun read(app: Context): Pair<Boolean, Boolean> {
        val locked = runCatching {
            (app.getSystemService(Context.KEYGUARD_SERVICE) as KeyguardManager).isKeyguardLocked
        }.getOrDefault(false)
        val screenOn = runCatching {
            (app.getSystemService(Context.POWER_SERVICE) as PowerManager).isInteractive
        }.getOrDefault(true)
        return locked to screenOn
    }

    /** Idempotent. Called from [ConnectionManager.ensureLoop]. */
    fun start(ctx: Context) {
        if (started) return
        started = true
        val app = ctx.applicationContext
        val filter = IntentFilter().apply {
            addAction(Intent.ACTION_SCREEN_ON)
            addAction(Intent.ACTION_SCREEN_OFF)
            addAction(Intent.ACTION_USER_PRESENT)
        }
        val receiver = object : BroadcastReceiver() {
            override fun onReceive(c: Context, i: Intent) {
                cancelRechecks()
                push(app, force = false)
                when (i.action) {
                    Intent.ACTION_SCREEN_OFF -> scheduleRechecks(app)
                    // Unlocking is the moment the user wants the Mac link: do not make them
                    // wait out the rest of a reconnect back-off (up to five minutes). One early
                    // try only: a nudge leaves the back-off where it was, and it is rate-limited.
                    Intent.ACTION_USER_PRESENT -> {
                        val now = SystemClock.elapsedRealtime()
                        if (shouldNudge(ConnectionManager.connected.value, lastNudgeAt, now)) {
                            lastNudgeAt = now
                            NetworkWatch.nudge()
                        }
                    }
                }
            }
        }
        // Protected system broadcasts: NOT_EXPORTED still receives them, and no other app can fake them.
        runCatching { ContextCompat.registerReceiver(app, receiver, filter, ContextCompat.RECEIVER_NOT_EXPORTED) }
            .onFailure { started = false }
    }

    /** Send the current state. [force] on link-up: a Mac that just connected knows nothing yet. */
    fun push(ctx: Context, force: Boolean) {
        if (!ConnectionManager.macCaps.value.contains(CAP)) {
            lastSent = null
            return
        }
        val now = read(ctx.applicationContext)
        if (!shouldSend(lastSent, now, force)) return
        // Remember it only once it really left: a failed send is retried at the next event.
        lastSent = if (ConnectionManager.send(message(now.first, now.second))) now else null
    }

    private fun scheduleRechecks(app: Context) {
        // Nobody to tell: the next link-up sends a fresh reading anyway.
        if (!ConnectionManager.connected.value) return
        rechecks = RECHECK_MS.map { delay ->
            Runnable {
                push(app, force = false)
                val (locked, screenOn) = read(app)
                if (locked || screenOn) cancelRechecks()
            }.also { handler.postDelayed(it, delay) }
        }
    }

    private fun cancelRechecks() {
        rechecks.forEach { handler.removeCallbacks(it) }
        rechecks = emptyList()
    }
}
