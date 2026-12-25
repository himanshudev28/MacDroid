package com.droiddock.app.ui.theme.glass

import androidx.compose.material3.MaterialTheme
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.CacheDrawScope
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.drawWithCache
import androidx.compose.ui.draw.shadow
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Outline
import androidx.compose.ui.graphics.Shape
import androidx.compose.ui.graphics.drawOutline
import androidx.compose.ui.graphics.drawscope.ContentDrawScope
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.graphics.lerp
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import android.graphics.BlurMaskFilter
import android.os.Build
import androidx.compose.ui.geometry.RoundRect
import androidx.compose.ui.graphics.ClipOp
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.drawscope.clipPath
import androidx.compose.ui.graphics.drawscope.drawIntoCanvas
import androidx.compose.ui.graphics.nativeCanvas
import androidx.compose.ui.graphics.toArgb
import com.droiddock.app.ui.theme.LocalDockColors
import com.droiddock.app.ui.theme.LocalDockStyle
import com.droiddock.app.ui.theme.UiStyle
import kotlin.math.max

/*
 * Drawn glass: the optics of every surface that does not sample what is behind it.
 *
 * Real refraction is reserved for the tab bar (GlassHost.kt): it sits over moving content, the only place a lens has
 * anything to bend. Content surfaces sit on the page's quiet colour field and are drawn: a translucent fill, an edge
 * light just inside the outline, a crisp rim, a contact shade away from the light and a drop shadow outside the outline
 * only. The light is fixed. No offscreen buffer: recorded once and replayed while scrolling. On Android 13+ all of that
 * is one shaded quad (GlassSlab.kt); the strokes below are the older-Android version of the same picture.
 *
 * It switches off (solid tonal surfaces) whenever [GlassSpec.frostAlpha] is 0: Reduce transparency, high contrast.
 */

/** True when content surfaces should be drawn as glass. */
@Composable
fun frostActive(): Boolean =
    LocalDockStyle.current == UiStyle.LIQUID_GLASS && LocalGlassSpec.current.frostAlpha > 0f

/** The cached strokes of one glass edge. Built in a `drawWithCache` block. */
internal class GlassEdge(
    private val outline: Outline,
    private val lit: Brush,
    private val shade: Brush,
    private val rimPx: Float,
    private val bandPx: Float,
    private val bandAlpha: Float,
) {
    /**
     * The soft inner glow. Call before content, inside a clip to the same shape (the outer half is clipped away).
     * Three stacked strokes, widest and faintest first, so the glow falls off toward the middle instead of ending on a line.
     */
    fun ContentDrawScope.drawBand() {
        if (bandAlpha <= 0f) return
        drawOutline(outline, lit, alpha = bandAlpha * 0.30f, style = Stroke(bandPx * 2.4f))
        drawOutline(outline, lit, alpha = bandAlpha * 0.36f, style = Stroke(bandPx * 1.5f))
        drawOutline(outline, lit, alpha = bandAlpha * 0.44f, style = Stroke(bandPx * 0.7f))
    }

    /** The crisp rim and the contact shade. Call after content. */
    fun ContentDrawScope.drawRim() {
        drawOutline(outline, shade, style = Stroke(rimPx * 2f))
        drawOutline(outline, lit, style = Stroke(rimPx * 2f))
    }
}

/**
 * Builds a [GlassEdge] for [shape].
 *
 * @param angle where the light comes from, in degrees (see [GLASS_LIGHT_DEG]).
 * @param strength scales every highlight (small controls pass less than 1 so a row of chips does not sparkle).
 * @param band width of the inner glow; 0 for none (hairline-thin elements).
 */
internal fun CacheDrawScope.glassEdge(
    shape: Shape,
    spec: GlassSpec,
    angle: Float,
    dark: Boolean,
    strength: Float = 1f,
    band: Dp = 9.dp,
): GlassEdge {
    val (from, to) = lightAxis(size, angle)
    val k = (spec.rimAlpha * strength).coerceIn(0f, 1f)
    // A bright top rim, a quieter one all the way round, and a weaker counter-reflection on the far side: the mock's
    // "1 px inner top highlight + faint bottom rim + hairline border".
    val peak = if (dark) 0.90f * k else 1.0f * k
    val lit = Brush.linearGradient(
        0f to spec.rim.copy(alpha = peak),
        0.22f to spec.rim.copy(alpha = peak * 0.55f),
        0.46f to spec.rim.copy(alpha = peak * 0.34f),
        0.74f to spec.rim.copy(alpha = peak * 0.26f),
        1f to spec.rim.copy(alpha = peak * 0.40f),
        start = from, end = to,
    )
    // Light glass is white on a light page: a white rim alone cannot draw its outline. It gets an ink hairline all the
    // way round that deepens into a contact shade on the side away from the light.
    val shadeColor = if (dark) Color.Black else Color(0xFF1B1B3A)
    val shadePeak = (if (dark) 0.34f else 0.30f) * strength.coerceAtMost(1f)
    val shadeBase = if (dark) 0f else 0.085f * strength.coerceAtMost(1f)
    val shade = Brush.linearGradient(
        0f to shadeColor.copy(alpha = shadeBase),
        0.45f to shadeColor.copy(alpha = shadeBase),
        0.80f to shadeColor.copy(alpha = shadePeak * 0.60f),
        1f to shadeColor.copy(alpha = shadePeak * 0.34f),
        start = from, end = to,
    )
    return GlassEdge(
        outline = shape.createOutline(size, layoutDirection, this),
        lit = lit,
        shade = shade,
        rimPx = max(spec.rimWidth.toPx(), 1f),
        bandPx = band.toPx().coerceAtMost(size.minDimension / 3f),
        bandAlpha = if (band.value <= 0f) 0f else if (dark) 0.20f else 0.58f,
    )
}

/**
 * The drop shadow of a glass surface, drawn OUTSIDE its outline only. Apply before the clip.
 *
 * An elevation shadow is cast under the whole shape, so through a translucent surface it shows as a grey stain; this one
 * is knocked out of the shape, like a CSS box-shadow. One blurred round-rect: the GPU draws it from a cached mask, so
 * it costs about as much as a textured quad per frame. Needs API 28 for a blurred shape on a hardware canvas: older
 * devices get none in the flow and the platform's elevation shadow on floating surfaces.
 */
internal fun Modifier.glassShadow(shape: Shape, dark: Boolean, floating: Boolean): Modifier {
    if (Build.VERSION.SDK_INT < 28) {
        return if (!floating) this else shadow(
            18.dp, shape, clip = false,
            ambientColor = Color.Black.copy(alpha = 0.12f), spotColor = Color.Black.copy(alpha = 0.22f),
        )
    }
    val color = if (dark) Color.Black.copy(alpha = if (floating) 0.50f else 0.40f)
    else Color(0xFF241F6E).copy(alpha = if (floating) 0.26f else 0.17f)
    return drawWithCache {
        val rr: RoundRect? = when (val o = shape.createOutline(size, layoutDirection, this)) {
            is Outline.Rounded -> o.roundRect
            is Outline.Rectangle -> RoundRect(o.rect)
            is Outline.Generic -> null
        }
        if (rr == null) return@drawWithCache onDrawBehind { }
        if (Build.VERSION.SDK_INT >= 33) {
            val quad = android.graphics.Paint()
            return@drawWithCache onDrawBehind {
                with(GlassSlab) {
                    drawGlassCast(
                        quad, rr, color, blur = if (floating) 40.dp else 26.dp, drop = if (floating) 12.dp else 8.dp,
                        inset = if (floating) 6.dp else 5.dp,
                    )
                }
            }
        }
        val blur = (if (floating) 24.dp else 16.dp).toPx()
        val dy = (if (floating) 12.dp else 7.dp).toPx()
        val inset = 3.dp.toPx()
        val radius = rr.topLeftCornerRadius.x
        val paint = android.graphics.Paint(android.graphics.Paint.ANTI_ALIAS_FLAG).apply {
            this.color = color.toArgb()
            maskFilter = BlurMaskFilter(blur, BlurMaskFilter.Blur.NORMAL)
        }
        val knockout = Path().apply { addRoundRect(rr) }
        onDrawBehind {
            clipPath(knockout, ClipOp.Difference) {
                drawIntoCanvas {
                    it.nativeCanvas.drawRoundRect(
                        rr.left + inset, rr.top + dy, rr.right - inset, rr.bottom + dy, radius, radius, paint,
                    )
                }
            }
        }
    }
}

/**
 * A glass content surface: [color] at the glass opacity (a slab lit from above, so slightly denser at the top), the
 * inner glow, the lit rim and the drop shadow.
 *
 * @param floating a deeper shadow (sheets, menus).
 * @param accent tints the glass a little (hero, now-playing).
 * @param minAlpha opacity floor for surfaces that sit over moving content they cannot blur (menus).
 * @param lift draw the drop shadow. Pass false where something before this modifier clips to the shape (a clickable
 *   card), and put [glassLift] before that clip instead: the shadow lies outside the shape.
 */
@Composable
fun Modifier.frosted(
    shape: Shape,
    color: Color,
    floating: Boolean = false,
    accent: Color = Color.Unspecified,
    minAlpha: Float = 0f,
    lift: Boolean = true,
): Modifier {
    val spec = LocalGlassSpec.current
    val dark = LocalDockColors.current.isDark
    // The mock's glass is a 38% smoked tint; light glass needs a little more body to carry dark text over colour.
    val a = max(spec.frostAlpha * (if (dark) 0.60f else 0.66f), minAlpha)
    val tinted = if (accent == Color.Unspecified) color else lerp(color, accent, if (dark) 0.10f else 0.07f)
    // Dark glass is smoked (mostly a near-black tint, so white text reads over any colour field behind it). Light glass
    // is milk: mostly white, so the field behind tints it without greying it.
    val base = if (dark) lerp(tinted, Color(0xFF12141E), 0.66f) else lerp(tinted, Color.White, 0.55f)
    return this
        .then(if (lift) Modifier.glassShadow(shape, dark, floating) else Modifier)
        .clip(shape)
        .drawWithCache {
            val rr = if (spec.optics && Build.VERSION.SDK_INT >= 33) roundRectOf(shape) else null
            if (rr != null) {
                // Lit from above: a little denser at the top, clearer toward the bottom.
                val high = (if (dark) lerp(base, Color.White, 0.07f) else base).copy(alpha = (a + if (dark) 0.02f else 0.08f).coerceIn(0f, 1f))
                val low = base.copy(alpha = (a - if (dark) 0f else 0.06f).coerceIn(0f, 1f))
                val quad = android.graphics.Paint()
                return@drawWithCache onDrawBehind {
                    with(GlassSlab) { drawGlassSlab(quad, rr, high, low, 16.dp, spec.rimAlpha, spec.rimWidth, dark) }
                }
            }
            val edge = glassEdge(shape, spec, GLASS_LIGHT_DEG, dark)
            val top = if (dark) lerp(base, Color.White, 0.08f) else base
            val fill = Brush.verticalGradient(
                0f to top.copy(alpha = (base.alpha * (a + if (dark) 0.03f else 0.10f)).coerceIn(0f, 1f)),
                0.55f to base.copy(alpha = (base.alpha * a).coerceIn(0f, 1f)),
                1f to base.copy(alpha = (base.alpha * (a - if (dark) 0f else 0.05f)).coerceIn(0f, 1f)),
            )
            onDrawWithContent {
                drawRect(fill)
                with(edge) { drawBand() }
                drawContent()
                with(edge) { drawRim() }
            }
        }
}

/**
 * A glass control (pill button, toggle track, chip, badge disc): tinted fill, a sheen across the upper half, the inner
 * glow and the lit rim. [fill] should carry its own alpha.
 */
@Composable
fun Modifier.glassControl(shape: Shape, fill: Color, strength: Float = 1f): Modifier {
    val spec = LocalGlassSpec.current
    val dark = LocalDockColors.current.isDark
    val sheenAlpha = (if (dark) 0.10f else 0.16f) * strength
    return this
        .clip(shape)
        .drawWithCache {
            val rr = if (spec.optics && Build.VERSION.SDK_INT >= 33) roundRectOf(shape) else null
            if (rr != null) {
                val high = Color.White.copy(alpha = sheenAlpha).compositeOverGlass(fill)
                val low = Color.Black.copy(alpha = if (dark) 0.06f else 0.015f).compositeOverGlass(fill)
                val quad = android.graphics.Paint()
                return@drawWithCache onDrawBehind {
                    with(GlassSlab) { drawGlassSlab(quad, rr, high, low, 8.dp, spec.rimAlpha * strength, spec.rimWidth, dark) }
                }
            }
            val edge = glassEdge(shape, spec, GLASS_LIGHT_DEG, dark, strength = strength, band = 4.dp)
            // One fill: the tint with the sheen folded in (a second full-size gradient per control adds up in a list).
            val body = Brush.verticalGradient(
                0f to Color.White.copy(alpha = sheenAlpha.coerceIn(0f, 1f)).compositeOverGlass(fill),
                0.52f to fill,
                1f to Color.Black.copy(alpha = if (dark) 0.08f else 0.03f).compositeOverGlass(fill),
            )
            onDrawWithContent {
                drawRect(body)
                with(edge) { drawBand() }
                drawContent()
                with(edge) { drawRim() }
            }
        }
}

/** The outline of [shape] at this size when it is a rounded rectangle; null for anything else. */
private fun CacheDrawScope.roundRectOf(shape: Shape): RoundRect? = when (val o = shape.createOutline(size, layoutDirection, this)) {
    is Outline.Rounded -> o.roundRect
    is Outline.Rectangle -> RoundRect(o.rect)
    is Outline.Generic -> null
}

/** `this` painted over [under], both translucent, as one colour (plain "over" compositing). */
private fun Color.compositeOverGlass(under: Color): Color {
    val a = alpha + under.alpha * (1f - alpha)
    if (a <= 0f) return Color.Transparent
    fun ch(top: Float, bottom: Float) = (top * alpha + bottom * under.alpha * (1f - alpha)) / a
    return Color(ch(red, under.red), ch(green, under.green), ch(blue, under.blue), a)
}

/** Fill of a neutral glass control (tonal button, round icon button) sitting on a glass card or on the page. */
@Composable
fun glassControlFill(emphasis: Float = 1f): Color {
    val dark = LocalDockColors.current.isDark
    // Dark: a brighter pane of the same glass (the mock's white 10-16%). Light: clear white glass, brighter than the
    // card it sits on, where a grey tint read as a flat disc.
    return if (dark) Color.White.copy(alpha = (0.13f * emphasis).coerceIn(0f, 1f))
    else Color.White.copy(alpha = (0.40f * emphasis).coerceIn(0f, 1f))
}

/**
 * The drop shadow of a glass surface on its own, for a surface whose modifier chain clips to [shape] before it draws
 * (`glassLift(shape).clip(shape).dockClickable { }.frosted(shape, color, lift = false)`). No-op outside Liquid Glass.
 */
@Composable
fun Modifier.glassLift(shape: Shape, floating: Boolean = false): Modifier {
    if (!frostActive()) return this
    return glassShadow(shape, LocalDockColors.current.isDark, floating)
}

/** The crisp rim of a drawn bar (Android 8-12, where the shader is not available). */
internal fun androidx.compose.ui.graphics.drawscope.DrawScope.drawDrawnRim(
    at: Offset, sz: androidx.compose.ui.geometry.Size, r: androidx.compose.ui.geometry.CornerRadius, spec: GlassSpec, dark: Boolean,
) {
    val peak = spec.rimAlpha
    val w = max(spec.rimWidth.toPx(), 1f)
    if (!dark) drawRoundRect(Color(0xFF1B1B3A).copy(alpha = 0.12f), at, sz, r, style = Stroke(w))
    drawRoundRect(
        Brush.verticalGradient(
            0f to spec.rim.copy(alpha = peak), 0.5f to spec.rim.copy(alpha = peak * 0.3f), 1f to spec.rim.copy(alpha = peak * 0.45f),
            startY = at.y, endY = at.y + sz.height,
        ),
        at, sz, r, style = Stroke(w),
    )
}
