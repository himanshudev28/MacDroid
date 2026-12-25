package com.droiddock.app.ui.theme.glass

import android.content.Context
import android.os.Build
import android.view.Window
import android.view.WindowManager
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalInspectionMode
import java.util.function.Consumer

/*
 * Glass in another window.
 *
 * A sheet is a Dialog: its own window. The captured page layer (GlassHost) belongs to the Activity's window and cannot be drawn
 * into another one, so a sheet cannot use the live engine. What it can do, on Android 12+, is ask the system compositor
 * to blur everything behind its window. With that on, the sheet is a translucent pane over genuinely blurred content
 * (real frosted glass, done by SurfaceFlinger, off the app's render thread). Where the system refuses (older Android,
 * battery saver, low-end GPU, the developer option) the sheet stays the near-opaque drawn glass it was.
 */

/**
 * True while a sheet may blur what is behind its window: Liquid Glass at the BLUR / LENS tier and the system allowing
 * cross-window blur right now. Follows the system setting live (battery saver switches it off).
 */
@Composable
fun rememberWindowBlurAllowed(): Boolean {
    val spec = LocalGlassSpec.current
    if (LocalInspectionMode.current || Build.VERSION.SDK_INT < Build.VERSION_CODES.S) return false
    val ctx = LocalContext.current
    val wm = remember(ctx) { ctx.getSystemService(Context.WINDOW_SERVICE) as? WindowManager }
    // Known before the first frame, so a sheet does not open solid and then turn to glass.
    var system by remember(wm) { mutableStateOf(runCatching { wm?.isCrossWindowBlurEnabled == true }.getOrDefault(false)) }
    DisposableEffect(ctx) {
        val listener = Consumer<Boolean> { system = it }
        // The listener is called once on registration with the current value.
        runCatching { wm?.addCrossWindowBlurEnabledListener(ctx.mainExecutor, listener) }
        onDispose { runCatching { wm?.removeCrossWindowBlurEnabledListener(listener) } }
    }
    return system && frostActive() && (spec.tier == GlassTier.BLUR || spec.tier == GlassTier.LENS)
}

/** Sets how strongly the system blurs what is behind [window] (0 = off). No-op below Android 12. */
fun setBlurBehind(window: Window, radiusPx: Int) {
    if (Build.VERSION.SDK_INT < Build.VERSION_CODES.S) return
    runCatching {
        if (radiusPx > 0) window.addFlags(WindowManager.LayoutParams.FLAG_BLUR_BEHIND)
        val lp = window.attributes
        if (lp.blurBehindRadius != radiusPx) {
            lp.blurBehindRadius = radiusPx
            window.attributes = lp
        }
        if (radiusPx <= 0) window.clearFlags(WindowManager.LayoutParams.FLAG_BLUR_BEHIND)
    }
}
