package com.droiddock.app.ui.settings

import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.os.Build
import android.os.PersistableBundle
import android.widget.Toast
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.Bolt
import androidx.compose.material.icons.outlined.ContentCopy
import androidx.compose.material.icons.outlined.Refresh
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.droiddock.app.Prefs
import com.droiddock.app.t
import com.droiddock.app.ui.components.ButtonKind
import com.droiddock.app.ui.components.DockButton
import com.droiddock.app.ui.components.DockDivider
import com.droiddock.app.ui.components.Tone
import com.droiddock.app.ui.setup.ToggleRow
import com.droiddock.app.ui.theme.DockTheme
import com.droiddock.app.ui.theme.dockEnterTransition
import com.droiddock.app.ui.theme.dockExitTransition

/**
 * Settings > Connection > Allow automation apps (see docs/AUTOMATION.md).
 *
 * Off by default. Switching it on reveals the per-install key that every automation broadcast must carry, with Copy
 * and New key. Switching it off keeps the key (Prefs does), so turning it back on does not break existing automations.
 */
@Composable
internal fun AutomationRows() {
    val ctx = LocalContext.current
    val haptics = DockTheme.haptics
    val sp = DockTheme.spacing
    var on by remember { mutableStateOf(Prefs.automationEnabled(ctx)) }
    var key by remember { mutableStateOf(Prefs.automationKey(ctx)) }

    DockDivider()
    ToggleRow(
        icon = Icons.Outlined.Bolt, tone = Tone.WARNING,
        title = t("Allow automation apps"),
        subtitle = t("Tasker and similar apps can pause and resume the link with a key."),
        checked = on,
        onChecked = { v ->
            Prefs.setAutomationEnabled(ctx, v)
            on = v
            key = Prefs.automationKey(ctx)
        },
    )
    AnimatedVisibility(on && key != null, enter = dockEnterTransition(), exit = dockExitTransition()) {
        Column(
            Modifier.fillMaxWidth().padding(start = sp.cardPadding, end = sp.cardPadding, bottom = sp.m),
            verticalArrangement = Arrangement.spacedBy(sp.s),
        ) {
            Text(
                t("Automation key"),
                style = MaterialTheme.typography.labelMedium,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
            )
            Text(
                key.orEmpty(),
                style = MaterialTheme.typography.bodyMedium.copy(fontFamily = FontFamily.Monospace),
                color = MaterialTheme.colorScheme.onSurface,
                maxLines = 2, overflow = TextOverflow.Ellipsis,
            )
            Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(sp.s)) {
                DockButton(
                    t("Copy key"),
                    onClick = {
                        key?.let { copyKey(ctx, it) }
                        haptics.confirm()
                    },
                    modifier = Modifier.weight(1f), kind = ButtonKind.TONAL, icon = Icons.Outlined.ContentCopy, height = 48.dp,
                )
                DockButton(
                    t("New key"),
                    onClick = {
                        key = Prefs.regenerateAutomationKey(ctx)
                        haptics.confirm()
                    },
                    modifier = Modifier.weight(1f), kind = ButtonKind.SECONDARY, icon = Icons.Outlined.Refresh, height = 48.dp,
                )
            }
        }
    }
}

/**
 * Puts the key on the clipboard, marked sensitive so the system's clipboard preview hides it. Android 13+ shows its
 * own "copied" confirmation; older versions get a toast.
 */
private fun copyKey(ctx: Context, key: String) {
    val cm = ctx.getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager ?: return
    val clip = ClipData.newPlainText("DroidDock automation key", key)
    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
        clip.description.extras = PersistableBundle().apply { putBoolean("android.content.extra.IS_SENSITIVE", true) }
    }
    runCatching { cm.setPrimaryClip(clip) }
    if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) {
        Toast.makeText(ctx, t("Key copied"), Toast.LENGTH_SHORT).show()
    }
}
