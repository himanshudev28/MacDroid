package com.droiddock.app

import android.app.Activity
import android.content.Intent
import android.os.Bundle
import android.widget.Toast

/**
 * "Open on Mac" in the share sheet, for plain text. Finds the first link in what was shared and
 * asks the Mac to open it (`open-url`). Like the other share targets it has no screen of its own:
 * it sends, says what happened in a toast, and is gone.
 */
class OpenOnMacActivity : Activity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        // Exported for the share sheet: anything else that starts it gets nothing, not even a wake-up.
        if (!OpenUrl.isShare(intent?.action)) {
            finish()
            return
        }
        I18n.load(applicationContext)
        ConnectionManager.wake(applicationContext)
        val text = runCatching { intent.getCharSequenceExtra(Intent.EXTRA_TEXT)?.toString() }.getOrNull()
        // Browsers put the page title in the subject; a few apps use the title extra instead.
        val title = runCatching {
            intent.getStringExtra(Intent.EXTRA_SUBJECT) ?: intent.getStringExtra(Intent.EXTRA_TITLE)
        }.getOrNull()
        val message = when (OpenUrl.send(text, title)) {
            OpenUrl.SendResult.SENT -> t("Link sent to Mac")
            OpenUrl.SendResult.NO_LINK -> t("No link to open")
            OpenUrl.SendResult.MAC_TOO_OLD -> t("Update DroidDock on your Mac to open links")
            OpenUrl.SendResult.NOT_SENT -> ConnectionManager.notSentText(wifiOnly = true)
        }
        Toast.makeText(this, message, Toast.LENGTH_SHORT).show()
        finish()
    }
}
