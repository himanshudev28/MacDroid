package com.droiddock.app

import com.droiddock.app.link.TransportClass
import com.droiddock.app.link.TransportClassifier
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.async
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.runBlocking
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import java.util.concurrent.ConcurrentHashMap

class LinkFeaturesTest {
    // ---- automation broadcasts: the guard ----
    private val key = "0123456789abcdef0123456789abcdef"
    private fun decide(enabled: Boolean = true, stored: String? = key, action: String? = Automation.ACTION_PAUSE,
                       k: String? = key, minutes: String? = null) =
        Automation.decide(enabled, stored, action, k, minutes)

    @Test fun `a broadcast does nothing unless the feature is on and the key matches`() {
        assertEquals(Automation.Decision.Ignore, decide(enabled = false))
        assertEquals(Automation.Decision.Ignore, decide(stored = null))
        assertEquals(Automation.Decision.Ignore, decide(stored = ""))
        assertEquals(Automation.Decision.Ignore, decide(k = null))
        assertEquals(Automation.Decision.Ignore, decide(k = ""))
        assertEquals(Automation.Decision.Ignore, decide(k = key.dropLast(1)))
        assertEquals(Automation.Decision.Ignore, decide(k = key.uppercase()))
        assertEquals(Automation.Decision.Ignore, decide(stored = "", k = ""))
        assertEquals(Automation.Decision.Ignore, decide(action = Automation.ACTION_RESUME, k = "wrong"))
        assertEquals(Automation.Decision.Ignore, decide(action = "com.droiddock.app.action.UNPAIR"))
        assertEquals(Automation.Decision.Ignore, decide(action = null))
    }

    @Test fun `pause and resume with the key`() {
        assertEquals(Automation.Decision.Pause(null), decide())
        assertEquals(Automation.Decision.Pause(30 * 60_000L), decide(minutes = "30"))
        assertEquals(Automation.Decision.Pause(60_000L), decide(minutes = " 1 "))
        assertEquals(Automation.Decision.Pause(Automation.MAX_MINUTES * 60_000L), decide(minutes = "${Automation.MAX_MINUTES}"))
        assertEquals(Automation.Decision.Resume, decide(action = Automation.ACTION_RESUME))
        // minutes means nothing on a resume
        assertEquals(Automation.Decision.Resume, decide(action = Automation.ACTION_RESUME, minutes = "abc"))
    }

    @Test fun `a bad duration is refused rather than guessed`() {
        for (bad in listOf("0", "-5", "abc", "", "1.5", "${Automation.MAX_MINUTES + 1}", "99999999999")) {
            assertEquals(bad, Automation.Decision.Ignore, decide(minutes = bad))
        }
    }

    @Test fun `keys are 128 random bits in hex`() {
        val a = Automation.newKey()
        val b = Automation.newKey()
        assertEquals(32, a.length)
        assertTrue(a.all { it in "0123456789abcdef" })
        assertTrue(a != b)
    }

    // ---- lock state ----
    @Test fun `lock state message shape and Bluetooth class match the Mac`() {
        val m = LockState.message(locked = true, screenOn = false)
        assertEquals("lock-state", m.getString("type"))
        assertTrue(m.getBoolean("locked"))
        assertFalse(m.getBoolean("screenOn"))
        // transport_class.rs lists "lock-state" in P2M_ANY; both sides must agree.
        assertEquals(TransportClass.ANY, TransportClassifier.classOf(m, TransportClassifier.Dir.PHONE_TO_MAC))
        assertEquals(TransportClass.WIFI, TransportClassifier.classOf(m, TransportClassifier.Dir.MAC_TO_PHONE))
    }

    @Test fun `lock state is sent on a fresh link and then only when it changes`() {
        val locked = true to false
        assertTrue(LockState.shouldSend(null, locked, force = false))
        assertFalse(LockState.shouldSend(locked, locked, force = false))
        assertTrue(LockState.shouldSend(locked, locked, force = true))
        assertTrue(LockState.shouldSend(locked, false to true, force = false))
    }

    // ---- sensitive clipboard: wire shape ----
    @Test fun `a sensitive clipboard message is still a clipboard message for Bluetooth`() {
        val m = JSONObject().put("type", "clipboard").put("text", "hunter2").put("sensitive", true)
        assertEquals(TransportClass.ANY, TransportClassifier.classOf(m, TransportClassifier.Dir.PHONE_TO_MAC))
    }

    // ---- requests to the Mac: never wait forever, never leak ----
    @Test fun `a request that cannot be sent fails at once and leaves nothing behind`() = runBlocking {
        val pending = ConcurrentHashMap<String, CompletableDeferred<String>>()
        try {
            awaitReply(pending, "r1", 5_000) { false }
            fail("expected NotSentException")
        } catch (_: NotSentException) {
        }
        assertTrue(pending.isEmpty())
    }

    @Test fun `a request the Mac never answers times out and leaves nothing behind`() = runBlocking {
        val pending = ConcurrentHashMap<String, CompletableDeferred<String>>()
        val started = System.nanoTime()
        assertNull(awaitReply(pending, "r1", 80) { true })
        assertTrue((System.nanoTime() - started) / 1_000_000 < 3_000)
        assertTrue(pending.isEmpty())
    }

    @Test fun `a reply is delivered, even one that arrives during the send`() = runBlocking {
        val pending = ConcurrentHashMap<String, CompletableDeferred<String>>()
        val got = awaitReply(pending, "r1", 5_000) { pending["r1"]!!.complete("hello"); true }
        assertEquals("hello", got)
        assertTrue(pending.isEmpty())
    }

    @Test fun `a cancelled request removes its entry`() = runBlocking {
        val pending = ConcurrentHashMap<String, CompletableDeferred<String>>()
        val job = async(start = CoroutineStart.UNDISPATCHED) { awaitReply(pending, "r1", 60_000) { true } }
        assertEquals(1, pending.size)
        job.cancelAndJoin()
        assertTrue(pending.isEmpty())
    }
}
