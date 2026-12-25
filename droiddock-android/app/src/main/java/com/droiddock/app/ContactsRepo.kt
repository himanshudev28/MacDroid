package com.droiddock.app

import android.content.Context
import android.provider.ContactsContract
import org.json.JSONArray
import org.json.JSONObject

object ContactsRepo {
    /** One row per contact (first number), name-sorted, with starred flag. */
    fun list(ctx: Context, max: Int = 3000): JSONArray {
        val arr = JSONArray()
        val seen = HashSet<Long>()
        val proj = arrayOf(
            ContactsContract.CommonDataKinds.Phone.CONTACT_ID,
            ContactsContract.CommonDataKinds.Phone.DISPLAY_NAME,
            ContactsContract.CommonDataKinds.Phone.NUMBER,
            ContactsContract.CommonDataKinds.Phone.STARRED
        )
        ctx.contentResolver.query(
            ContactsContract.CommonDataKinds.Phone.CONTENT_URI,
            proj, null, null,
            "${ContactsContract.CommonDataKinds.Phone.DISPLAY_NAME} COLLATE NOCASE ASC"
        )?.use { c ->
            while (c.moveToNext() && arr.length() < max) {
                val id = c.getLong(0)
                if (!seen.add(id)) continue // collapse multiple numbers to one card
                val name = c.getString(1) ?: continue
                arr.put(
                    JSONObject()
                        .put("name", name)
                        .put("number", c.getString(2) ?: "")
                        .put("starred", c.getInt(3) == 1)
                )
            }
        }
        return arr
    }

    /**
     * The saved contact name for [number], or null when there is none, the number is empty, or
     * Contacts access is not granted. One indexed lookup; callers that resolve many rows should
     * remember the answer per number.
     */
    fun nameFor(ctx: Context, number: String): String? {
        if (number.isBlank()) return null
        return runCatching {
            val uri = android.net.Uri.withAppendedPath(
                ContactsContract.PhoneLookup.CONTENT_FILTER_URI, android.net.Uri.encode(number)
            )
            ctx.contentResolver.query(
                uri, arrayOf(ContactsContract.PhoneLookup.DISPLAY_NAME), null, null, null
            )?.use { c -> if (c.moveToFirst()) c.getString(0)?.trim()?.takeIf { it.isNotEmpty() } else null }
        }.getOrNull()
    }
}
