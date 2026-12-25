package com.droiddock.app.ui.theme

import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.draw.drawWithCache
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Outline
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.Shape
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.graphics.asAndroidBitmap
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.graphics.drawscope.drawIntoCanvas
import androidx.compose.ui.graphics.drawscope.translate
import androidx.compose.ui.graphics.nativeCanvas
import androidx.compose.ui.graphics.toArgb
import androidx.compose.ui.layout.findRootCoordinates
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.runtime.getValue
import androidx.compose.runtime.setValue
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.unit.dp
import kotlin.math.max

/**
 * Glow accent: a luminous contour on the hero and the one primary action
 * (ColorOS 16/17 "light instead of shadow"). Drawn as three nested strokes of
 * a diagonal gradient, so no blur and no offscreen buffer: static, cheap.
 * No-op when the user turned Glow off.
 */
@Composable
fun Modifier.dockGlow(shape: Shape, strength: Float = 1f, visible: Boolean = true): Modifier {
    if (!LocalAppearance.current.glow) return this
    // Fades in/out when [visible] flips; read in the draw phase only.
    val fade = animateFloatAsState(if (visible) 1f else 0f, LocalDockMotion.current.fade(), label = "glow")
    val color = LocalDockColors.current.glow
    val dark = LocalDockColors.current.isDark
    val mono = LocalDockStyle.current == UiStyle.MINIMAL_MONO
    return this.drawWithCache {
        val outline = shape.createOutline(size, layoutDirection, this)
        val path = Path().apply {
            when (outline) {
                is Outline.Rectangle -> addRect(outline.rect)
                is Outline.Rounded -> addRoundRect(outline.roundRect)
                is Outline.Generic -> addPath(outline.path)
            }
        }
        val k = strength * (if (dark) 1f else 0.75f)
        // Mono keeps it to a single crisp signal line.
        val brush = Brush.linearGradient(
            0f to color.copy(alpha = 0.95f * k),
            0.45f to color.copy(alpha = 0.10f * k),
            0.7f to color.copy(alpha = 0.05f * k),
            1f to color.copy(alpha = 0.65f * k),
            start = Offset.Zero, end = Offset(size.width, size.height),
        )
        val w1 = 1.25.dp.toPx()
        val w2 = 5.dp.toPx()
        val w3 = 10.dp.toPx()
        onDrawWithContent {
            val a = fade.value
            if (a > 0.01f && !mono) {
                drawPath(path, brush, alpha = 0.10f * a, style = Stroke(w3))
                drawPath(path, brush, alpha = 0.18f * a, style = Stroke(w2))
            }
            drawContent()
            if (a > 0.01f) drawPath(path, brush, alpha = a, style = Stroke(max(w1, 1f)))
        }
    }
}

/**
 * How far along the page's colour field the current tab looks, 0..1. The field is painted wider than the screen and each
 * top-level tab rests on its own part of it, so screens do not look identical and changing tab drifts the light a little.
 * Read in the draw phase only.
 */
@androidx.compose.runtime.Stable
class PagePan {
    var at by androidx.compose.runtime.mutableFloatStateOf(0f)
}

val LocalPagePan = androidx.compose.runtime.staticCompositionLocalOf { PagePan() }

/**
 * The page behind content. Liquid Glass (DEPTH) gets a quiet neutral ground with three soft fields in the accent's hue
 * and its neighbours ([PageField]); every other style a flat page colour.
 */
@Composable
fun Modifier.dockPageBackground(): Modifier {
    val c = LocalDockColors.current
    if (c.backdropA.alpha == 0f) return this.drawBehind { drawRect(c.page) }
    val pan = LocalPagePan.current
    return this.drawBehind {
        with(PageField) { drawField(c, androidx.compose.ui.unit.IntSize(size.width.toInt(), size.height.toInt()), pan.at) }
    }
}

/**
 * The colour field of a page: painted once per (colours, size) into a small bitmap and drawn as one textured quad.
 * Main thread only (draw phase).
 */
internal object PageField {
    /** The bitmap is this many times smaller than the page on each axis: the picture has no detail to lose. */
    private const val SCALE = 3
    /** Width of the field in page widths. */
    private const val SPAN = 1.6f

    private data class Key(val a: Color, val b: Color, val c: Color, val page: Color, val w: Int, val h: Int)

    private val cache = object : LinkedHashMap<Key, androidx.compose.ui.graphics.ImageBitmap>(4, 0.75f, true) {
        override fun removeEldestEntry(eldest: MutableMap.MutableEntry<Key, androidx.compose.ui.graphics.ImageBitmap>?) = size > 3
    }

    /** One soft light: which colour, where (page widths / heights), how wide, how strong. */
    private class Light(val color: Int, val x: Float, val y: Float, val rx: Float, val ry: Float, val power: Float)

    // About three are in view on any tab; they overlap everywhere, so the picture is one gradient, not blobs on a ground.
    private val lights = arrayOf(
        Light(0, 0.06f, 0.08f, 0.62f, 0.27f, 1.00f),
        Light(1, 0.98f, 0.34f, 0.46f, 0.25f, 0.85f),
        Light(2, 0.22f, 0.92f, 0.60f, 0.24f, 0.80f),
        Light(0, 1.42f, 0.80f, 0.50f, 0.30f, 0.90f),
        Light(2, 1.55f, 0.06f, 0.44f, 0.22f, 0.70f),
    )

    /** Pixels of the field left of the page's left edge at [pan]. */
    fun shift(pageW: Int, pan: Float): Float = pageW * (SPAN - 1f) * pan.coerceIn(0f, 1f)

    fun androidx.compose.ui.graphics.drawscope.DrawScope.drawField(
        c: DockColors, page: androidx.compose.ui.unit.IntSize, pan: Float,
    ) {
        val bmp = bitmap(c, page.width, page.height) ?: return drawRect(c.page)
        // Whole bitmap pixels would step; a fractional translation keeps the drift smooth.
        translate(-shift(page.width, pan), 0f) {
            drawImage(
                bmp, dstSize = androidx.compose.ui.unit.IntSize((page.width * SPAN).toInt(), page.height),
                filterQuality = androidx.compose.ui.graphics.FilterQuality.Low,
            )
        }
    }

    private var shaderOf: android.graphics.Bitmap? = null
    private var shader: android.graphics.BitmapShader? = null
    private val matrix = android.graphics.Matrix()

    /**
     * The field as a shader whose page origin sits at ([x], [y]) of whatever draws with it; null for a flat page. One
     * shared instance: set up, use it, move on.
     */
    fun shader(c: DockColors, page: androidx.compose.ui.unit.IntSize, pan: Float, x: Float, y: Float): android.graphics.Shader? {
        val bmp = bitmap(c, page.width, page.height)?.asAndroidBitmap() ?: return null
        val sh = shader?.takeIf { shaderOf === bmp } ?: android.graphics.BitmapShader(
            bmp, android.graphics.Shader.TileMode.CLAMP, android.graphics.Shader.TileMode.CLAMP,
        ).also {
            if (android.os.Build.VERSION.SDK_INT >= 33) it.filterMode = android.graphics.BitmapShader.FILTER_MODE_LINEAR
            shaderOf = bmp; shader = it
        }
        matrix.setScale(page.width * SPAN / bmp.width, page.height.toFloat() / bmp.height)
        matrix.postTranslate(x - shift(page.width, pan), y)
        sh.setLocalMatrix(matrix)
        return sh
    }

    private fun bitmap(c: DockColors, w: Int, h: Int): androidx.compose.ui.graphics.ImageBitmap? {
        if (w <= 0 || h <= 0 || c.backdropA.alpha == 0f) return null
        return cache.getOrPut(Key(c.backdropA, c.backdropB, c.backdropC, c.page, w, h)) { paint(c, w, h) }
    }

    /**
     * Each pixel is the ground and the lights mixed by their (gaussian) weights, so colours flow into each other with no
     * edge anywhere. A grain of about one 8-bit step hides the banding that a gradient this slow shows on a large screen.
     */
    private fun paint(c: DockColors, w: Int, h: Int): androidx.compose.ui.graphics.ImageBitmap {
        val bw = (w * SPAN / SCALE).toInt().coerceAtLeast(1)
        val bh = (h / SCALE).coerceAtLeast(1)
        val tones = arrayOf(c.backdropA, c.backdropB, c.backdropC)
        val n = lights.size
        val gx = Array(n) { i -> FloatArray(bw) { x -> bell((x + 0.5f) / bw * SPAN - lights[i].x, lights[i].rx) * lights[i].power } }
        val gy = Array(n) { i -> FloatArray(bh) { y -> bell((y + 0.5f) / bh - lights[i].y, lights[i].ry) } }
        val r = FloatArray(n) { tones[lights[it].color].red }
        val g = FloatArray(n) { tones[lights[it].color].green }
        val b = FloatArray(n) { tones[lights[it].color].blue }
        val ground = if (c.isDark) 0.45f else 0.75f
        val px = IntArray(bw * bh)
        val rnd = java.util.Random(7)
        for (y in 0 until bh) for (x in 0 until bw) {
            var sum = ground
            var pr = c.page.red * ground; var pg = c.page.green * ground; var pb = c.page.blue * ground
            for (i in 0 until n) {
                val k = gx[i][x] * gy[i][y]
                sum += k; pr += r[i] * k; pg += g[i] * k; pb += b[i] * k
            }
            val grain = (rnd.nextFloat() - rnd.nextFloat()) * 1.3f + 0.5f
            fun ch(v: Float) = (v / sum * 255f + grain).toInt().coerceIn(0, 255)
            px[y * bw + x] = (0xFF shl 24) or (ch(pr) shl 16) or (ch(pg) shl 8) or ch(pb)
        }
        return android.graphics.Bitmap.createBitmap(px, bw, bh, android.graphics.Bitmap.Config.ARGB_8888).asImageBitmap()
    }

    private fun bell(d: Float, r: Float): Float = kotlin.math.exp(-(d * d) / (r * r))
}

/** Where a node sits in its window, for the page-coloured fades. Written in layout, read in draw. */
private class PagePlace {
    var at by androidx.compose.runtime.mutableStateOf(Offset.Zero)
    var page by androidx.compose.runtime.mutableStateOf(androidx.compose.ui.unit.IntSize.Zero)
}

/**
 * Content dissolving into the page at the top and bottom of this node, without an offscreen buffer: a strip of the page
 * itself (its flat colour, or the matching piece of the colour field) is drawn over the content with a gradient opacity.
 *
 * @param topStops / [bottomStops] fraction down the strip to the opacity of the page there.
 * @param topAmount / [bottomAmount] 0..1 strength, read in the draw phase (e.g. from a scroll position).
 */
@Composable
internal fun Modifier.dockPageFade(
    top: androidx.compose.ui.unit.Dp,
    bottom: androidx.compose.ui.unit.Dp,
    topStops: Array<Pair<Float, Float>>,
    bottomStops: Array<Pair<Float, Float>>,
    topAmount: () -> Float = { 1f },
    bottomAmount: () -> Float = { 1f },
): Modifier {
    if (top.value <= 0f && bottom.value <= 0f) return this
    val c = LocalDockColors.current
    val pan = LocalPagePan.current
    // Before API 28 a hardware canvas cannot combine two shaders: the flat page colour is close enough there.
    val fields = c.backdropA.alpha > 0f && android.os.Build.VERSION.SDK_INT >= 28
    val place = androidx.compose.runtime.remember { PagePlace() }
    return this
        .then(
            if (!fields) Modifier else Modifier.onGloballyPositioned { lc ->
                val root = lc.findRootCoordinates()
                place.at = root.localPositionOf(lc, Offset.Zero)
                place.page = root.size
            }
        )
        .drawWithCache {
            val topPx = top.toPx().coerceAtMost(size.height / 2f)
            val bottomPx = bottom.toPx().coerceAtMost(size.height / 2f)
            val ink = if (fields) Color.Black else c.page
            fun ramp(stops: Array<Pair<Float, Float>>, y0: Float, y1: Float) = android.graphics.LinearGradient(
                0f, y0, 0f, y1.coerceAtLeast(y0 + 1f),
                IntArray(stops.size) { ink.copy(alpha = stops[it].second).toArgb() },
                FloatArray(stops.size) { stops[it].first }, android.graphics.Shader.TileMode.CLAMP,
            )
            val topRamp = ramp(topStops, 0f, topPx)
            val bottomRamp = ramp(bottomStops, size.height - bottomPx, size.height)
            val paint = android.graphics.Paint()
            onDrawWithContent {
                drawContent()
                fun edge(ramp: android.graphics.Shader, y0: Float, y1: Float, amount: Float) {
                    if (y1 - y0 < 1f || amount <= 0f) return
                    val field = if (fields) PageField.shader(c, place.page, pan.at, -place.at.x, -place.at.y) else null
                    paint.shader = if (field == null) ramp
                    else android.graphics.ComposeShader(ramp, field, android.graphics.PorterDuff.Mode.SRC_IN)
                    paint.alpha = (amount.coerceIn(0f, 1f) * 255f).toInt()
                    drawIntoCanvas { it.nativeCanvas.drawRect(0f, y0, size.width, y1, paint) }
                }
                edge(topRamp, 0f, topPx, topAmount())
                edge(bottomRamp, size.height - bottomPx, size.height, bottomAmount())
            }
        }
}

private val ShellTopStops = arrayOf(0f to 0.96f, 0.55f to 0.80f, 1f to 0f)
private val ShellBottomStops = arrayOf(0f to 0f, 1f to 0.85f)
private val SoftTopStops = arrayOf(0f to 1f, 0.35f to 0.80f, 1f to 0f)
private val SoftBottomStops = arrayOf(0f to 0f, 0.65f to 0.80f, 1f to 1f)

/**
 * Scroll-edge effect (DEPTH only; a no-op in every other style and when transparency is reduced): content dissolves
 * under the status bar and under the system's gesture bar. It stops short of the tab bar: content at full strength is
 * what the glass there blurs and bends.
 */
@Composable
fun Modifier.dockScrollEdge(top: androidx.compose.ui.unit.Dp, bottom: androidx.compose.ui.unit.Dp): Modifier {
    if (!com.droiddock.app.ui.theme.glass.frostActive()) return this
    return dockPageFade(top, bottom, ShellTopStops, ShellBottomStops)
}

/**
 * For a scrolling area that ends at a fixed row instead of a bar (onboarding pages): what scrolls past the top or
 * bottom edge fades into the page instead of being cut in half. Every style. The fade grows with the scroll distance,
 * so nothing is dimmed while the content is at rest.
 */
@Composable
fun Modifier.dockScrollFade(
    state: androidx.compose.foundation.ScrollState,
    edge: androidx.compose.ui.unit.Dp = 28.dp,
): Modifier {
    val px = with(androidx.compose.ui.platform.LocalDensity.current) { edge.toPx() }
    return dockPageFade(
        edge, edge, SoftTopStops, SoftBottomStops,
        topAmount = { (state.value / px).coerceIn(0f, 1f) },
        bottomAmount = { ((state.maxValue - state.value) / px).coerceIn(0f, 1f) },
    )
}
