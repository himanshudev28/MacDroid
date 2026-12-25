package com.droiddock.app

import com.droiddock.app.link.MessageIds
import kotlinx.coroutines.runBlocking
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

/** Fixes from the fourth review: automation resume, sensitive clipboard, replay, unlock wake-ups. */
class Review4FixesTest {

    // ── Automation RESUME: the pause is cleared before the retry is queued ──

    @Test fun `a refused service start on resume leaves a retry queued`() {
        var pausedUntil = Long.MAX_VALUE // paused until resumed
        val steps = ArrayList<String>()
        var retryQueued = false
        Automation.resume(
            clearPause = { steps += "clear"; pausedUntil = 0L },
            serviceRunning = { false },
            startService = { steps += "start"; throw IllegalStateException("background start not allowed") },
            // BridgeRearm.schedule arms only when this is true; while still paused it is not.
            scheduleRetry = {
                steps += "retry"
                retryQueued = BootReceiver.shouldStartOnBoot(paired = true, pausedUntil = pausedUntil, now = 1_000)
            },
        )
        assertEquals(listOf("clear", "start", "retry"), steps)
        assertTrue("the retry must see the pause already cleared", retryQueued)
        // The old order, for the record: asked while still paused, the retry is not wanted.
        assertFalse(BootReceiver.shouldStartOnBoot(paired = true, pausedUntil = Long.MAX_VALUE, now = 1_000))
    }

    @Test fun `resume starts the service only when needed and retries only when refused`() {
        val running = ArrayList<String>()
        Automation.resume({ running += "clear" }, { true }, { running += "start" }, { running += "retry" })
        assertEquals(listOf("clear"), running)
        val started = ArrayList<String>()
        Automation.resume({ started += "clear" }, { false }, { started += "start" }, { started += "retry" })
        assertEquals(listOf("clear", "start"), started)
    }

    // ── Automation receiver: disabled unless the feature is on ──────────────

    @Test fun `the receiver component follows the setting`() {
        assertEquals(1, Automation.componentState(enabled = true))  // COMPONENT_ENABLED_STATE_ENABLED
        assertEquals(0, Automation.componentState(enabled = false)) // DEFAULT: back to the manifest, which says disabled
    }

    @Test fun `the manifest ships the automation receiver disabled`() {
        val manifest = listOf("src/main/AndroidManifest.xml", "app/src/main/AndroidManifest.xml")
            .map(::File).firstOrNull { it.exists() }
        assertTrue("AndroidManifest.xml not found from ${File(".").absolutePath}", manifest != null)
        val tag = Regex("""<receiver\b[^>]*android:name="\.AutomationReceiver"[^>]*>""").find(manifest!!.readText())
        assertTrue("AutomationReceiver not declared", tag != null)
        assertTrue(tag!!.value, tag.value.contains("""android:enabled="false""""))
        assertTrue(tag.value, tag.value.contains("""android:exported="true""""))
    }

    // ── Sensitive clipboard: one send, to a Mac that conceals it, and no copies kept ──

    @Test fun `an ordinary copy is sent, kept in history and queued while offline`() {
        val online = ClipGuard.plan(sensitive = false, linked = true, macConceals = false)
        assertEquals(ClipGuard.Plan(send = true, flag = false, queue = true, history = true, refused = false), online)
        val offline = ClipGuard.plan(sensitive = false, linked = false, macConceals = false)
        assertEquals(ClipGuard.Plan(send = false, flag = false, queue = true, history = true, refused = false), offline)
        // What the Mac can do with sensitive clips makes no difference to ordinary ones.
        assertEquals(online, ClipGuard.plan(sensitive = false, linked = true, macConceals = true))
    }

    @Test fun `a sensitive copy is never queued and never kept in history`() {
        for (linked in listOf(true, false)) for (conceals in listOf(true, false)) {
            val p = ClipGuard.plan(sensitive = true, linked = linked, macConceals = conceals)
            assertFalse("queued: linked=$linked conceals=$conceals", p.queue)
            assertFalse("history: linked=$linked conceals=$conceals", p.history)
            // It goes out only flagged, and only to a linked Mac that conceals it.
            assertEquals(linked && conceals, p.send)
            assertEquals(p.send, p.flag)
        }
    }

    @Test fun `a sensitive copy is refused, not sent bare, when the Mac cannot conceal it`() {
        val p = ClipGuard.plan(sensitive = true, linked = true, macConceals = false)
        assertFalse(p.send)
        assertTrue(p.refused)
        // Offline is not a refusal: the ordinary "not connected" message is the true one.
        assertFalse(ClipGuard.plan(sensitive = true, linked = false, macConceals = false).refused)
        assertFalse(ClipGuard.plan(sensitive = true, linked = true, macConceals = true).refused)
        assertEquals("clipsensitive", ClipGuard.CAP)
    }

    @Test fun `a sensitive message is never recorded for a resend`() {
        val plain = JSONObject().put("type", "clipboard").put("text", "hello").put("mid", "a-1")
        val secret = JSONObject().put("type", "clipboard").put("text", "hunter2").put("sensitive", true).put("mid", "a-2")
        assertTrue(MessageIds.replayable(plain))
        assertFalse(MessageIds.replayable(secret))
        // No mid, nothing to replay.
        assertFalse(MessageIds.replayable(JSONObject().put("type", "clipboard").put("text", "hello")))
        assertTrue(MessageIds.replayable(JSONObject().put("type", "notification").put("mid", "a-3").put("sensitive", false)))
        // The whole path: what sendOn would record, then hold, then replay.
        val ring = MessageIds.ReplayRing()
        val hold = MessageIds.ReplayHold()
        for (m in listOf(plain, secret)) if (MessageIds.replayable(m)) ring.record(1L, m)
        hold.put(ring.drain(1L), "mac-a")
        val replayed = hold.take("mac-a")
        assertEquals(listOf("hello"), replayed.map { it.getString("text") })
    }

    @Test fun `the sensitive flag is read from the clip's extras`() {
        assertFalse(ClipGuard.flagged(null))
        assertTrue(ClipGuard.flagged { key -> key == "android.content.extra.IS_SENSITIVE" })
        assertFalse(ClipGuard.flagged { false })
        // Only that key counts.
        assertFalse(ClipGuard.flagged { key -> key == "android.content.extra.SOMETHING_ELSE" })
        // A clip whose extras cannot be read is treated as not flagged, not as a crash.
        assertFalse(ClipGuard.flagged { throw IllegalStateException("unparcel failed") })
        assertFalse(ClipGuard.isSensitive(null))
    }

    // ── Replay hold: only ever for the same Mac ─────────────────────────────

    private fun msg(id: String) = JSONObject().put("type", "notification").put("mid", id)

    @Test fun `held messages go to the same Mac once and to no other`() {
        var now = 0L
        val hold = MessageIds.ReplayHold(keepMs = 120_000) { now }
        hold.put(listOf(msg("1"), msg("2")), "mac-a")
        assertEquals(listOf("1", "2"), hold.take("mac-a").map { it.getString("mid") })
        assertTrue("taken once", hold.take("mac-a").isEmpty())

        // Switched to another Mac: it gets nothing, and nothing is left for the first one either.
        hold.put(listOf(msg("3")), "mac-a")
        assertTrue(hold.take("mac-b").isEmpty())
        assertTrue(hold.take("mac-a").isEmpty())

        // Too old.
        hold.put(listOf(msg("4")), "mac-a")
        now = 120_000
        assertTrue(hold.take("mac-a").isEmpty())

        // Cleared on pairing.
        now = 200_000
        hold.put(listOf(msg("5")), "mac-a")
        hold.clear()
        assertTrue(hold.take("mac-a").isEmpty())
    }

    @Test fun `a hold never mixes two Macs and needs an owner`() {
        val hold = MessageIds.ReplayHold(clock = { 0L })
        hold.put(listOf(msg("1")), "mac-a")
        hold.put(listOf(msg("2")), "mac-b")
        assertEquals(listOf("2"), hold.take("mac-b").map { it.getString("mid") })
        hold.put(listOf(msg("3")), null)
        hold.put(listOf(msg("4")), "")
        assertTrue(hold.take(null).isEmpty())
        assertTrue(hold.take("").isEmpty())
        // Two drops for the same Mac before it is back are both kept, in order.
        hold.put(listOf(msg("5")), "mac-a")
        hold.put(listOf(msg("6")), "mac-a")
        assertEquals(listOf("5", "6"), hold.take("mac-a").map { it.getString("mid") })
    }

    // ── Unlock wake-ups: one early try, rate-limited, back-off kept ─────────

    @Test fun `an unlock nudges the connect loop at most once per two minutes and never while linked`() {
        assertTrue(LockState.shouldNudge(linked = false, lastNudgeAt = 0, now = 5_000))
        assertFalse(LockState.shouldNudge(linked = true, lastNudgeAt = 0, now = 5_000))
        assertFalse(LockState.shouldNudge(linked = false, lastNudgeAt = 5_000, now = 6_000))
        assertFalse(LockState.shouldNudge(linked = false, lastNudgeAt = 5_000, now = 5_000 + LockState.NUDGE_GAP_MS - 1))
        assertTrue(LockState.shouldNudge(linked = false, lastNudgeAt = 5_000, now = 5_000 + LockState.NUDGE_GAP_MS))
        // A day of unlocking every 30 s away from the Mac: at most one nudge per gap.
        var last = 0L
        var nudges = 0
        var t = 1_000L
        while (t < 24 * 3_600_000L) {
            if (LockState.shouldNudge(false, last, t)) { last = t; nudges++ }
            t += 30_000
        }
        assertEquals(24 * 3_600_000L / LockState.NUDGE_GAP_MS, nudges.toLong())
    }

    @Test fun `a nudge wakes the sleeper without counting as a network change`() = runBlocking {
        // Drain anything an earlier test left behind.
        NetworkWatch.sleep(1)
        assertEquals(NetworkWatch.Wake.TIMEOUT, NetworkWatch.sleep(20))
        NetworkWatch.nudge()
        assertEquals(NetworkWatch.Wake.NUDGE, NetworkWatch.sleep(5_000))
        NetworkWatch.poke()
        assertEquals(NetworkWatch.Wake.CHANGE, NetworkWatch.sleep(5_000))
        // Both at once: the change wins, and it is reported once.
        NetworkWatch.nudge()
        NetworkWatch.poke()
        assertEquals(NetworkWatch.Wake.CHANGE, NetworkWatch.sleep(5_000))
        assertEquals(NetworkWatch.Wake.TIMEOUT, NetworkWatch.sleep(20))
        // The older Boolean form still reports "woken early" for either kind.
        NetworkWatch.nudge()
        assertTrue(NetworkWatch.sleepOrWake(5_000))
        assertFalse(NetworkWatch.sleepOrWake(20))
    }
}
