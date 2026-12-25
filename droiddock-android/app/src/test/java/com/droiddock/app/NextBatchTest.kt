package com.droiddock.app

import com.droiddock.app.link.TransportClass
import com.droiddock.app.link.TransportClassifier
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** Pure parts of phone status, Continue browsing and call history. */
class NextBatchTest {

    // ── Continue browsing: validation ───────────────────────────────────────

    @Test fun `http and https links with a host are accepted`() {
        assertEquals(OpenUrl.Link("https://example.com", "example.com"), OpenUrl.validate("https://example.com"))
        assertEquals("example.com", OpenUrl.validate("http://example.com/a/b?q=1#frag")?.host)
        assertEquals("example.com", OpenUrl.validate("  https://example.com/path  ")?.host)
        assertEquals("192.168.1.10", OpenUrl.validate("http://192.168.1.10:8080/")?.host)
        assertEquals("localhost", OpenUrl.validate("http://localhost:3000")?.host)
        assertEquals("[::1]", OpenUrl.validate("http://[::1]:8080/x")?.host)
        assertEquals("[2001:db8::1]", OpenUrl.validate("https://[2001:db8::1]/")?.host)
        assertEquals("b\u00fccher.example", OpenUrl.validate("https://b\u00fccher.example/")?.host)
        assertEquals("example.com", OpenUrl.validate("https://example.com?x=1")?.host)
        assertEquals("example.com", OpenUrl.validate("https://example.com#top")?.host)
        // Characters a strict URI parser refuses but browsers open.
        assertEquals("example.com", OpenUrl.validate("https://example.com/a|b?x={y}")?.host)
    }

    @Test fun `the scheme is lower-cased and the host is reported lower-case`() {
        val link = OpenUrl.validate("HTTPS://Example.COM/Path?Q=1")
        assertEquals("https://Example.COM/Path?Q=1", link?.url)
        assertEquals("example.com", link?.host)
    }

    @Test fun `anything that is not http or https is refused`() {
        for (bad in listOf(
            "javascript:alert(1)", "file:///etc/passwd", "intent://scan/#Intent;scheme=zxing;end",
            "content://com.android.contacts/contacts", "ftp://example.com/x", "tel:123", "sms:123",
            "data:text/html,<script>1</script>", "market://details?id=x", "droiddock://pair?x=1",
            "example.com", "//example.com", "https:/example.com", "https:example.com", "https//example.com",
            "about:blank", "chrome://settings", "ws://example.com", " ", "",
        )) assertNull(bad, OpenUrl.validate(bad))
        assertNull(OpenUrl.validate(null))
    }

    @Test fun `a link needs a real host`() {
        for (bad in listOf(
            "https://", "https:///path", "https://?q=1", "https://#x", "https://:443/", "https://user@/x",
            "https://.example.com", "https://exa mple.com", "https://ex..ample.com", "https://.",
            "https://...", "https://[]/", "https://[::1", "https://[::1]x/", "https://[zz::1]/", "https://[::1]:99999/",
            "https://example.com:99999/", "https://example.com:8a/", "https://exa%6dple.com/", "https://a:b:c/",
        )) assertNull(bad, OpenUrl.validate(bad))
        // A trailing dot is a fully qualified name.
        assertEquals("example.com.", OpenUrl.validate("https://example.com./x")?.host)
        assertEquals("example.com", OpenUrl.validate("https://example.com:/x")?.host)
    }

    @Test fun `links that disguise where they go are refused`() {
        // The part before @ is a user name; the browser goes to evil.example. Same rule as the Mac.
        assertNull(OpenUrl.validate("https://bank.com@evil.example/login"))
        assertNull(OpenUrl.validate("https://bank.com:pw@evil.example:8443/login"))
        assertNull(OpenUrl.validate("https://user@example.com/"))
        // Browsers read a backslash as a slash, which would make the two readings disagree.
        assertNull(OpenUrl.validate("https://bank.com\\@evil.example/"))
        assertNull(OpenUrl.validate("https://bank.com\\evil.example/"))
        // An @ after the path starts is part of the path, not a way to change the host.
        assertEquals("bank.com", OpenUrl.validate("https://bank.com/@evil.example")?.host)
        assertEquals("bank.com", OpenUrl.validate("https://bank.com?next=@evil.example")?.host)
        assertEquals("medium.com", OpenUrl.firstUrl("Read https://medium.com/@someone/a-post-123")?.host)
    }

    @Test fun `links from the Mac are rate limited like links to it`() {
        val limiter = OpenUrl.Limiter()
        for (i in 0 until 4) assertTrue(limiter.allow(1_000L + i))
        assertFalse(limiter.allow(1_010))
        assertFalse(limiter.allow(10_999))
        // The first one leaves the window ten seconds after it arrived.
        assertTrue(limiter.allow(11_000))
        assertFalse(limiter.allow(11_000))
        assertTrue(limiter.allow(60_000))
    }

    @Test fun `whitespace and control characters are refused`() {
        assertNull(OpenUrl.validate("https://example.com/a b"))
        assertNull(OpenUrl.validate("https://example.com/a\nb"))
        assertNull(OpenUrl.validate("https://example.com/a\tb"))
        assertNull(OpenUrl.validate("https://example.com/\u0000"))
        assertNull(OpenUrl.validate("https://example.com/\u007f"))
    }

    @Test fun `the length limit is 2048 bytes`() {
        val prefix = "https://example.com/"
        val exact = prefix + "a".repeat(OpenUrl.MAX_BYTES - prefix.length)
        assertEquals(OpenUrl.MAX_BYTES, exact.length)
        assertEquals(exact, OpenUrl.validate(exact)?.url)
        assertNull(OpenUrl.validate(exact + "a"))
        // Counted in bytes: 1000 two-byte letters fit, 1100 do not, though both are under 2048 characters.
        assertEquals("example.com", OpenUrl.validate(prefix + "\u00e9".repeat(1000))?.host)
        assertNull(OpenUrl.validate(prefix + "\u00e9".repeat(1100)))
    }

    // ── Continue browsing: finding the link in shared text ──────────────────

    @Test fun `the first link is pulled out of shared text`() {
        assertEquals("https://example.com/a", OpenUrl.firstUrl("https://example.com/a")?.url)
        assertEquals("https://example.com/a", OpenUrl.firstUrl("A page title\nhttps://example.com/a")?.url)
        assertEquals("https://one.example/x", OpenUrl.firstUrl("see https://one.example/x and https://two.example/y")?.url)
        assertEquals("http://example.com", OpenUrl.firstUrl("old site: HTTP://example.com")?.url)
        assertEquals(
            "https://youtu.be/dQw4w9WgXcQ?si=abc_DEF-1",
            OpenUrl.firstUrl("Watch this! https://youtu.be/dQw4w9WgXcQ?si=abc_DEF-1")?.url
        )
    }

    @Test fun `punctuation around a link is not part of it`() {
        assertEquals("https://example.com/a", OpenUrl.firstUrl("Look at https://example.com/a.")?.url)
        assertEquals("https://example.com/a", OpenUrl.firstUrl("(https://example.com/a)")?.url)
        assertEquals("https://example.com/a", OpenUrl.firstUrl("Is it https://example.com/a?!")?.url)
        assertEquals("https://example.com/a", OpenUrl.firstUrl("<https://example.com/a>")?.url)
        assertEquals("https://example.com/a", OpenUrl.firstUrl("\"https://example.com/a\", he said")?.url)
        assertEquals("https://example.com/a", OpenUrl.firstUrl("link [https://example.com/a].")?.url)
        // Brackets that belong to the link stay.
        assertEquals(
            "https://en.wikipedia.org/wiki/Mercury_(planet)",
            OpenUrl.firstUrl("See https://en.wikipedia.org/wiki/Mercury_(planet).")?.url
        )
        assertEquals(
            "https://en.wikipedia.org/wiki/Mercury_(planet)",
            OpenUrl.firstUrl("(see https://en.wikipedia.org/wiki/Mercury_(planet))")?.url
        )
        assertEquals("https://example.com/a?b=1", OpenUrl.trimTrailing("https://example.com/a?b=1...;"))
    }

    @Test fun `a bare www address opens over https`() {
        assertEquals("https://www.example.com/x", OpenUrl.firstUrl("go to www.example.com/x now")?.url)
        assertEquals("https://WWW.Example.com", OpenUrl.firstUrl("WWW.Example.com")?.url)
        // Not a bare address: part of an e-mail address or another word.
        assertNull(OpenUrl.firstUrl("mail me at joe@www.example.com"))
        assertNull(OpenUrl.firstUrl("awww.example.com"))
        // A real link later in the text still wins over nothing.
        assertEquals("https://www.example.com/", OpenUrl.firstUrl("https://www.example.com/")?.url)
    }

    @Test fun `text without a usable link gives nothing`() {
        assertNull(OpenUrl.firstUrl(null))
        assertNull(OpenUrl.firstUrl(""))
        assertNull(OpenUrl.firstUrl("   \n "))
        assertNull(OpenUrl.firstUrl("just some words, no link"))
        assertNull(OpenUrl.firstUrl("ftp://example.com/file and tel:12345"))
        assertNull(OpenUrl.firstUrl("https://"))
        // A broken first candidate does not hide a good second one.
        assertEquals("https://good.example/", OpenUrl.firstUrl("https://.bad https://good.example/")?.url)
    }

    // ── Continue browsing: the message, and the routing decisions ───────────

    @Test fun `the message carries the link and a title only when there is one`() {
        val link = OpenUrl.validate("https://example.com/a")!!
        val plain = OpenUrl.message(link, null)
        assertEquals("open-url", plain.getString("type"))
        assertEquals("https://example.com/a", plain.getString("url"))
        assertFalse(plain.has("title"))
        assertEquals("Example page", OpenUrl.message(link, "  Example\n page ").getString("title"))
        assertFalse(OpenUrl.message(link, "   ").has("title"))
        // Browsers that put the address itself in the subject add nothing by it.
        assertFalse(OpenUrl.message(link, "https://example.com/a").has("title"))
        assertFalse(OpenUrl.message(link, "https://other.example/").has("title"))
        val long = OpenUrl.message(link, "x".repeat(500)).getString("title")
        assertEquals(200, long.length)
        assertTrue(long.endsWith("\u2026"))
    }

    @Test fun `open-url and call-log never ride Bluetooth in either direction`() {
        val url = JSONObject().put("type", "open-url").put("url", "https://example.com")
        val log = JSONObject().put("type", "call-log").put("reqId", 1)
        for (dir in TransportClassifier.Dir.values()) {
            assertEquals(TransportClass.WIFI, TransportClassifier.classOf(url, dir))
            assertEquals(TransportClass.WIFI, TransportClassifier.classOf(log, dir))
        }
    }

    @Test fun `a link from the Mac opens directly only when Android allows it and the user can see it`() {
        assertEquals(OpenUrl.Route.OPEN, OpenUrl.route(canDrawOverlays = true, locked = false, screenOn = true))
        assertEquals(OpenUrl.Route.NOTIFY, OpenUrl.route(canDrawOverlays = false, locked = false, screenOn = true))
        assertEquals(OpenUrl.Route.NOTIFY, OpenUrl.route(canDrawOverlays = true, locked = true, screenOn = true))
        assertEquals(OpenUrl.Route.NOTIFY, OpenUrl.route(canDrawOverlays = true, locked = false, screenOn = false))
        assertEquals(OpenUrl.Route.NOTIFY, OpenUrl.route(canDrawOverlays = false, locked = true, screenOn = false))
    }

    @Test fun `sending says why it did not happen`() {
        val link = OpenUrl.validate("https://example.com")
        assertEquals(OpenUrl.SendResult.NO_LINK, OpenUrl.sendDecision(null, connected = true, macHasCap = true))
        assertEquals(OpenUrl.SendResult.NO_LINK, OpenUrl.sendDecision(null, connected = false, macHasCap = false))
        assertEquals(OpenUrl.SendResult.NOT_SENT, OpenUrl.sendDecision(link, connected = false, macHasCap = false))
        assertEquals(OpenUrl.SendResult.MAC_TOO_OLD, OpenUrl.sendDecision(link, connected = true, macHasCap = false))
        assertEquals(OpenUrl.SendResult.SENT, OpenUrl.sendDecision(link, connected = true, macHasCap = true))
    }

    // ── Phone status ────────────────────────────────────────────────────────

    @Test fun `signal is bars 0 to 4 or nothing`() {
        for (l in 0..4) assertEquals(l, PhoneStatus.quantiseSignal(l, simReady = true))
        assertEquals(4, PhoneStatus.quantiseSignal(5, simReady = true))
        assertEquals(4, PhoneStatus.quantiseSignal(99, simReady = true))
        assertNull(PhoneStatus.quantiseSignal(-1, simReady = true))
        assertNull(PhoneStatus.quantiseSignal(null, simReady = true))
        // No usable SIM: no bars at all, not "zero bars".
        assertNull(PhoneStatus.quantiseSignal(3, simReady = false))
        assertNull(PhoneStatus.quantiseSignal(0, simReady = false))
    }

    @Test fun `network types map to a generation`() {
        val none = 0
        assertEquals("5g", PhoneStatus.generationOf(20, none))      // NR
        assertEquals("4g", PhoneStatus.generationOf(13, none))      // LTE
        assertEquals("4g", PhoneStatus.generationOf(19, none))      // LTE_CA
        for (t in listOf(3, 5, 6, 8, 9, 10, 12, 14, 15, 17)) assertEquals("type $t", "3g", PhoneStatus.generationOf(t, none))
        for (t in listOf(1, 2, 4, 7, 11, 16)) assertEquals("type $t", "2g", PhoneStatus.generationOf(t, none))
        assertNull(PhoneStatus.generationOf(0, none))               // UNKNOWN
        assertNull(PhoneStatus.generationOf(18, none))              // IWLAN: data over Wi-Fi calling
        assertNull(PhoneStatus.generationOf(999, none))
    }

    @Test fun `non-standalone 5G is 5G although the radio reports LTE`() {
        assertEquals("5g", PhoneStatus.generationOf(13, 3))  // NR_NSA
        assertEquals("5g", PhoneStatus.generationOf(13, 4))  // NR_NSA_MMWAVE
        assertEquals("5g", PhoneStatus.generationOf(13, 5))  // NR_ADVANCED
        // LTE-CA and LTE-Advanced-Pro overrides are still 4G.
        assertEquals("4g", PhoneStatus.generationOf(13, 1))
        assertEquals("4g", PhoneStatus.generationOf(13, 2))
    }

    @Test fun `net is wifi, a generation, none, or left out`() {
        assertEquals("none", PhoneStatus.netOf(online = false, wifi = false, cellular = false, generation = null))
        // Offline wins even over stale transport flags.
        assertEquals("none", PhoneStatus.netOf(online = false, wifi = true, cellular = true, generation = "4g"))
        assertEquals("wifi", PhoneStatus.netOf(online = true, wifi = true, cellular = false, generation = "5g"))
        assertEquals("5g", PhoneStatus.netOf(online = true, wifi = false, cellular = true, generation = "5g"))
        assertEquals("2g", PhoneStatus.netOf(online = true, wifi = false, cellular = true, generation = "2g"))
        // Mobile data without the Phone permission: generation unknown, so say nothing.
        assertNull(PhoneStatus.netOf(online = true, wifi = false, cellular = true, generation = null))
        // Ethernet or unknown.
        assertNull(PhoneStatus.netOf(online = true, wifi = false, cellular = false, generation = "4g"))
    }

    @Test fun `ringer modes map to the three words`() {
        assertEquals("silent", PhoneStatus.ringerOf(0))
        assertEquals("vibrate", PhoneStatus.ringerOf(1))
        assertEquals("normal", PhoneStatus.ringerOf(2))
        assertNull(PhoneStatus.ringerOf(3))
        assertNull(PhoneStatus.ringerOf(-1))
        assertNull(PhoneStatus.ringerOf(null))
    }

    @Test fun `status fields are added only when known`() {
        val full = JSONObject().put("type", "device-info")
        PhoneStatus.addTo(full, PhoneStatus.Reading(signal = 3, net = "4g", ringer = "vibrate"))
        assertEquals(3, full.getInt("signal"))
        assertEquals("4g", full.getString("net"))
        assertEquals("vibrate", full.getString("ringer"))
        val zero = JSONObject()
        PhoneStatus.addTo(zero, PhoneStatus.Reading(signal = 0, net = "none", ringer = null))
        assertEquals(0, zero.getInt("signal")) // zero bars is a value, not "unknown"
        assertEquals("none", zero.getString("net"))
        assertFalse(zero.has("ringer"))
        val empty = JSONObject()
        PhoneStatus.addTo(empty, PhoneStatus.Reading(null, null, null))
        assertFalse(empty.has("signal"))
        assertFalse(empty.has("net"))
        assertFalse(empty.has("ringer"))
    }

    // ── The push rule: only on change, at most once per 30 s ────────────────

    private fun key(battery: Int? = 80, charging: Boolean = false, signal: Int? = 3, net: String? = "wifi", ringer: String? = "normal") =
        DeviceInfo.Key(battery, charging, PhoneStatus.Reading(signal, net, ringer))

    @Test fun `the first push always goes and an unchanged reading never goes again`() {
        val gate = PushGate<DeviceInfo.Key>(DeviceInfo.MIN_GAP_MS)
        assertTrue(gate.shouldPush(key(), 1_000))
        gate.sent(key(), 1_000)
        assertFalse(gate.shouldPush(key(), 1_001))
        assertFalse(gate.shouldPush(key(), 31_000))
        assertFalse(gate.shouldPush(key(), 10 * 3_600_000L))
    }

    @Test fun `a change inside 30 seconds waits, and goes with the next event after`() {
        val gate = PushGate<DeviceInfo.Key>(DeviceInfo.MIN_GAP_MS)
        gate.sent(key(signal = 3), 0)
        // Signal flickers 3 -> 2 after 5 s: too soon.
        assertFalse(gate.shouldPush(key(signal = 2), 5_000))
        assertTrue(gate.cooling(5_000))
        assertFalse(gate.shouldPush(key(signal = 2), 29_999))
        // Exactly 30 s on, the still-different reading goes.
        assertFalse(gate.cooling(30_000))
        assertTrue(gate.shouldPush(key(signal = 2), 30_000))
        gate.sent(key(signal = 2), 30_000)
        assertFalse(gate.shouldPush(key(signal = 2), 60_000))
    }

    @Test fun `a value that flickers and comes back sends nothing`() {
        val gate = PushGate<DeviceInfo.Key>(DeviceInfo.MIN_GAP_MS)
        gate.sent(key(signal = 3), 0)
        assertFalse(gate.shouldPush(key(signal = 1), 10_000))
        // Back to what the Mac already has by the time the gap is over.
        assertFalse(gate.shouldPush(key(signal = 3), 40_000))
    }

    @Test fun `every shown value counts as a change`() {
        val gate = PushGate<DeviceInfo.Key>(DeviceInfo.MIN_GAP_MS)
        gate.sent(key(), 0)
        val later = 60_000L
        assertTrue(gate.shouldPush(key(battery = 79), later))
        assertTrue(gate.shouldPush(key(charging = true), later))
        assertTrue(gate.shouldPush(key(signal = 4), later))
        assertTrue(gate.shouldPush(key(signal = null), later))
        assertTrue(gate.shouldPush(key(net = "5g"), later))
        assertTrue(gate.shouldPush(key(ringer = "silent"), later))
        assertFalse(gate.shouldPush(key(), later))
    }

    @Test fun `at most one push per 30 seconds however often things change`() {
        val gate = PushGate<DeviceInfo.Key>(DeviceInfo.MIN_GAP_MS)
        var pushes = 0
        // Ten minutes of a signal that changes every second.
        for (second in 0 until 600) {
            val now = second * 1_000L
            val k = key(signal = second % 5)
            if (gate.shouldPush(k, now)) {
                gate.sent(k, now)
                pushes++
            }
        }
        assertTrue("pushes=$pushes", pushes <= 20)
        assertTrue("pushes=$pushes", pushes >= 2)
    }

    @Test fun `a forced push ignores the gate, and a failed one is forgotten`() {
        val gate = PushGate<DeviceInfo.Key>(DeviceInfo.MIN_GAP_MS)
        gate.sent(key(), 0)
        // Link-up: the new Mac knows nothing, so send even though nothing changed.
        assertTrue(gate.shouldPush(key(), 1_000, force = true))
        // A push that never left must not count as "the Mac has this".
        gate.sent(key(signal = 1), 40_000)
        gate.failed(key(signal = 1))
        assertFalse(gate.cooling(40_001))
        assertTrue(gate.shouldPush(key(signal = 1), 40_001))
        // After the link drops, the next Mac starts from nothing.
        gate.sent(key(), 50_000)
        gate.reset()
        assertTrue(gate.shouldPush(key(), 50_001))
    }

    // ── Call history ────────────────────────────────────────────────────────

    @Test fun `call types map to the wire kinds`() {
        assertEquals("in", CallLogRepo.kindOf(1))
        assertEquals("out", CallLogRepo.kindOf(2))
        assertEquals("missed", CallLogRepo.kindOf(3))
        assertEquals("voicemail", CallLogRepo.kindOf(4))
        assertEquals("rejected", CallLogRepo.kindOf(5))
        assertEquals("blocked", CallLogRepo.kindOf(6))
        // Answered on another device, and maker-specific or unknown types: an incoming call.
        assertEquals("in", CallLogRepo.kindOf(7))
        for (odd in listOf(0, -1, 8, 10, 100, 500, 1000, Int.MAX_VALUE)) assertEquals("type $odd", "in", CallLogRepo.kindOf(odd))
    }

    @Test fun `the limit defaults to 50 and is capped at 100`() {
        assertEquals(50, CallLogRepo.clampLimit(50))
        assertEquals(1, CallLogRepo.clampLimit(1))
        assertEquals(100, CallLogRepo.clampLimit(100))
        assertEquals(100, CallLogRepo.clampLimit(101))
        assertEquals(100, CallLogRepo.clampLimit(1_000_000))
        assertEquals(50, CallLogRepo.clampLimit(0))
        assertEquals(50, CallLogRepo.clampLimit(-3))
    }

    @Test fun `before is optional`() {
        assertNull(CallLogRepo.beforeOf(JSONObject()))
        assertNull(CallLogRepo.beforeOf(JSONObject().put("before", JSONObject.NULL)))
        assertNull(CallLogRepo.beforeOf(JSONObject().put("before", 0)))
        assertNull(CallLogRepo.beforeOf(JSONObject().put("before", -5)))
        assertEquals(1_700_000_000_000L, CallLogRepo.beforeOf(JSONObject().put("before", 1_700_000_000_000L)))
        // A Mac that sends the number as a JSON float still works.
        assertEquals(1_700_000_000_000L, CallLogRepo.beforeOf(JSONObject("""{"before":1.7E12}""")))
    }

    private fun row(id: Long, date: Long) = CallLogRepo.Row(id, "+15550100", "", "in", date, 0)

    @Test fun `a page is cut at the limit and says whether more follows`() {
        val rows = (1L..10L).map { row(it, 1_000 - it) }
        val all = CallLogRepo.page(rows, 10)
        assertEquals(10, all.items.size)
        assertFalse(all.more)
        val some = CallLogRepo.page(rows, 4)
        assertEquals(listOf(1L, 2L, 3L, 4L), some.items.map { it.id })
        assertTrue(some.more)
        val empty = CallLogRepo.page(emptyList(), 50)
        assertTrue(empty.items.isEmpty())
        assertFalse(empty.more)
    }

    @Test fun `calls in the same millisecond stay on one page`() {
        // Ids 3, 4 and 5 share a date. The next page asks for `date < that`, so splitting them
        // across the boundary would lose 4 and 5.
        val rows = listOf(row(1, 900), row(2, 800), row(3, 700), row(4, 700), row(5, 700), row(6, 600))
        val page = CallLogRepo.page(rows, 3)
        assertEquals(listOf(1L, 2L, 3L, 4L, 5L), page.items.map { it.id })
        assertTrue(page.more)
        // The tie runs to the end of what was read: no more, unless the read itself was cut short.
        val tail = listOf(row(1, 900), row(2, 700), row(3, 700))
        assertFalse(CallLogRepo.page(tail, 2).more)
        assertTrue(CallLogRepo.page(tail, 2, readCap = 3).more)
    }

    @Test fun `withheld and unknown callers have no number`() {
        assertEquals("+15550100", CallLogRepo.visibleNumber(" +15550100 ", 1)) // PRESENTATION_ALLOWED
        assertEquals("+15550100", CallLogRepo.visibleNumber("+15550100", 0))   // column missing
        assertEquals("", CallLogRepo.visibleNumber("+15550100", 2))            // RESTRICTED
        assertEquals("", CallLogRepo.visibleNumber("", 3))                     // UNKNOWN
        assertEquals("", CallLogRepo.visibleNumber(null, 1))
        assertEquals("", CallLogRepo.visibleNumber("-1", 1))
        assertEquals("", CallLogRepo.visibleNumber("-2", 1))
    }

    @Test fun `items carry exactly the six agreed fields`() {
        val arr = CallLogRepo.toJson(
            CallLogRepo.Page(listOf(CallLogRepo.Row(42, "+15550100", "Ada", "missed", 1_700_000_000_000L, 0)), more = true)
        )
        assertEquals(1, arr.length())
        val o = arr.getJSONObject(0)
        assertEquals(setOf("id", "number", "name", "kind", "date", "duration"), o.keys().asSequence().toSet())
        assertEquals(42L, o.getLong("id"))
        assertEquals("+15550100", o.getString("number"))
        assertEquals("Ada", o.getString("name"))
        assertEquals("missed", o.getString("kind"))
        assertEquals(1_700_000_000_000L, o.getLong("date"))
        assertEquals(0L, o.getLong("duration"))
    }
}
