package com.droiddock.app

import com.droiddock.app.CallReceiver.AfterVoip
import com.droiddock.app.CallReceiver.Behind
import com.droiddock.app.link.MessageIds
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

// Literal values of TelephonyManager.CALL_STATE_*: the class itself cannot load on the JVM.
private const val PHONE_IDLE = 0
private const val PHONE_RINGING = 1
private const val PHONE_OFFHOOK = 2

/** Fixes from the five-feature batch review: two calls at once, stale `call` replays, the share target. */
class Review5FixesTest {

    // ── An internet call ends while a carrier call goes on ──────────────────

    private fun after(tracked: String?, real: Int?, settled: Boolean) = CallReceiver.afterVoip(tracked, real, settled)

    @Test fun `with no other call the Mac hears idle at once`() {
        assertEquals(AfterVoip.IDLE, after(null, PHONE_IDLE, settled = false))
        // The phone state still shows the internet call itself, and no other call was ever seen.
        assertEquals(AfterVoip.IDLE, after(null, PHONE_OFFHOOK, settled = false))
        assertEquals(AfterVoip.IDLE, after(null, null, settled = false))
        // The phone says there is no call, whatever was tracked.
        for (t in listOf("", "RINGING", "OFFHOOK")) {
            assertEquals(t, AfterVoip.IDLE, after(t, PHONE_IDLE, settled = false))
            assertEquals(t, AfterVoip.IDLE, after(t, PHONE_IDLE, settled = true))
        }
    }

    @Test fun `a carrier call that goes on is never reported as idle`() {
        // First look: the off-hook state may still be the internet call hanging up, so say nothing yet.
        assertEquals(AfterVoip.WAIT, after("OFFHOOK", PHONE_OFFHOOK, settled = false))
        // Second look: it is the carrier call. The Mac gets "active", its music stays paused.
        assertEquals(AfterVoip.ACTIVE, after("OFFHOOK", PHONE_OFFHOOK, settled = true))
        // A third call knocking does not change that.
        assertEquals(AfterVoip.ACTIVE, after("OFFHOOK", PHONE_RINGING, settled = true))
        // The state cannot be read: what the broadcasts said counts.
        assertEquals(AfterVoip.WAIT, after("OFFHOOK", null, settled = false))
        assertEquals(AfterVoip.ACTIVE, after("OFFHOOK", null, settled = true))
    }

    @Test fun `a carrier call that still rings is shown ringing, or active once taken`() {
        assertEquals(AfterVoip.WAIT, after("RINGING", PHONE_RINGING, settled = false))
        assertEquals(AfterVoip.RINGING, after("RINGING", PHONE_RINGING, settled = true))
        assertEquals(AfterVoip.RINGING, after("RINGING", null, settled = true))
        assertEquals(AfterVoip.ACTIVE, after("RINGING", PHONE_OFFHOOK, settled = true))
    }

    @Test fun `a call the Mac dialled counts once it is off-hook`() {
        assertEquals(AfterVoip.IDLE, after("", PHONE_RINGING, settled = false))
        assertEquals(AfterVoip.IDLE, after("", null, settled = false))
        assertEquals(AfterVoip.WAIT, after("", PHONE_OFFHOOK, settled = false))
        assertEquals(AfterVoip.ACTIVE, after("", PHONE_OFFHOOK, settled = true))
    }

    /** The broadcasts received while an internet call has the pop-up, folded as [CallReceiver] does. */
    private fun behind(voipInProgress: Boolean, vararg broadcasts: Pair<String, String>): Behind? =
        broadcasts.fold(null as Behind?) { prev, (state, number) -> CallReceiver.behindVoip(prev, state, number, voipInProgress) }

    @Test fun `a carrier call that comes in during an internet call is remembered`() {
        // Each ring is broadcast twice: without the number, then with it.
        val ringing = behind(true, "RINGING" to "", "RINGING" to "+15550100")
        assertEquals(Behind("+15550100", "RINGING"), ringing)
        assertEquals(Behind("+15550100", "OFFHOOK"), behind(true, "RINGING" to "", "RINGING" to "+15550100", "OFFHOOK" to ""))
        // Answered, then the internet call ends: the whole path says "active", not "idle".
        assertEquals(AfterVoip.ACTIVE, after("OFFHOOK", PHONE_OFFHOOK, settled = true))
        // No permission to see the number: a ring during a call already taken is still another call.
        assertEquals(Behind("", "OFFHOOK"), behind(true, "RINGING" to "", "OFFHOOK" to ""))
        // With the number it is another call even while the internet call itself only rings.
        assertEquals(Behind("+15550100", "RINGING"), behind(false, "RINGING" to "+15550100"))
        // Over before the internet call was.
        assertNull(behind(true, "RINGING" to "+15550100", "OFFHOOK" to "", "IDLE" to ""))
    }

    @Test fun `the internet call's own broadcasts are not another call`() {
        // An incoming one: rings without a number, is answered, ends.
        assertNull(behind(false, "RINGING" to ""))
        assertNull(behind(false, "RINGING" to "", "OFFHOOK" to ""))
        // An outgoing one only goes off-hook.
        assertNull(behind(true, "OFFHOOK" to ""))
        // Unknown or missing states change nothing.
        assertNull(CallReceiver.behindVoip(null, null, "", true))
        val b = Behind("+15550100", "RINGING")
        assertEquals(b, CallReceiver.behindVoip(b, null, "", true))
        assertEquals(b, CallReceiver.behindVoip(b, "SOMETHING", "", true))
    }

    // ── Replay: a call message is only resent while it can still be true ────

    private fun msg(type: String, id: String) = JSONObject().put("type", type).put("mid", id)
    private fun call(state: String, id: String) = msg("call", id).put("state", state)
    private fun List<JSONObject>.mids() = map { it.getString("mid") }

    @Test fun `ringing and active never wait for a reconnect`() {
        assertFalse(MessageIds.holdable(call("ringing", "1")))
        assertFalse(MessageIds.holdable(call("active", "1")))
        assertFalse(MessageIds.holdable(msg("call", "1"))) // no state: nothing to vouch for
        assertTrue(MessageIds.holdable(call("idle", "1")))
        for (t in listOf("notification", "notification-removed", "clipboard")) assertTrue(t, MessageIds.holdable(msg(t, "1")))

        // The bug: "active" was in flight when the link dropped, the call ended while there was none.
        val hold = MessageIds.ReplayHold(clock = { 0L })
        hold.put(listOf(msg("notification", "1"), call("active", "2"), msg("clipboard", "3")), "mac-a")
        assertEquals(listOf("1", "3"), hold.take("mac-a").mids())
        hold.put(listOf(call("ringing", "4")), "mac-a")
        assertTrue(hold.take("mac-a").isEmpty())
        // The end of a call is worth telling late: it only ever clears something.
        hold.put(listOf(call("idle", "5")), "mac-a")
        assertEquals(listOf("5"), hold.take("mac-a").mids())
    }

    @Test fun `a dropped call message does not disturb what is already held`() {
        val hold = MessageIds.ReplayHold(clock = { 0L })
        hold.put(listOf(msg("notification", "1")), "mac-a")
        hold.put(listOf(call("active", "2")), "mac-a")
        assertEquals(listOf("1"), hold.take("mac-a").mids())
    }

    @Test fun `an old active does not overtake the idle that went out on the other link`() {
        val wifi = 1L
        val ble = 2L
        val ring = MessageIds.ReplayRing(clock = { 0L })
        ring.record(wifi, msg("notification", "1"))
        ring.record(wifi, call("active", "2")) // lost in a dying Wi-Fi link
        ring.record(ble, call("idle", "3"))    // Bluetooth had taken over when the call ended
        assertEquals(listOf("1"), ring.drain(wifi).mids())
        assertEquals(listOf("3"), ring.drain(ble).mids())
    }

    @Test fun `a handover during a call still resends the newest call state`() {
        val ring = MessageIds.ReplayRing(clock = { 0L })
        ring.record(1, call("ringing", "1"))
        ring.record(1, msg("clipboard", "2"))
        ring.record(1, call("active", "3"))
        ring.record(2, msg("notification", "4"))
        assertEquals(listOf("2", "3"), ring.drain(1).mids())
        assertTrue(ring.drain(1).isEmpty())
        assertEquals(listOf("4"), ring.drain(2).mids())
    }

    // ── "Open on Mac": exported, but only a share does anything ─────────────

    @Test fun `only a share starts Open on Mac`() {
        assertTrue(OpenUrl.isShare("android.intent.action.SEND"))
        for (a in listOf(null, "", "android.intent.action.VIEW", "android.intent.action.MAIN",
            "android.intent.action.SEND_MULTIPLE", "android.intent.action.PROCESS_TEXT", "android.intent.action.send")) {
            assertFalse("$a", OpenUrl.isShare(a))
        }
    }

    @Test fun `Open on Mac stays a plain-text share target and nothing else`() {
        val manifest = listOf("src/main/AndroidManifest.xml", "app/src/main/AndroidManifest.xml")
            .map(::File).firstOrNull { it.exists() }
        assertTrue("AndroidManifest.xml not found from ${File(".").absolutePath}", manifest != null)
        val block = Regex("""<activity\s[^>]*android:name="\.OpenOnMacActivity".*?</activity>""", RegexOption.DOT_MATCHES_ALL)
            .find(manifest!!.readText())?.value
        assertTrue("OpenOnMacActivity not declared", block != null)
        assertTrue(block!!, block.contains("""android:exported="true""""))
        val actions = Regex("""<action android:name="([^"]+)"""").findAll(block).map { it.groupValues[1] }.toList()
        assertEquals(listOf("android.intent.action.SEND"), actions)
        assertTrue(actions.all(OpenUrl::isShare))
        assertEquals(listOf("text/plain"), Regex("""android:mimeType="([^"]+)"""").findAll(block).map { it.groupValues[1] }.toList())
        assertFalse("not reachable from a web page", block.contains("BROWSABLE"))
    }
}
