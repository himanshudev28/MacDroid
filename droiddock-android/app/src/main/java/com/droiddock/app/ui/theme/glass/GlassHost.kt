package com.droiddock.app.ui.theme.glass

import android.content.Context
import android.graphics.RenderEffect
import android.graphics.Shader
import android.os.Build
import androidx.annotation.RequiresApi
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxScope
import androidx.compose.material3.MaterialTheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.Stable
import androidx.compose.runtime.remember
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.geometry.RoundRect
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.asComposeRenderEffect
import androidx.compose.ui.graphics.drawscope.ContentDrawScope
import androidx.compose.ui.graphics.drawscope.DrawScope
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.graphics.drawscope.clipPath
import androidx.compose.ui.graphics.drawscope.drawIntoCanvas
import androidx.compose.ui.graphics.drawscope.translate
import androidx.compose.ui.graphics.layer.GraphicsLayer
import androidx.compose.ui.graphics.layer.drawLayer
import androidx.compose.ui.graphics.nativeCanvas
import androidx.compose.ui.graphics.rememberGraphicsLayer
import androidx.compose.ui.layout.LayoutCoordinates
import androidx.compose.ui.layout.findRootCoordinates
import androidx.compose.ui.node.DrawModifierNode
import androidx.compose.ui.node.GlobalPositionAwareModifierNode
import androidx.compose.ui.node.ModifierNodeElement
import androidx.compose.ui.node.invalidateDraw
import androidx.compose.ui.node.requireGraphicsContext
import androidx.compose.ui.platform.InspectorInfo
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.IntSize
import androidx.compose.ui.unit.dp
import com.droiddock.app.ui.theme.DockColors
import com.droiddock.app.ui.theme.LocalDockColors
import com.droiddock.app.ui.theme.LocalPagePan
import com.droiddock.app.ui.theme.PageField
import com.droiddock.app.ui.theme.PagePan
import kotlin.math.ceil

/**
 * The page under a floating bar, recorded once per change and drawn from that recording both on screen and inside the
 * bar's glass. Scrolling moves the rows' own render nodes, so a scroll frame records nothing here.
 */
@Stable
class GlassCapture internal constructor(internal val layer: GraphicsLayer) {
    internal var coords: LayoutCoordinates? = null
}

/**
 * The captured page a bar may sample, or null where there is none: inside the captured content itself (glass that drew
 * its own backdrop would draw itself), and whenever the tier has no live blur. Only a [GlassHost]'s `overlay` sees it.
 */
val LocalGlassCapture = staticCompositionLocalOf<GlassCapture?> { null }

/** True inside a floating top bar, where a round button is its own small pane of bar glass. */
val LocalOnGlassBar = staticCompositionLocalOf { false }

/**
 * Hosts floating glass: [content] is what the bars float over, [overlay] holds the bars. The overlay is a sibling of
 * the captured layer, never a child, so there is no feedback loop. There is one host, the shell's: a second capture
 * inside it would render every page twice more per frame.
 */
@Composable
fun GlassHost(
    modifier: Modifier = Modifier,
    content: @Composable BoxScope.() -> Unit,
    overlay: @Composable BoxScope.() -> Unit,
) {
    val tier = LocalGlassSpec.current.tier
    Box(modifier) {
        if (tier == GlassTier.BLUR || tier == GlassTier.LENS) {
            val layer = rememberGraphicsLayer()
            val capture = remember(layer) { GlassCapture(layer) }
            CompositionLocalProvider(LocalGlassCapture provides null) {
                Box(Modifier.matchParentSize().then(CaptureElement(capture, LocalContext.current.applicationContext))) { content() }
            }
            CompositionLocalProvider(LocalGlassCapture provides capture) { overlay() }
        } else {
            CompositionLocalProvider(LocalGlassCapture provides null) {
                Box(Modifier.matchParentSize()) { content() }
                overlay()
            }
        }
    }
}

private data class CaptureElement(val capture: GlassCapture, val ctx: Context) : ModifierNodeElement<CaptureNode>() {
    override fun create() = CaptureNode(capture, ctx)
    override fun update(node: CaptureNode) { node.capture = capture; node.ctx = ctx; node.invalidateDraw() }
    override fun InspectorInfo.inspectableProperties() { name = "glassCapture" }
}

private class CaptureNode(var capture: GlassCapture, var ctx: Context) :
    Modifier.Node(), DrawModifierNode, GlobalPositionAwareModifierNode {
    override fun ContentDrawScope.draw() {
        val scope = this
        capture.layer.record { scope.drawContent() }
        drawLayer(capture.layer)
        GlassKillSwitch.markEngineUsed(ctx)
    }
    override fun onGloballyPositioned(coordinates: LayoutCoordinates) { capture.coords = coordinates }
    override fun onDetach() { capture.coords = null }
}

/**
 * Where a bar's glass and the droplet inside it are right now, in pixels from the node's top-left corner. Filled again
 * on every draw, so anything it reads (a spring, a finger, a scroll position) only redraws, never recomposes.
 */
class GlassBarGeometry {
    var left = 0f
    var top = 0f
    var right = 0f
    var bottom = 0f
    var radius = 0f
    var dropLeft = 0f
    var dropTop = 0f
    var dropRight = 0f
    var dropBottom = 0f
    /** 0 = no droplet, 1 = fully there. */
    var drop = 0f
    /** 0 at rest, 1 held: the droplet clears and bends more. A strength, not a mode. */
    var energy = 0f
    /** How far (px) the bar's outline is drawn to the droplet, like two drops merging. 0 = not at all. */
    var melt = 0f

    internal fun reset(size: Size) {
        left = 0f; top = 0f; right = size.width; bottom = size.height; radius = size.minDimension / 2f
        dropLeft = 0f; dropTop = 0f; dropRight = 0f; dropBottom = 0f; drop = 0f; energy = 0f; melt = 0f
    }
}

/**
 * A floating glass bar: live page content (blurred, bent at the edge), one tint, one rim, a droplet, a soft shadow.
 * The whole bar is one program, so its outline and its droplet can move, stretch, merge and collapse freely by changing
 * numbers. It is always the same program at the same tier: motion never swaps the material.
 *
 * Outside Liquid Glass (or with transparency reduced) it is an opaque capsule with an outline.
 */
@Composable
fun Modifier.glassBar(geometry: DrawScope.(GlassBarGeometry) -> Unit = NoGeometry): Modifier = this then GlassBarElement(
    spec = LocalGlassSpec.current,
    colors = LocalDockColors.current,
    capture = LocalGlassCapture.current,
    pan = LocalPagePan.current,
    outline = MaterialTheme.colorScheme.outlineVariant,
    selection = MaterialTheme.colorScheme.secondaryContainer,
    geometry = geometry,
)

private val NoGeometry: DrawScope.(GlassBarGeometry) -> Unit = {}

private data class GlassBarElement(
    val spec: GlassSpec,
    val colors: DockColors,
    val capture: GlassCapture?,
    val pan: PagePan,
    val outline: Color,
    val selection: Color,
    val geometry: DrawScope.(GlassBarGeometry) -> Unit,
) : ModifierNodeElement<GlassBarNode>() {
    override fun create() = GlassBarNode(this)
    override fun update(node: GlassBarNode) { node.args = this; node.stale = true; node.invalidateDraw() }
    override fun InspectorInfo.inspectableProperties() { name = "glassBar" }
}

private class GlassBarNode(var args: GlassBarElement) :
    Modifier.Node(), DrawModifierNode, GlobalPositionAwareModifierNode {
    var stale = true
    private var fx: GraphicsLayer? = null
    private val geo = GlassBarGeometry()
    private var inPage = Offset.Zero
    private var inCapture = Offset.Zero
    private var page = IntSize.Zero
    private var panned = Float.NaN
    private var recorded: Size? = null
    private var blurPx = -1f
    private var blur: RenderEffect? = null
    private val quad = android.graphics.Paint()
    private val path = Path()

    override fun onDetach() {
        fx?.let { requireGraphicsContext().releaseGraphicsLayer(it) }
        fx = null
        recorded = null
    }

    override fun onGloballyPositioned(coordinates: LayoutCoordinates) {
        val root = coordinates.findRootCoordinates()
        val p = root.localPositionOf(coordinates, Offset.Zero)
        val c = args.capture?.coords?.takeIf { it.isAttached }?.localPositionOf(coordinates, Offset.Zero) ?: Offset.Zero
        if (p != inPage || c != inCapture || page != root.size) {
            inPage = p; inCapture = c; page = root.size
            stale = true
            invalidateDraw()
        }
    }

    override fun ContentDrawScope.draw() {
        geo.reset(size)
        with(args) { geometry(geo) }
        val spec = args.spec
        when {
            !spec.glass -> drawSolid()
            spec.optics && Build.VERSION.SDK_INT >= 33 -> {
                drawShadow()
                if (args.capture != null) drawLive() else drawStill()
            }
            args.capture != null && Build.VERSION.SDK_INT >= 31 -> drawBlurred()
            else -> drawTintAndRim(0.90f)
        }
        drawContent()
    }

    @RequiresApi(33)
    private fun DrawScope.drawShadow() {
        val dark = args.colors.isDark
        val blur = 22.dp.toPx()
        val dy = 8.dp.toPx()
        with(GlassShaders.shadow) {
            setFloatUniform("geo", (geo.left + geo.right) / 2, (geo.top + geo.bottom) / 2 + dy, (geo.right - geo.left) / 2 - dy / 2, (geo.bottom - geo.top) / 2 - dy / 2)
            setFloatUniform("radius", geo.radius - dy / 2)
            setFloatUniform("look", if (dark) 0.50f else 0.20f, blur)
            if (dark) setFloatUniform("color", 0f, 0f, 0f) else setFloatUniform("color", 0.10f, 0.09f, 0.20f)
        }
        quad.shader = GlassShaders.shadow
        drawIntoCanvas {
            it.nativeCanvas.drawRect(geo.left - blur, geo.top - blur + dy, geo.right + blur, geo.bottom + blur + dy, quad)
        }
    }

    /** Records the page (colour fields, then the captured content) as seen through this bar. Only when something moved. */
    private fun DrawScope.recordBehind(layer: GraphicsLayer, pad: Float) {
        val shift = args.pan.at
        if (!stale && recorded == size && panned == shift) return
        stale = false
        recorded = size
        panned = shift
        val colors = args.colors
        val whole = page
        val at = inPage
        val from = inCapture
        val capture = args.capture
        layer.record(size = IntSize(ceil(size.width + 2 * pad).toInt(), ceil(size.height + 2 * pad).toInt())) {
            translate(pad - at.x, pad - at.y) { with(PageField) { drawField(colors, whole, shift) } }
            if (capture != null) translate(pad - from.x, pad - from.y) { drawLayer(capture.layer) }
        }
        layer.topLeft = IntOffset(-pad.toInt(), -pad.toInt())
    }

    private fun layer(): GraphicsLayer = fx ?: requireGraphicsContext().createGraphicsLayer().also { fx = it }

    @RequiresApi(31)
    private fun DrawScope.blurEffect(): RenderEffect {
        val r = args.spec.blurRadius.toPx().coerceAtLeast(1f)
        val now = blur
        if (now != null && r == blurPx) return now
        blurPx = r
        return RenderEffect.createBlurEffect(r, r, Shader.TileMode.CLAMP).also { blur = it }
    }

    @RequiresApi(33)
    private fun DrawScope.drawLive() {
        val pad = BLEED.toPx().toInt().toFloat()
        val layer = layer()
        recordBehind(layer, pad)
        bindBar(pad)
        layer.renderEffect = RenderEffect.createChainEffect(
            RenderEffect.createRuntimeShaderEffect(GlassShaders.bar, "content"), blurEffect(),
        ).asComposeRenderEffect()
        drawLayer(layer)
    }

    /** The same program over the page's own colour fields: no live blur, no offscreen buffer. */
    @RequiresApi(33)
    private fun DrawScope.drawStill() {
        val pad = BLEED.toPx()
        val field = PageField.shader(args.colors, page, args.pan.at, pad - inPage.x, pad - inPage.y)
            ?: return drawTintAndRim(0.90f)
        bindBar(pad)
        GlassShaders.bar.setInputShader("content", field)
        quad.shader = GlassShaders.bar
        translate(-pad, -pad) {
            drawIntoCanvas { it.nativeCanvas.drawRect(0f, 0f, size.width + 2 * pad, size.height + 2 * pad, quad) }
        }
    }

    @RequiresApi(33)
    private fun DrawScope.bindBar(pad: Float) {
        val spec = args.spec
        val r = spec.bar
        val g = geo
        val dark = args.colors.isDark
        val e = g.energy.coerceIn(0f, 1f)
        with(GlassShaders.bar) {
            setFloatUniform("bar", (g.left + g.right) / 2 + pad, (g.top + g.bottom) / 2 + pad, (g.right - g.left) / 2, (g.bottom - g.top) / 2)
            setFloatUniform("barR", g.radius)
            setFloatUniform("drop", (g.dropLeft + g.dropRight) / 2 + pad, (g.dropTop + g.dropBottom) / 2 + pad,
                (g.dropRight - g.dropLeft) / 2, (g.dropBottom - g.dropTop) / 2)
            setFloatUniform("dropR", minOf(g.dropBottom - g.dropTop, g.dropRight - g.dropLeft) / 2)
            // Presence, body, rim. The body thins a little while held, as a pressed drop does.
            setFloatUniform("dropLook", g.drop, (if (dark) 0.20f else 0.34f) * (1f - 0.35f * e), 0.85f + 0.15f * e)
            setFloatUniform("melt", g.melt * g.drop)
            setFloatUniform("optics", r.band.toPx(), r.bend.toPx(), r.rim, r.saturation)
            setFloatUniform("dropOptics", 14.dp.toPx(), 12.dp.toPx() + 10.dp.toPx() * e)
            setFloatUniform("dispersion", spec.dispersion)
            setFloatUniform("rimW", spec.rimWidth.toPx())
            setFloatUniform("tint", r.tint.red, r.tint.green, r.tint.blue, r.tintAlpha)
            setFloatUniform("adapt", r.adapt)
            setFloatUniform("dark", if (dark) 1f else 0f)
        }
    }

    /** Android 12: the system blur, then the drawn edge. */
    @RequiresApi(31)
    private fun DrawScope.drawBlurred() {
        val layer = layer()
        recordBehind(layer, 0f)
        layer.renderEffect = blurEffect().asComposeRenderEffect()
        path.rewind()
        path.addRoundRect(RoundRect(Rect(geo.left, geo.top, geo.right, geo.bottom), CornerRadius(geo.radius)))
        clipPath(path) { drawLayer(layer) }
        drawTintAndRim(args.spec.bar.tintAlpha + 0.14f)
    }

    private fun DrawScope.drawTintAndRim(alpha: Float) {
        val dark = args.colors.isDark
        val r = CornerRadius(geo.radius)
        val at = Offset(geo.left, geo.top)
        val sz = Size(geo.right - geo.left, geo.bottom - geo.top)
        drawRoundRect(args.spec.bar.tint.copy(alpha = alpha), at, sz, r)
        drawDroplet((if (dark) Color.White else Color.Black).copy(alpha = (if (dark) 0.18f else 0.08f) * geo.drop))
        drawDrawnRim(at, sz, r, args.spec, dark)
    }

    private fun DrawScope.drawDroplet(color: Color) {
        if (geo.drop <= 0f) return
        val h = geo.dropBottom - geo.dropTop
        val w = geo.dropRight - geo.dropLeft
        drawRoundRect(color, Offset(geo.dropLeft, geo.dropTop), Size(w, h), CornerRadius(minOf(w, h) / 2))
    }

    private fun DrawScope.drawSolid() {
        val r = CornerRadius(geo.radius)
        val at = Offset(geo.left, geo.top)
        val sz = Size(geo.right - geo.left, geo.bottom - geo.top)
        drawRoundRect(args.spec.solid, at, sz, r)
        drawDroplet(args.selection.copy(alpha = geo.drop.coerceIn(0f, 1f)))
        drawRoundRect(args.outline, at, sz, r, style = Stroke(1.dp.toPx()))
    }

    private companion object {
        /** Room around the bar for the outline to swell into while the droplet is held. */
        val BLEED = 14.dp
    }
}
