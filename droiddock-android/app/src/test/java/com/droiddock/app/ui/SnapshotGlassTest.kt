package com.droiddock.app.ui

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.rounded.ContentPaste
import androidx.compose.material.icons.rounded.Folder
import androidx.compose.material.icons.rounded.Link
import androidx.compose.material.icons.rounded.MoreVert
import androidx.compose.material.icons.rounded.Search
import androidx.compose.material.icons.rounded.VolumeUp
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import app.cash.paparazzi.DeviceConfig
import app.cash.paparazzi.Paparazzi
import app.cash.paparazzi.detectEnvironment
import com.droiddock.app.ThemeMode
import com.droiddock.app.ui.components.ButtonKind
import com.droiddock.app.ui.components.DockButton
import com.droiddock.app.ui.components.DockCard
import com.droiddock.app.ui.components.DockChip
import com.droiddock.app.ui.components.DockCircleToggle
import com.droiddock.app.ui.components.DockGroup
import com.droiddock.app.ui.components.DockIconButton
import com.droiddock.app.ui.components.DockListItem
import com.droiddock.app.ui.components.DockScaffold
import com.droiddock.app.ui.components.DockSegmented
import com.droiddock.app.ui.components.DockSwitch
import com.droiddock.app.ui.shell.AppShell
import com.droiddock.app.ui.shell.Dest
import com.droiddock.app.ui.theme.Appearance
import com.droiddock.app.ui.theme.DockTheme
import com.droiddock.app.ui.theme.DroidDockTheme
import com.droiddock.app.ui.theme.GlassIntensity
import com.droiddock.app.ui.theme.LocalDockMotion
import com.droiddock.app.ui.theme.NavLayout
import com.droiddock.app.ui.theme.UiStyle
import com.droiddock.app.ui.theme.glass.GlassTier
import org.junit.Rule
import org.junit.Test

/**
 * Liquid Glass gallery: every glass surface on one scrolled screen (nav pill + droplet, top capsule, bar buttons,
 * cards, grouped rows, buttons, toggles, segmented, chips), in light and dark and at each intensity.
 *
 * What Paparazzi shows here: layoutlib runs the real thing, the live tier with its blur and the AGSL programs of
 * GlassShaders.kt / GlassSlab.kt, so a shader that does not compile fails here before it crashes a phone. The `tint_*`
 * shots pin the TINT tier (API 26-30, battery saver, live blur off). Device-only: motion, the system blur behind sheets.
 */
class SnapshotGlassTest {
    @get:Rule
    val paparazzi = Paparazzi(
        deviceConfig = DeviceConfig.PIXEL_5,
        showSystemUi = false,
        maxPercentDifference = 0.1,
        environment = detectEnvironment().copy(compileSdkVersion = 34),
    )

    private fun shoot(name: String, appearance: Appearance, tier: GlassTier? = null, body: @Composable () -> Unit) {
        paparazzi.snapshot(name = "glass_$name") {
            DroidDockTheme(appearance = appearance, dynamicColor = false, glassTierOverride = tier) {
                CompositionLocalProvider(LocalDockMotion provides LocalDockMotion.current.snapped()) { body() }
            }
        }
    }

    private fun look(dark: Boolean, intensity: GlassIntensity = GlassIntensity.STANDARD, reduce: Boolean = false) =
        Appearance(
            style = UiStyle.LIQUID_GLASS, layout = NavLayout.TABS_4,
            themeMode = if (dark) ThemeMode.DARK else ThemeMode.LIGHT,
            glassIntensity = intensity, reduceTransparency = reduce,
        )

    /** A scrolled page: the capsule and bar buttons float over rows that run under them and under the nav pill. */
    @Composable
    private fun Gallery(scrolled: Boolean) {
        AppShell(layout = NavLayout.TABS_4, current = Dest.HOME, onSelect = {}, settingsBadge = true, hubHome = {}) {
            DockScaffold(
                title = "Liquid Glass",
                subtitle = "Every surface on one page",
                onBack = {},
                actions = {
                    DockIconButton(Icons.Rounded.Search, "Search", {}, size = 44.dp)
                    DockIconButton(Icons.Rounded.MoreVert, "More", {}, size = 44.dp)
                },
                listState = rememberLazyListState(if (scrolled) 1 else 0, if (scrolled) 40 else 0),
            ) {
                item {
                    DockCard {
                        Text("MacBook Pro", style = DockTheme.typography.titleLarge, color = DockTheme.scheme.onSurface)
                        Text("Connected over Wi-Fi", style = DockTheme.typography.bodyMedium, color = DockTheme.scheme.onSurfaceVariant)
                    }
                }
                item {
                    Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(12.dp)) {
                        DockButton("Send file", {}, Modifier.weight(1f))
                        DockButton("Pause", {}, Modifier.weight(1f), kind = ButtonKind.TONAL)
                    }
                }
                item { DockSegmented(listOf("a" to "Phone", "b" to "Mac", "c" to "Both"), "b", {}) }
                item {
                    DockGroup(rows = listOf(
                        { DockListItem("Clipboard sync", supporting = "Text and images", icon = Icons.Rounded.ContentPaste, trailing = { DockSwitch(true, {}) }) },
                        { DockListItem("Files", supporting = "Send to Downloads", icon = Icons.Rounded.Folder, trailing = { DockSwitch(false, {}) }) },
                        { DockListItem("Paired devices", supporting = "2 Macs", icon = Icons.Rounded.Link, onClick = {}) },
                    ))
                }
                item {
                    Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        DockChip("All", {}, selected = true)
                        DockChip("Images", {})
                        DockChip("Links", {})
                    }
                }
                item {
                    Row(horizontalArrangement = Arrangement.spacedBy(16.dp)) {
                        DockCircleToggle(Icons.Rounded.VolumeUp, "Speaker", true, {})
                        DockCircleToggle(Icons.Rounded.VolumeUp, "Mute", false, {})
                    }
                }
                items(6) { i ->
                    DockCard { Text("Row ${i + 1} passing under the glass", color = DockTheme.scheme.onSurface) }
                }
            }
        }
    }

    @Test fun top_light() = shoot("top_light", look(false)) { Gallery(false) }
    @Test fun top_dark() = shoot("top_dark", look(true)) { Gallery(false) }
    @Test fun scrolled_light() = shoot("scrolled_light", look(false)) { Gallery(true) }
    @Test fun scrolled_dark() = shoot("scrolled_dark", look(true)) { Gallery(true) }
    @Test fun scrolled_strong_dark() = shoot("scrolled_strong_dark", look(true, GlassIntensity.STRONG)) { Gallery(true) }
    @Test fun scrolled_subtle_light() = shoot("scrolled_subtle_light", look(false, GlassIntensity.SUBTLE)) { Gallery(true) }
    @Test fun tint_dark() = shoot("tint_dark", look(true), GlassTier.TINT) { Gallery(true) }
    @Test fun tint_light() = shoot("tint_light", look(false), GlassTier.TINT) { Gallery(true) }
    @Test fun scrolled_reduced_dark() = shoot("scrolled_reduced_dark", look(true, reduce = true)) { Gallery(true) }
}
