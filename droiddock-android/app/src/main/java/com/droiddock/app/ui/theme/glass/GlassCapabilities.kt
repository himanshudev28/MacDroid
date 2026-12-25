package com.droiddock.app.ui.theme.glass

import android.app.ActivityManager
import android.app.UiModeManager
import android.content.Context
import android.os.Build
import android.os.PowerManager
import androidx.compose.runtime.Composable
import androidx.compose.runtime.Immutable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalInspectionMode
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import com.droiddock.app.ui.theme.Appearance
import com.droiddock.app.ui.theme.GlassIntensity
import com.droiddock.app.ui.theme.UiStyle

/**
 * How the FLOATING BARS are rendered (content surfaces do not depend on it, see [GlassSpec.glass]).
 *
 * - [OFF]: opaque tonal surface (Reduce transparency, high contrast, or a non-glass style).
 * - [TINT]: the bar bends the page's colour fields only; rows disappear under it. API 26-30, battery saver, severe
 *   thermal throttling, low RAM, animations off, "Live blur" off, kill switch, every Paparazzi snapshot.
 * - [BLUR]: live content behind the bar, blurred and tinted. API 31-32.
 * - [LENS]: live content, blurred, bent at the edge and lit by one AGSL program. API 33+.
 *
 * The tier is decided when the app comes to the foreground and then stays put: a surface never changes how it is drawn
 * while the user is looking at it.
 */
enum class GlassTier { OFF, TINT, BLUR, LENS }

/** Device conditions that decide the tier. */
@Immutable
data class GlassSignals(
    val powerSave: Boolean = false,
    val thermalThrottled: Boolean = false,
    val lowRam: Boolean = false,
    val animationsOff: Boolean = false,
    val highContrast: Boolean = false,
    val killSwitch: Boolean = false,
)

/** One kind of glass: what it does to the light passing through it. */
@Immutable
data class GlassRecipe(
    /** Smoke (dark theme) or milk (light theme) in the glass, and how much of it. */
    val tint: Color,
    val tintAlpha: Float,
    /** Extra tint where the backdrop fights the text (bright spots in dark theme, dark spots in light theme). */
    val adapt: Float,
    /** Width of the edge that bends light, and how far it bends it. */
    val band: Dp,
    val bend: Dp,
    /** Strength of the lit rim, 0..1. */
    val rim: Float,
    /** Colour behind comes through richer than it went in. */
    val saturation: Float,
)

/** Everything a glass surface needs, resolved once per theme. */
@Immutable
data class GlassSpec(
    val tier: GlassTier,
    /** Draw surfaces as glass. False: solid tonal surfaces (Reduce transparency, high contrast, other styles). */
    val glass: Boolean,
    /** AGSL is available: bars really bend what is behind them. False (API 26-32): the drawn look in Frosted.kt. */
    val optics: Boolean,
    val bar: GlassRecipe,
    /** Opacity and rim strength of the drawn glass of content surfaces (Frosted.kt). 0 = solid. */
    val frostAlpha: Float,
    val rimAlpha: Float,
    val rim: Color,
    /** Blur of the page under a floating bar. */
    val blurRadius: Dp,
    /** Colour fringe at a bar's bent edge, as a fraction of the bend. */
    val dispersion: Float,
    val rimWidth: Dp,
    /** Opaque fallback for OFF. */
    val solid: Color,
)

/**
 * Kill switch for the live engine (a RenderEffect over captured content can take the RenderThread down on a bad driver).
 * Any one source drops every bar to [GlassTier.TINT]:
 *
 * 1. [ENGINE_ENABLED]: compile-time; flip to false to ship without the live path.
 * 2. [remoteOff]: runtime flag for a future server/Mac-pushed "glass off".
 * 3. The user's "Live blur" toggle ([Appearance.liveBlur]).
 * 4. A crash sentinel: two consecutive foreground deaths while the glass engine
 *    was drawing trips it until the next app update (see [onStart]/[onStop]).
 */
object GlassKillSwitch {
    const val ENGINE_ENABLED = true

    @Volatile var remoteOff: Boolean = false

    private const val FILE = "droiddock"
    private const val K_FOREGROUND = "ui.glass.fg"
    private const val K_ENGINE_USED = "ui.glass.used"
    private const val K_CRASHES = "ui.glass.crashes"
    private const val TRIP_AT = 2

    @Volatile private var tripped: Boolean? = null

    fun isTripped(ctx: Context): Boolean = tripped ?: run {
        val n = ctx.getSharedPreferences(FILE, Context.MODE_PRIVATE).getInt(K_CRASHES, 0)
        (n >= TRIP_AT).also { tripped = it }
    }

    /** Activity onStart. A foreground flag still set means the last session died in front of the user. */
    fun onStart(ctx: Context) {
        val sp = ctx.getSharedPreferences(FILE, Context.MODE_PRIVATE)
        val crashed = sp.getBoolean(K_FOREGROUND, false) && sp.getBoolean(K_ENGINE_USED, false)
        val crashes = if (crashed) sp.getInt(K_CRASHES, 0) + 1 else sp.getInt(K_CRASHES, 0)
        sp.edit().putBoolean(K_FOREGROUND, true).putBoolean(K_ENGINE_USED, false)
            .putInt(K_CRASHES, crashes).apply()
        tripped = crashes >= TRIP_AT
    }

    /** Activity onStop: a clean exit resets the consecutive-crash count (unless already tripped). */
    fun onStop(ctx: Context) {
        val sp = ctx.getSharedPreferences(FILE, Context.MODE_PRIVATE)
        val crashes = sp.getInt(K_CRASHES, 0)
        sp.edit().putBoolean(K_FOREGROUND, false)
            .putInt(K_CRASHES, if (crashes >= TRIP_AT) crashes else 0).apply()
    }

    /** Called once per session by the host the first time the engine actually draws. */
    @Volatile private var markedThisSession = false
    internal fun markEngineUsed(ctx: Context) {
        if (markedThisSession) return
        markedThisSession = true
        runCatching { ctx.getSharedPreferences(FILE, Context.MODE_PRIVATE).edit().putBoolean(K_ENGINE_USED, true).apply() }
    }

    /** Clears a tripped sentinel (Settings toggling Live blur back on). */
    fun reset(ctx: Context) {
        tripped = false
        ctx.getSharedPreferences(FILE, Context.MODE_PRIVATE).edit().putInt(K_CRASHES, 0).apply()
    }
}

/**
 * The [GlassSignals] the app is drawn with. One set for the whole process (a theme can be nested, and each read is a
 * few binder calls), read when the activity starts and not again until it next starts. Listening live meant that a
 * thermal or battery event could swap every surface from glass to a fallback in the middle of a gesture.
 */
object GlassConditions {
    private var current by mutableStateOf<GlassSignals?>(null)

    fun refresh(ctx: Context) { current = read(ctx.applicationContext) }

    internal fun get(ctx: Context): GlassSignals = current ?: read(ctx.applicationContext).also { current = it }

    private fun read(ctx: Context): GlassSignals {
        val pm = ctx.getSystemService(Context.POWER_SERVICE) as PowerManager
        val am = ctx.getSystemService(Context.ACTIVITY_SERVICE) as ActivityManager
        // SEVERE, not MODERATE: a phone on a charger with the screen on sits at MODERATE for minutes at a time.
        val thermal = Build.VERSION.SDK_INT >= 29 &&
            runCatching { pm.currentThermalStatus >= PowerManager.THERMAL_STATUS_SEVERE }.getOrDefault(false)
        val contrast = if (Build.VERSION.SDK_INT >= 34) {
            (ctx.getSystemService(Context.UI_MODE_SERVICE) as UiModeManager).contrast > 0.25f
        } else {
            runCatching {
                android.provider.Settings.Secure.getInt(ctx.contentResolver, "high_text_contrast_enabled", 0) == 1
            }.getOrDefault(false)
        }
        return GlassSignals(
            powerSave = pm.isPowerSaveMode,
            thermalThrottled = thermal,
            lowRam = am.isLowRamDevice,
            animationsOff = !com.droiddock.app.ui.theme.DockMotion.systemAnimationsEnabled(),
            highContrast = contrast,
            killSwitch = !GlassKillSwitch.ENGINE_ENABLED || GlassKillSwitch.remoteOff || GlassKillSwitch.isTripped(ctx),
        )
    }
}

/** Current [GlassSignals]; fixed defaults in inspection mode (Paparazzi), where none of the services exist. */
@Composable
fun glassSignals(): GlassSignals =
    if (LocalInspectionMode.current) GlassSignals() else GlassConditions.get(LocalContext.current)

/**
 * The single decision point: style, user prefs, API level and device conditions in, one [GlassSpec] out.
 *
 * Two looks, one material. Dark theme is the approved mock: smoked glass over vivid fields. Light theme is clear glass:
 * almost no milk in it, so the colour behind shows through, with the edge, the rim and the shadow doing the work of
 * showing where the surface is.
 */
fun resolveGlass(
    a: Appearance,
    signals: GlassSignals,
    dark: Boolean,
    surfaceHigh: Color,
    sdk: Int = Build.VERSION.SDK_INT,
): GlassSpec {
    val glass = a.style == UiStyle.LIQUID_GLASS && !a.reduceTransparency && !signals.highContrast
    val tier = when {
        !glass -> GlassTier.OFF
        !a.liveBlur || signals.killSwitch || signals.powerSave ||
            signals.thermalThrottled || signals.lowRam || signals.animationsOff -> GlassTier.TINT
        sdk >= 33 -> GlassTier.LENS
        sdk >= 31 -> GlassTier.BLUR
        else -> GlassTier.TINT
    }
    // Glass intensity: Subtle is the calmest and most legible, Strong the clearest with the deepest lens.
    val (extraTint, bend, blur, fringe) = when (a.glassIntensity) {
        GlassIntensity.SUBTLE -> Look(0.18f, 0.60f, 18.dp, 0f)
        GlassIntensity.STANDARD -> Look(0f, 1f, 10.dp, 0.07f)
        GlassIntensity.STRONG -> Look(-0.08f, 1.35f, 7.dp, 0.14f)
    }
    val tint = if (dark) Color(0xFF12141E) else Color.White
    return GlassSpec(
        tier = tier,
        glass = glass,
        optics = glass && sdk >= 33,
        bar = GlassRecipe(
            tint = tint, tintAlpha = (if (dark) 0.28f else 0.14f) + extraTint, adapt = if (dark) 0.42f else 0.40f,
            band = 18.dp, bend = 26.dp * bend, rim = if (dark) 0.90f else 1f, saturation = 1.5f,
        ),
        frostAlpha = if (glass) (if (dark) 0.64f else 0.52f) + extraTint * 0.6f else 0f,
        rimAlpha = if (dark) 0.62f else 0.85f,
        rim = Color.White,
        blurRadius = blur,
        dispersion = fringe,
        rimWidth = 1.2.dp,
        solid = surfaceHigh,
    )
}

private data class Look(val extraTint: Float, val bend: Float, val blur: Dp, val fringe: Float)

val LocalGlassSpec = staticCompositionLocalOf {
    val none = GlassRecipe(Color.White, 0f, 0f, 1.dp, 0.dp, 0f, 1f)
    GlassSpec(GlassTier.OFF, glass = false, optics = false, none, 0f, 0f, Color.White, 0.dp, 0f, 1.dp, Color.LightGray)
}
