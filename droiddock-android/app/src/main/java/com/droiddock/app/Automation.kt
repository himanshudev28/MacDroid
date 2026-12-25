package com.droiddock.app

import android.content.BroadcastReceiver
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import java.security.MessageDigest
import java.security.SecureRandom

/**
 * Pause / resume the Mac link from an automation app (Tasker, MacroDroid, Automate...).
 * User documentation: `droiddock-android/docs/AUTOMATION.md`.
 *
 * The receiver has to be exported, or no other app could reach it. Three things stop
 * "any app on the phone" from controlling the link behind the user's back:
 *  1. The receiver component itself is disabled in the manifest and only enabled while the
 *     feature is on ([syncComponent]). While it is off Android delivers nothing, so a broadcast
 *     cannot even start the app's process.
 *  2. The setting is checked again in code ([Prefs.automationEnabled], default false).
 *  3. Every broadcast must carry the per-install key ([Prefs.automationKey]) as the `key`
 *     extra. The key is 128 random bits, created when the feature is first switched on,
 *     stored in this app's private (and backup-excluded) preferences, and shown only in
 *     DroidDock's own settings for the user to copy into their automation app.
 * A broadcast without the right key is ignored without any reply, so a sender learns nothing.
 *
 * It can only do what the Pause control already does; it cannot pair, unpair or change settings.
 */
object Automation {
    const val ACTION_PAUSE = "com.droiddock.app.action.PAUSE"
    const val ACTION_RESUME = "com.droiddock.app.action.RESUME"
    const val EXTRA_KEY = "key"
    /** Optional, PAUSE only: resume by itself after this many minutes. Absent = until resumed. */
    const val EXTRA_MINUTES = "minutes"
    /** Longest timed pause accepted (one week). */
    const val MAX_MINUTES = 7 * 24 * 60

    sealed interface Decision {
        data object Ignore : Decision
        data class Pause(val durationMs: Long?) : Decision
        data object Resume : Decision
    }

    /**
     * What a broadcast may do. Pure, so the guard is unit-tested.
     * [minutes] is the raw extra as text (automation apps send extras as strings), or null when absent.
     */
    fun decide(enabled: Boolean, storedKey: String?, action: String?, key: String?, minutes: String?): Decision {
        if (!enabled || storedKey.isNullOrEmpty() || key.isNullOrEmpty()) return Decision.Ignore
        if (!sameKey(storedKey, key)) return Decision.Ignore
        return when (action) {
            ACTION_RESUME -> Decision.Resume
            ACTION_PAUSE -> {
                if (minutes == null) return Decision.Pause(null)
                // A duration that is present but wrong is refused: guessing "forever" or "no pause" would both surprise.
                val m = minutes.trim().toIntOrNull() ?: return Decision.Ignore
                if (m !in 1..MAX_MINUTES) return Decision.Ignore
                Decision.Pause(m * 60_000L)
            }
            else -> Decision.Ignore
        }
    }

    /**
     * RESUME, in the only order that works. The pause has to be cleared first: the retry that
     * [scheduleRetry] queues ([BridgeRearm]) refuses to arm while a pause is still stored, so
     * clearing it afterwards left a refused service start with nothing to bring it back.
     * [startService] throws when Android refuses a foreground start from the background.
     */
    internal fun resume(
        clearPause: () -> Unit,
        serviceRunning: () -> Boolean,
        startService: () -> Unit,
        scheduleRetry: () -> Unit,
    ) {
        clearPause()
        if (!serviceRunning() && runCatching(startService).isFailure) scheduleRetry()
    }

    /** The receiver component's state for the setting: enabled, or back to the manifest's "disabled". */
    internal fun componentState(enabled: Boolean): Int =
        if (enabled) PackageManager.COMPONENT_ENABLED_STATE_ENABLED else PackageManager.COMPONENT_ENABLED_STATE_DEFAULT

    @Volatile private var syncedOnce = false

    /** Make the receiver component match the setting. Writes only when it differs. */
    fun syncComponent(ctx: Context, enabled: Boolean) {
        val app = ctx.applicationContext
        runCatching {
            val pm = app.packageManager
            val cn = ComponentName(app, AutomationReceiver::class.java)
            val want = componentState(enabled)
            if (pm.getComponentEnabledSetting(cn) != want) {
                pm.setComponentEnabledSetting(cn, want, PackageManager.DONT_KILL_APP)
            }
        }
        syncedOnce = true
    }

    /** Once per process: covers a setting that arrived by a route other than the switch (a restored backup). */
    fun syncComponentOnce(ctx: Context) {
        if (!syncedOnce) syncComponent(ctx, Prefs.automationEnabled(ctx.applicationContext))
    }

    /** Constant-time comparison, so response timing says nothing about the key. */
    private fun sameKey(a: String, b: String): Boolean =
        MessageDigest.isEqual(a.toByteArray(Charsets.UTF_8), b.toByteArray(Charsets.UTF_8))

    /** 128 random bits as 32 hex characters: easy to copy into an automation app's text field. */
    fun newKey(): String {
        val bytes = ByteArray(16).also { SecureRandom().nextBytes(it) }
        return bytes.joinToString("") { "%02x".format(it) }
    }
}

class AutomationReceiver : BroadcastReceiver() {
    override fun onReceive(ctx: Context, intent: Intent) {
        val app = ctx.applicationContext
        val enabled = Prefs.automationEnabled(app)
        // Extras from automation apps arrive as strings; an `am broadcast --ei` sends an Int. Accept both.
        @Suppress("DEPRECATION")
        val minutes = runCatching { intent.extras?.get(Automation.EXTRA_MINUTES)?.toString() }.getOrNull()
        val key = runCatching { intent.getStringExtra(Automation.EXTRA_KEY) }.getOrNull()
        when (val d = Automation.decide(enabled, Prefs.automationKey(app), intent.action, key, minutes)) {
            Automation.Decision.Ignore -> return
            is Automation.Decision.Pause -> ConnectionManager.pause(app, d.durationMs)
            Automation.Decision.Resume -> {
                // Nothing to resume without a pairing, and the service would only stop itself again.
                if (Prefs.load(app) == null) return
                Automation.resume(
                    clearPause = { ConnectionManager.quickConnect(app) },
                    serviceRunning = { BridgeService.running },
                    startService = { BridgeService.start(app) },
                    // From the background Android may refuse the foreground service; BridgeRearm retries it later.
                    scheduleRetry = { BridgeRearm.schedule(app) },
                )
            }
        }
    }
}
