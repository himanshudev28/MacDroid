package com.droiddock.app

import android.content.ClipDescription
import android.content.ClipboardManager
import android.content.Context

/**
 * Sensitive clipboard content (passwords, one-time codes from a password manager).
 *
 * Android lets the copying app mark a clip with the `IS_SENSITIVE` extra (the constant is
 * API 33, the key works on every version, and password managers set it everywhere).
 *
 * What this can and cannot promise: the mark is on the clipboard, and Android lets an app read
 * the clipboard only while that app has focus. So the mark is seen when the user sends from
 * DroidDock itself (tile, Clipboard tab, share target) and when a copy happens while DroidDock
 * is on screen. A copy made in another app is invisible to this check; the automatic path
 * relies on its own password-field test for those ([ClipAccessibilityService]).
 *
 * A clip that is known to be sensitive:
 *  - is never sent to the Mac by the automatic paths;
 *  - is never queued for a later reconnect, never kept in the phone's clipboard history and
 *    never recorded for a resend after a handover ([plan], `MessageIds.replayable`);
 *  - when the user sends it on purpose, goes out once with `"sensitive": true`, and a Mac with
 *    the [CAP] cap writes it with the nspasteboard.org "concealed" marker so clipboard managers
 *    on the Mac skip it too;
 *  - is not sent at all to a Mac without that cap, which would put it on the pasteboard like any
 *    other text. The user is told why ([REFUSED_TEXT]).
 */
object ClipGuard {
    /** The Mac's cap for "I conceal a clip flagged sensitive". */
    const val CAP = "clipsensitive"

    /** English key of the message shown when a sensitive copy is not sent to an older Mac. */
    const val REFUSED_TEXT = "Not sent. Update DroidDock on your Mac to send passwords safely."

    /** `ClipDescription.EXTRA_IS_SENSITIVE`, spelled out because the constant needs API 33. */
    internal const val EXTRA_IS_SENSITIVE = "android.content.extra.IS_SENSITIVE"

    /** What to do with one copy headed for the Mac. */
    data class Plan(
        /** Put it on the wire now. */
        val send: Boolean,
        /** Send it with `"sensitive": true`. */
        val flag: Boolean,
        /** Remember it for the next reconnect if it does not go out. */
        val queue: Boolean,
        /** Keep it in the phone's clipboard history once sent. */
        val history: Boolean,
        /** Not sent because this Mac cannot conceal it. */
        val refused: Boolean,
    )

    /**
     * The rule for every text copy. [macConceals]: the linked Mac advertises [CAP].
     * An ordinary copy is sent, kept in history, and queued while offline. A sensitive one is
     * sent once to a Mac that conceals it and otherwise goes nowhere: not queued, not in history.
     */
    fun plan(sensitive: Boolean, linked: Boolean, macConceals: Boolean): Plan = when {
        !sensitive -> Plan(send = linked, flag = false, queue = true, history = true, refused = false)
        !linked -> Plan(send = false, flag = false, queue = false, history = false, refused = false)
        !macConceals -> Plan(send = false, flag = false, queue = false, history = false, refused = true)
        else -> Plan(send = true, flag = true, queue = false, history = false, refused = false)
    }

    /** The flag, read through [lookup] (a clip's extras, or null when it has none). */
    internal fun flagged(lookup: ((String) -> Boolean)?): Boolean =
        runCatching { lookup?.invoke(EXTRA_IS_SENSITIVE) == true }.getOrDefault(false)

    fun isSensitive(desc: ClipDescription?): Boolean {
        val extras = runCatching { desc?.extras }.getOrNull() ?: return false
        return flagged { key -> extras.getBoolean(key, false) }
    }

    /**
     * True when the clipboard holds [text] right now and its source marked it sensitive.
     * Android only answers while this app has focus; without focus the answer is "unknown",
     * reported as false (the automatic paths have their own password-field check for that case).
     */
    fun currentClipIsSensitive(ctx: Context, text: String): Boolean = runCatching {
        val cm = ctx.getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
        if (!isSensitive(cm.primaryClipDescription)) return@runCatching false
        val clip = cm.primaryClip?.takeIf { it.itemCount > 0 } ?: return@runCatching false
        clip.getItemAt(0)?.coerceToText(ctx)?.toString() == text
    }.getOrDefault(false)
}
