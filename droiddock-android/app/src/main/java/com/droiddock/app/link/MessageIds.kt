package com.droiddock.app.link

import org.json.JSONObject
import java.util.concurrent.atomic.AtomicLong

/**
 * `mid` support (BLE-DESIGN §7): ids for the few messages that must never be
 * shown twice when a handover makes the phone resend them, a receiver-side LRU
 * that swallows repeats, and a 30 s ring of what went out on which link.
 */
object MessageIds {
    /** Types that carry a `mid` (notification, removal, call, clipboard). */
    val STAMPED = setOf("notification", "notification-removed", "call", "clipboard")

    private val prefix: String = run {
        val r = java.security.SecureRandom()
        buildString { repeat(6) { append("0123456789abcdefghijklmnopqrstuvwxyz"[r.nextInt(36)]) } }
    }
    private val seq = AtomicLong(0)
    fun next(): String = "$prefix-${seq.incrementAndGet()}"

    /**
     * Whether a sent message may be kept for a resend after a handover. A clipboard text flagged
     * `sensitive` (a password) is sent exactly once: it is never held anywhere it could be sent
     * from again.
     */
    fun replayable(msg: JSONObject): Boolean = msg.has("mid") && !msg.optBoolean("sensitive")

    private fun isCall(msg: JSONObject) = msg.optString("type") == "call"

    /**
     * Whether an undelivered message may wait for the next link after a full disconnect. "Ringing" and
     * "active" may not: the call can be over by the time a link is back, its `idle` had no link to go
     * out on, and the Mac would pause its music (and show a pop-up) for a call that no longer exists.
     * `idle` may: it is still true, and clears whatever the Mac kept if it never noticed the drop.
     */
    fun holdable(msg: JSONObject): Boolean = !isCall(msg) || msg.optString("state") == "idle"

    /**
     * What was in flight when the last link dropped, kept for [keepMs] for the next link to the
     * SAME Mac. [owner] is that Mac's pairing token: a link to any other Mac gets nothing, so
     * notifications, calls and clipboard text meant for one Mac never reach another.
     */
    class ReplayHold(private val keepMs: Long = 120_000, private val clock: () -> Long = System::currentTimeMillis) {
        private val msgs = ArrayList<JSONObject>()
        private var until = 0L
        private var owner: String? = null

        @Synchronized fun put(lost: List<JSONObject>, owner: String?) {
            val keep = lost.filter(::holdable)
            if (keep.isEmpty() || owner.isNullOrEmpty()) return
            if (owner != this.owner) msgs.clear()
            this.owner = owner
            msgs.addAll(keep)
            until = clock() + keepMs
        }

        /** Hand over what is held for [owner] if it is still fresh; the hold is emptied either way. */
        @Synchronized fun take(owner: String?): List<JSONObject> {
            val ok = !owner.isNullOrEmpty() && owner == this.owner && clock() < until
            val out = if (ok) msgs.toList() else emptyList()
            clear()
            return out
        }

        @Synchronized fun clear() {
            msgs.clear()
            owner = null
            until = 0L
        }
    }

    /** Last [cap] ids seen; `seenBefore` records and reports in one step. */
    class Lru(private val cap: Int = 512) {
        private val map = object : LinkedHashMap<String, Unit>(cap + 1, 0.75f, false) {
            override fun removeEldestEntry(e: MutableMap.MutableEntry<String, Unit>?) = size > cap
        }
        @Synchronized fun seenBefore(mid: String): Boolean = map.put(mid, Unit) != null
    }

    /** Messages with a `mid` sent in the last [windowMs], tagged by link id. */
    class ReplayRing(private val windowMs: Long = 30_000, private val clock: () -> Long = System::currentTimeMillis) {
        private class Entry(val at: Long, val linkId: Long, val msg: JSONObject)
        private val entries = ArrayDeque<Entry>()

        @Synchronized fun record(linkId: Long, msg: JSONObject) {
            val now = clock()
            prune(now)
            entries.addLast(Entry(now, linkId, msg))
            while (entries.size > 128) entries.removeFirst()
        }

        /**
         * Remove and return [linkId]'s still-fresh entries, oldest first. Of the `call` messages only the
         * newest on any link is worth resending: "active" from this link must not overtake the "idle"
         * that already went out on the other one.
         */
        @Synchronized fun drain(linkId: Long): List<JSONObject> {
            prune(clock())
            val lastCall = entries.lastOrNull { isCall(it.msg) }
            val out = entries.filter { it.linkId == linkId && (!isCall(it.msg) || it === lastCall) }.map { it.msg }
            entries.removeAll { it.linkId == linkId }
            return out
        }

        private fun prune(now: Long) {
            while (entries.isNotEmpty() && now - entries.first().at > windowMs) entries.removeFirst()
        }
    }
}
