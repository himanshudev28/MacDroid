package com.droiddock.app

import android.Manifest
import android.content.ContentResolver
import android.content.Context
import android.content.pm.PackageManager
import android.os.Bundle
import android.provider.CallLog.Calls
import org.json.JSONArray
import org.json.JSONObject

/**
 * The phone's call history for the Mac's Calls screen (`call-log`, cap `calllog`).
 *
 * Request `{"type":"call-log","reqId","before":<ms|null>,"limit":50}`; reply
 * `{"type":"call-log","reqId","items":[{id,number,name,kind,date,duration}],"more"}` or
 * `{...,"error":"permission"}`. Pages run newest first; the next page asks for everything
 * `before` the oldest date it already has.
 *
 * Nothing is cached or stored here: every page is read from the system call log when asked for
 * and goes straight out, so there is nothing of it to wipe when a Mac is removed.
 */
object CallLogRepo {
    /** Advertised in `hello.caps`. Names the message, not the grant: see [reply] for a missing READ_CALL_LOG. */
    const val CAP = "calllog"

    const val DEFAULT_LIMIT = 50
    const val MAX_LIMIT = 100

    /** Extra rows read past the page, to answer `more` and to keep same-instant calls together. */
    private const val LOOKAHEAD = 8

    data class Row(
        val id: Long,
        val number: String,
        val name: String,
        val kind: String,
        /** Epoch milliseconds. */
        val date: Long,
        /** Seconds. */
        val duration: Long,
    )

    data class Page(val items: List<Row>, val more: Boolean)

    fun granted(ctx: Context): Boolean =
        ctx.checkSelfPermission(Manifest.permission.READ_CALL_LOG) == PackageManager.PERMISSION_GRANTED

    // ── Pure parts (unit-tested) ────────────────────────────────────────────

    /**
     * `CallLog.Calls.TYPE` as the wire's `kind`. Answered-on-another-device counts as an incoming
     * call, and so does any value this list does not know (Samsung and other makers add their own).
     */
    internal fun kindOf(type: Int): String = when (type) {
        Calls.INCOMING_TYPE -> "in"
        Calls.OUTGOING_TYPE -> "out"
        Calls.MISSED_TYPE -> "missed"
        Calls.VOICEMAIL_TYPE -> "voicemail"
        Calls.REJECTED_TYPE -> "rejected"
        Calls.BLOCKED_TYPE -> "blocked"
        else -> "in"
    }

    internal fun clampLimit(raw: Int): Int = if (raw <= 0) DEFAULT_LIMIT else raw.coerceAtMost(MAX_LIMIT)

    /** `before` as sent by the Mac: absent, null, zero or negative all mean "from the newest". */
    internal fun beforeOf(req: JSONObject): Long? =
        if (!req.has("before") || req.isNull("before")) null else req.optLong("before").takeIf { it > 0 }

    /**
     * Cut [rows] (newest first, read a little past [limit]) into one page.
     *
     * The next page is asked for by date alone (`date < before`), so calls that share the page's
     * last millisecond are kept on this page instead of being split across the boundary and lost.
     * [readCap] is how many rows the query was allowed to return.
     */
    internal fun page(rows: List<Row>, limit: Int, readCap: Int = Int.MAX_VALUE): Page {
        if (rows.size <= limit) return Page(rows, false)
        var end = limit
        val lastDate = rows[limit - 1].date
        while (end < rows.size && rows[end].date == lastDate) end++
        // Ran off the end of what was read while still inside a run of same-instant calls:
        // there may be more behind it, so do not tell the Mac the history ends here.
        return Page(rows.subList(0, end), end < rows.size || rows.size >= readCap)
    }

    /** A number the user can see and call back, or "" for a withheld or unknown caller. */
    internal fun visibleNumber(number: String?, presentation: Int): String {
        val n = number.orEmpty().trim()
        if (presentation != Calls.PRESENTATION_ALLOWED && presentation != 0) return ""
        // Some dialers store the old -1 / -2 / -3 markers in the number column itself.
        if (n.startsWith("-")) return ""
        return n
    }

    internal fun toJson(page: Page): JSONArray {
        val arr = JSONArray()
        for (r in page.items) {
            arr.put(
                JSONObject().put("id", r.id).put("number", r.number).put("name", r.name)
                    .put("kind", r.kind).put("date", r.date).put("duration", r.duration)
            )
        }
        return arr
    }

    // ── Query ───────────────────────────────────────────────────────────────

    /** One page, newest first. Throws SecurityException when READ_CALL_LOG is not granted. */
    fun query(ctx: Context, before: Long?, limit: Int): Page {
        val want = clampLimit(limit)
        val read = want + LOOKAHEAD
        // The row limit goes in twice. The call-log provider reads it from the URI
        // (`Calls.LIMIT_PARAM_KEY`); providers that follow the newer convention read
        // QUERY_ARG_LIMIT. A LIMIT inside the sort string is refused on Android 11+, so it is
        // never put there, and the loop below stops at `read` rows whatever the provider did.
        val uri = Calls.CONTENT_URI.buildUpon()
            .appendQueryParameter(Calls.LIMIT_PARAM_KEY, read.toString())
            .build()
        val args = Bundle().apply {
            if (before != null) {
                putString(ContentResolver.QUERY_ARG_SQL_SELECTION, "${Calls.DATE} < ?")
                putStringArray(ContentResolver.QUERY_ARG_SQL_SELECTION_ARGS, arrayOf(before.toString()))
            }
            putString(ContentResolver.QUERY_ARG_SQL_SORT_ORDER, "${Calls.DATE} DESC, ${Calls._ID} DESC")
            putInt(ContentResolver.QUERY_ARG_LIMIT, read)
        }
        val proj = arrayOf(
            Calls._ID, Calls.NUMBER, Calls.CACHED_NAME, Calls.TYPE, Calls.DATE, Calls.DURATION,
            Calls.NUMBER_PRESENTATION,
        )
        val rows = ArrayList<Row>(read)
        // One contact lookup per distinct number on the page, not per row.
        val names = HashMap<String, String>()
        ctx.contentResolver.query(uri, proj, args, null)?.use { c ->
            while (rows.size < read && c.moveToNext()) {
                val number = visibleNumber(c.getString(1), if (c.isNull(6)) 0 else c.getInt(6))
                var name = c.getString(2).orEmpty().trim()
                if (name.isEmpty() && number.isNotEmpty()) {
                    name = names.getOrPut(number) { ContactsRepo.nameFor(ctx, number).orEmpty() }
                }
                rows.add(
                    Row(
                        id = c.getLong(0),
                        number = number,
                        name = name,
                        kind = kindOf(if (c.isNull(3)) Calls.INCOMING_TYPE else c.getInt(3)),
                        date = c.getLong(4),
                        duration = c.getLong(5).coerceAtLeast(0),
                    )
                )
            }
        }
        return page(rows, want, read)
    }

    /** The whole reply for one `call-log` request. Never throws. */
    fun reply(ctx: Context, req: JSONObject): JSONObject {
        // The Mac's own id, echoed untouched whether it is a number or a string.
        val out = JSONObject().put("type", "call-log").put("reqId", req.opt("reqId") ?: 0)
        if (!granted(ctx)) return out.put("error", "permission")
        return try {
            val page = query(ctx, beforeOf(req), req.optInt("limit", DEFAULT_LIMIT))
            out.put("items", toJson(page)).put("more", page.more)
        } catch (e: SecurityException) {
            out.put("error", "permission")
        } catch (e: Exception) {
            out.put("error", e.message ?: "failed on phone")
        }
    }
}
