package com.droiddock.app

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import android.telephony.TelephonyManager
import org.json.JSONObject

/**
 * Turns the system's `PHONE_STATE` broadcast into the `call` messages the Mac
 * renders as its call overlay.
 *
 * # Why OFFHOOK became its own state
 *
 * This used to fold `OFFHOOK` in with `IDLE` and report both as `"idle"`, back
 * when the Mac could only *watch* a call over Wi-Fi: an answered call and an
 * ended one were equally "nothing more to show". Now that [CallControl] can
 * hang up, mute and change the route, the Mac needs an overlay for the call it
 * is holding — so `OFFHOOK` reports `"active"` and only `IDLE` clears.
 *
 * # Why calls the Mac knows nothing about stay silent
 *
 * The `announced` gate is deliberately kept. Reporting every `OFFHOOK` would
 * pop an overlay on the Mac each time the phone is used as a phone, in the
 * user's hand, which is noise rather than a feature. A call is announced when
 * it rings, or when the Mac itself dialled it ([armOutgoing]) — the two cases
 * where the Mac is already showing something and needs it to stay truthful.
 */
class CallReceiver : BroadcastReceiver() {

    override fun onReceive(ctx: Context, intent: Intent) {
        if (intent.action != TelephonyManager.ACTION_PHONE_STATE_CHANGED) return
        val app = ctx.applicationContext
        // Exported receiver with no permission: any app can send this action. Don't trust the
        // extras for the state; ignore the intent if the telephony stack says otherwise.
        if (!stateMatches(intent.getStringExtra(TelephonyManager.EXTRA_STATE), realCallState(app))) return
        ConnectionManager.wake(app)

        // An internet call's notification already drives the Mac (VoipCalls): don't announce it twice,
        // and never with an empty "?" caller. Another call that comes in meanwhile is only noted, for
        // when the internet call ends ([onVoipEnded]).
        if (VoipCalls.active && !announced) {
            synchronized(stateLock) {
                behind = behindVoip(
                    behind, intent.getStringExtra(TelephonyManager.EXTRA_STATE),
                    intent.getStringExtra(TelephonyManager.EXTRA_INCOMING_NUMBER).orEmpty(), VoipCalls.inProgress,
                )
            }
            return
        }
        when (intent.getStringExtra(TelephonyManager.EXTRA_STATE)) {
            TelephonyManager.EXTRA_STATE_RINGING -> {
                // on API 28+ this broadcast fires twice: first without the number,
                // then (with READ_CALL_LOG) again with it — announce each improvement once
                val number = intent.getStringExtra(TelephonyManager.EXTRA_INCOMING_NUMBER).orEmpty()
                if (number.isEmpty() && announced) return
                if (number.isNotEmpty() && number == lastNumber) return
                if (number.isEmpty()) {
                    // No number yet: a carrier call gets it in a second broadcast, an internet call never
                    // does but posts its call notification. Wait a moment before showing a nameless call.
                    android.os.Handler(android.os.Looper.getMainLooper()).postDelayed({
                        if (!VoipCalls.active && !announced) {
                            announced = true
                            lastState = TelephonyManager.EXTRA_STATE_RINGING
                            ConnectionManager.send(payload(app, "ringing"))
                        }
                    }, 1200)
                    return
                }
                announced = true
                lastState = TelephonyManager.EXTRA_STATE_RINGING
                lastNumber = number
                lastName = ""
                // The contact lookup is a ContentResolver query: keep it off the main thread.
                val pending = goAsync()
                Thread({
                    try {
                        val name = runCatching { SmsRepo.name(app, number) }.getOrNull() ?: ""
                        // A newer call/idle may have superseded this one while we looked.
                        if (lastNumber == number) lastName = name
                        // Only if the call is still ringing: OFFHOOK may have sent "active" meanwhile.
                        synchronized(stateLock) {
                            if (announced && lastNumber == number && lastState == TelephonyManager.EXTRA_STATE_RINGING) {
                                ConnectionManager.send(payload(app, "ringing"))
                            }
                        }
                    } finally {
                        pending.finish()
                    }
                }, "call-name").start()
            }

            TelephonyManager.EXTRA_STATE_OFFHOOK -> {
                // Dual-SIM devices and some OEM stacks repeat OFFHOOK; the Mac
                // would restart its call timer on every repeat.
                if (!announced || lastState == TelephonyManager.EXTRA_STATE_OFFHOOK) return
                synchronized(stateLock) {
                    lastState = TelephonyManager.EXTRA_STATE_OFFHOOK
                    ConnectionManager.send(payload(app, "active"))
                }
            }

            TelephonyManager.EXTRA_STATE_IDLE -> {
                synchronized(stateLock) {
                    if (!announced) return
                    clear()
                    if (!VoipCalls.active) {
                        sendIdle()
                        return
                    }
                }
                // An internet call is up as well. If it outlives this one the Mac goes back to it, not to
                // "no call"; if it was the same call, its notification is about to go and that says "idle".
                android.os.Handler(android.os.Looper.getMainLooper()).postDelayed({ backToVoip() }, VOIP_SETTLE_MS)
            }
        }
    }

    /** A call that arrived while an internet call had the Mac's pop-up. [state]: `RINGING` or `OFFHOOK`. */
    internal data class Behind(val number: String, val state: String)

    /** What the Mac is told once an internet call is over; [WAIT] = look again in [VOIP_SETTLE_MS]. */
    internal enum class AfterVoip { IDLE, WAIT, RINGING, ACTIVE }

    companion object {
        /**
         * The call state according to [TelephonyManager], or null when it can't be read (READ_PHONE_STATE
         * not granted on API 31+, no telephony service, OEM failure). `callState` is deprecated from API 31
         * in favour of a callback, but remains the only synchronous read and is what we need here.
         */
        @Suppress("DEPRECATION")
        private fun realCallState(ctx: Context): Int? = runCatching {
            if (Build.VERSION.SDK_INT >= 31 &&
                ctx.checkSelfPermission(android.Manifest.permission.READ_PHONE_STATE) != PackageManager.PERMISSION_GRANTED
            ) return@runCatching null
            (ctx.getSystemService(Context.TELEPHONY_SERVICE) as? TelephonyManager)?.callState
        }.getOrNull()

        /** True when the broadcast's claimed [EXTRA_STATE] agrees with [real] (a `CALL_STATE_*`), or [real] is unknown. */
        internal fun stateMatches(claimed: String?, real: Int?): Boolean {
            if (real == null) return true // cannot verify: keep the pre-existing behaviour
            return when (claimed) {
                // The broadcast can lag the real state (a call answered right as it rings is already
                // OFFHOOK when RINGING is delivered), so only refuse a call claimed on an idle phone.
                // Literals (the documented values of EXTRA_STATE_*): those constants are not compile-time
                // ones, and touching TelephonyManager would make this untestable on the JVM.
                "RINGING", "OFFHOOK" -> real != CALL_STATE_IDLE
                // A late IDLE for a call that just ended must still clear the overlay, even if the next
                // call is already ringing; a forged IDLE gains nothing.
                "IDLE" -> true
                else -> true // unknown values fall through the `when` in onReceive and do nothing
            }
        }

        private const val CALL_STATE_IDLE = 0 // TelephonyManager.CALL_STATE_IDLE

        // ── Internet call and carrier call at the same time ──

        /**
         * How long the phone's own state may lag the end of an internet call. Until then "off-hook" can
         * still be that very call; past it, it is another one.
         */
        private const val VOIP_SETTLE_MS = 1_000L

        /** See [Behind]; null = none. Guarded by [stateLock]. */
        private var behind: Behind? = null

        /**
         * [prev] after one more `PHONE_STATE` broadcast received while an internet call had the pop-up.
         *
         * The broadcast also fires for the internet call itself, without a number. So a ringing phone is
         * another call when it has a number, or when the internet call was already taken ([voipInProgress]).
         */
        internal fun behindVoip(prev: Behind?, claimed: String?, number: String, voipInProgress: Boolean): Behind? =
            when (claimed) {
                "RINGING" -> when {
                    number.isNotEmpty() -> Behind(number, claimed)
                    prev != null -> prev
                    voipInProgress -> Behind("", claimed)
                    else -> null
                }
                "OFFHOOK" -> prev?.copy(state = claimed)
                "IDLE" -> null
                else -> prev
            }

        /**
         * What to tell the Mac when an internet call ends. Not always "idle": with a carrier call still
         * going on, that would close the Mac's pop-up and start its music in the middle of the call.
         *
         * [tracked]: the last state seen of the carrier call the Mac knows of (or was kept from knowing by
         * the internet call), "" for one the Mac dialled that is not off-hook yet, null for none. A call
         * the Mac was never told about stays out of it, as in [onReceive]. [real]: the phone's own state.
         */
        internal fun afterVoip(tracked: String?, real: Int?, settled: Boolean): AfterVoip = when {
            tracked == null || real == CALL_STATE_IDLE -> AfterVoip.IDLE
            tracked.isEmpty() && real != CALL_STATE_OFFHOOK -> AfterVoip.IDLE
            !settled -> AfterVoip.WAIT
            tracked == "RINGING" && real != CALL_STATE_OFFHOOK -> AfterVoip.RINGING
            else -> AfterVoip.ACTIVE
        }

        /** [VoipCalls]: the internet call that had the Mac's pop-up is over. */
        fun onVoipEnded(ctx: Context) {
            val app = ctx.applicationContext
            val real = realCallState(app)
            synchronized(stateLock) {
                // The call that came in behind it is the one to follow from here on: with `announced`
                // set, its own OFFHOOK and IDLE reach the Mac the ordinary way.
                val held = behind
                behind = null
                if (!announced && held != null && real != CALL_STATE_IDLE) {
                    announced = true
                    lastState = held.state
                    lastNumber = held.number
                    lastName = ""
                }
                if (afterVoip(if (announced) lastState else null, real, settled = false) != AfterVoip.WAIT) {
                    sendIdle()
                    return
                }
            }
            android.os.Handler(android.os.Looper.getMainLooper()).postDelayed({ settleAfterVoip(app) }, VOIP_SETTLE_MS)
        }

        private fun settleAfterVoip(app: Context) {
            val real = realCallState(app)
            val next: AfterVoip
            val number: String
            synchronized(stateLock) {
                // The call ended meanwhile (its IDLE told the Mac), or another internet call took over.
                if (!announced || VoipCalls.active) return
                next = afterVoip(lastState, real, settled = true)
                number = lastNumber
                if (next == AfterVoip.IDLE) {
                    clear()
                    sendIdle()
                    return
                }
            }
            // The contact lookup is a ContentResolver query: keep it off the main thread.
            Thread({
                val name = if (lastName.isEmpty() && number.isNotEmpty()) {
                    runCatching { SmsRepo.name(app, number) }.getOrNull().orEmpty()
                } else ""
                synchronized(stateLock) {
                    if (!announced || lastNumber != number || VoipCalls.active) return@Thread
                    if (name.isNotEmpty()) lastName = name
                    if (next == AfterVoip.ACTIVE) {
                        lastState = TelephonyManager.EXTRA_STATE_OFFHOOK
                        ConnectionManager.send(payload(app, "active"))
                    } else if (lastState == TelephonyManager.EXTRA_STATE_RINGING) {
                        ConnectionManager.send(payload(app, "ringing"))
                    }
                }
            }, "call-name").start()
        }

        /** A carrier call ended [VOIP_SETTLE_MS] ago with an internet call still up: show that one again. */
        private fun backToVoip() {
            synchronized(stateLock) {
                // A new carrier call has the pop-up, or the internet call ended too ([onVoipEnded] told the Mac).
                if (announced || !VoipCalls.active) return
                if (!VoipCalls.reassert()) sendIdle()
            }
        }

        /** No carrier call the Mac should follow. Call with [stateLock] held. */
        private fun clear() {
            announced = false
            lastState = TelephonyManager.EXTRA_STATE_IDLE
            lastNumber = ""
            lastName = ""
        }

        private fun sendIdle() {
            ConnectionManager.send(JSONObject().put("type", "call").put("state", "idle"))
        }

        @Volatile private var announced = false
        @Volatile private var lastNumber = ""
        @Volatile private var lastName = ""
        @Volatile private var lastState = ""
        private val stateLock = Any()

        /**
         * Tell this receiver that the Mac just placed a call, so the `OFFHOOK`
         * and `IDLE` that follow are reported rather than dropped as "a call
         * the Mac never knew about".
         *
         * Without this the Mac's outbound-dial overlay had no way to learn the
         * call had connected or ended, and sat on "Calling…" until dismissed
         * by hand.
         */
        fun armOutgoing(ctx: Context, number: String) {
            val app = ctx.applicationContext
            val token = Any()
            synchronized(stateLock) {
                announced = true
                lastState = ""
                lastNumber = number
                lastName = ""
                armToken = token
            }
            // Called from the link's reader thread: look the name up elsewhere.
            Thread({
                val name = runCatching { SmsRepo.name(app, number) }.getOrNull().orEmpty()
                if (lastNumber == number) lastName = name
                // The arm can land after the call already went off-hook (the Mac dials over adb at
                // the same moment it sends the arm): that OFFHOOK broadcast was dropped as "not
                // ours", so report the live call now. Sent after the name lookup so it carries it.
                if (realCallState(app) == CALL_STATE_OFFHOOK) {
                    synchronized(stateLock) {
                        if (armToken === token && announced && lastState.isEmpty()) {
                            lastState = TelephonyManager.EXTRA_STATE_OFFHOOK
                            ConnectionManager.send(payload(app, "active"))
                        }
                    }
                }
            }, "call-name").start()
            // A dial that never starts (no CALL_PHONE, dialer refused, number rejected) would leave
            // the receiver armed, and the next call made by hand would pop up on the Mac.
            android.os.Handler(android.os.Looper.getMainLooper()).postDelayed({
                synchronized(stateLock) {
                    if (armToken === token && announced && lastState.isEmpty()) {
                        announced = false
                        lastNumber = ""
                        lastName = ""
                    }
                }
            }, ARM_TIMEOUT_MS)
        }

        /** The Mac's dial failed after it armed us: drop the arm unless a call has started. */
        fun disarmOutgoing(number: String) {
            synchronized(stateLock) {
                if (announced && lastState.isEmpty() && lastNumber == number) {
                    announced = false
                    lastNumber = ""
                    lastName = ""
                    armToken = null
                }
            }
        }

        private const val CALL_STATE_OFFHOOK = 2 // TelephonyManager.CALL_STATE_OFFHOOK
        private const val ARM_TIMEOUT_MS = 30_000L
        @Volatile private var armToken: Any? = null

        /**
         * The `call` message, carrying what the Mac needs to draw the overlay
         * *and* decide which buttons on it are real.
         *
         * The capability flags are recomputed on every push rather than read
         * from the handshake's `caps`. Granting the Calls permission is a thing
         * that happens mid-session — often *because* the Mac just said a button
         * needed it — and a handshake-time answer would stay wrong until the
         * link happened to drop.
         */
        private fun payload(ctx: Context, state: String): JSONObject =
            JSONObject()
                .put("type", "call")
                .put("state", state)
                .put("number", lastNumber)
                .put("name", lastName)
                .put("canAnswer", CallControl.canAnswer(ctx))
                .put("canEnd", CallControl.canEnd(ctx))
                .put("canAudio", CallControl.canAudio(ctx))
                .apply {
                    // Only meaningful once there is a call to route; on a ringing
                    // call these read whatever the idle device happens to say.
                    if (state == "active") {
                        CallControl.isMuted(ctx)?.let { put("muted", it) }
                        CallControl.isSpeaker(ctx)?.let { put("speaker", it) }
                    }
                }
    }
}
