package com.droiddock.app.ui.components

import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.interaction.collectIsPressedAsState
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.navigationBars
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.layout.windowInsetsPadding
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.selectableGroup
import androidx.compose.material3.Badge
import androidx.compose.material3.BadgedBox
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.Stable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.runtime.withFrameNanos
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.CompositingStrategy
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.input.pointer.PointerEventPass
import androidx.compose.ui.input.pointer.PointerEventTimeoutCancellationException
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.input.pointer.positionChange
import androidx.compose.ui.layout.Layout
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalLayoutDirection
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.rememberTextMeasurer
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Constraints
import androidx.compose.ui.unit.LayoutDirection
import androidx.compose.ui.unit.dp
import com.droiddock.app.ui.theme.DockMotion
import com.droiddock.app.ui.theme.DockTheme
import com.droiddock.app.ui.theme.glass.glassBar
import kotlinx.coroutines.channels.Channel
import kotlin.math.abs
import kotlin.math.exp
import kotlin.math.roundToInt
import kotlin.math.sign
import kotlin.math.sqrt

/**
 * Where things sit in the glass tab bar, in pixels from its start edge. The selected tab is wider than the others (it
 * holds its label); a tab's width depends only on how close the droplet is to it, so the widths always add up to the
 * same total and the droplet's centre moves in proportion to its position. That is what lets it follow a finger 1:1.
 */
internal class GlassNavMetrics(val count: Int, val width: Float, val height: Float, val inset: Float, selected: Float, minBase: Float) {
    private val inner = width - 2 * inset
    /** Width of the tab the droplet is on. */
    val wide: Float = if (count <= 1) inner else selected.coerceAtMost(inner - (count - 1) * minBase).coerceAtLeast(inner / count)
    /** Width of every other tab. */
    val base: Float = if (count <= 1) inner else (inner - wide) / (count - 1)

    /** 1 when the droplet rests on [i], 0 when it is a tab or more away. */
    fun nearness(i: Int, at: Float): Float = (1f - abs(i - at)).coerceIn(0f, 1f)

    /** Centre of the droplet at position [at] (a tab index, fractional between tabs). */
    fun dropCentre(at: Float): Float = inset + at * base + wide / 2

    /** Start edge and width of tab [i] while the droplet is at [at]. */
    fun left(i: Int, at: Float): Float {
        var x = inset
        for (j in 0 until i) x += widthOf(j, at)
        return x
    }

    fun widthOf(i: Int, at: Float): Float = base + (wide - base) * nearness(i, at)

    /** The droplet position that puts its centre under a finger at [x]. */
    fun positionAt(x: Float): Float = if (base <= 0f) 0f else (x - inset - wide / 2) / base
}

/**
 * The droplet as a small physical thing: a position, a speed, and a body that stretches with the speed and wobbles back.
 * One simulation drives every way it can move (tap, drag, fling, hold), so there is never a hand-over between two
 * animations. Units are tabs and seconds.
 */
@Stable
internal class DropletMotion(start: Float) {
    /** Position, as a tab index. */
    var at by mutableFloatStateOf(start)
        private set
    /** Length change of the body: 0 round, positive stretched, briefly negative as it recoils. */
    var stretch by mutableFloatStateOf(0f)
        private set
    /** 0 at rest, 1 under a finger, something in between in flight. */
    var energy by mutableFloatStateOf(0f)
        private set
    var held by mutableStateOf(false)
        private set
    var speed = 0f
        private set

    var target = start
    var stiffness = 360f
    var damping = 0.8f

    private var stretchSpeed = 0f
    private var finger = 0f
    private var fingerSpeed = 0f
    private var lastFinger = 0f
    private var lag = 0f
    private var last = 0f

    /** A finger takes hold at [x]. Whatever distance there is to the droplet is closed in a few frames, not a jump. */
    fun grab(x: Float, max: Float) {
        held = true
        finger = band(x, max)
        lastFinger = finger
        fingerSpeed = 0f
        lag = at - finger
        last = at
    }

    fun drag(x: Float, max: Float) {
        finger = band(x, max)
        // Straight to the finger, in the same frame as the touch event.
        at = finger + lag
    }

    /**
     * The finger lets go. Returns the tab it settles on: the one under the finger, a little further along if it was
     * moving. The finger decides, not the droplet, which may still be on its way: a slow tap must not pick the old tab.
     */
    fun release(max: Float): Int {
        held = false
        target = (finger + fingerSpeed.coerceIn(-6f, 6f) * 0.07f).roundToInt().toFloat().coerceIn(0f, max)
        return target.roundToInt()
    }

    fun snapTo(x: Float) { at = x; target = x; last = x; stretch = 0f; energy = 0f; speed = 0f; stretchSpeed = 0f; held = false }

    /** Advances by [seconds]; false once everything is at rest. */
    fun step(seconds: Float): Boolean {
        val dt = seconds.coerceIn(0.001f, 0.034f)
        if (held) {
            lag *= exp(-dt / 0.045f)
            at = finger + lag
            speed += ((at - last) / dt - speed) * (1f - exp(-dt / 0.035f))
            last = at
            fingerSpeed += ((finger - lastFinger) / dt - fingerSpeed) * (1f - exp(-dt / 0.035f))
            lastFinger = finger
        }
        val n = (dt / 0.004f).toInt() + 1
        val h = dt / n
        var p = at
        var v = speed
        var s = stretch
        var sv = stretchSpeed
        val c = 2f * damping * sqrt(stiffness)
        repeat(n) {
            if (!held) {
                v += (-(p - target) * stiffness - v * c) * h
                p += v * h
            }
            val want = (abs(v) * 0.040f).coerceAtMost(0.34f)
            sv += ((want - s) * 520f - sv * 2f * 0.40f * sqrt(520f)) * h
            s += sv * h
        }
        val want = if (held) 1f else (abs(v) * 0.09f).coerceAtMost(0.7f)
        energy += (want - energy) * (1f - exp(-dt / (if (want > energy) 0.05f else 0.11f)))
        speed = v; stretch = s; stretchSpeed = sv
        if (!held) at = p
        val still = !held && abs(at - target) < 0.0008f && abs(v) < 0.01f && abs(s) < 0.002f && abs(sv) < 0.02f && energy < 0.004f
        if (still) snapTo(target)
        return !still
    }

    /** Past the first or last tab the droplet gives a little and pulls back. */
    private fun band(x: Float, max: Float): Float {
        val over = if (x < 0f) x else if (x > max) x - max else return x
        return x - over + sign(over) * 0.16f * (1f - exp(-abs(over) * 1.6f))
    }
}

/**
 * The Liquid Glass tab bar: one floating pane of clear glass over the page, with a second, lighter drop of glass in it
 * for the selected tab. Only that tab shows its label.
 *
 * Tap a tab and the drop flies there. Press and hold, or drag, and the drop is under the finger: it swells, bends what is
 * behind it more strongly and draws the edge of the bar out around it, stretches with speed and wobbles as it stops. The
 * tab it is over is chosen when the finger lifts.
 *
 * Everything that moves is read while drawing or placing layers: a frame of the animation does no composition or layout.
 */
@Composable
internal fun GlassNavBar(items: List<DockNavItem>, selected: String?, onSelect: (String) -> Unit, modifier: Modifier) {
    val height = DockTheme.spacing.navHeight
    val motion = DockTheme.motion
    val haptics = DockTheme.haptics
    val rtl = LocalLayoutDirection.current == LayoutDirection.Rtl
    val ink = MaterialTheme.colorScheme.onSurface
    val labelStyle = MaterialTheme.typography.labelLarge

    val index = items.indexOfFirst { it.id == selected }
    val max = (items.size - 1).coerceAtLeast(0).toFloat()
    // Nothing selected (an overlay page): the droplet fades where it is instead of sliding away.
    val shown = animateFloatAsState(if (index >= 0) 1f else 0f, motion.fade(), label = "nav-shown")
    val drop = remember { DropletMotion(index.coerceAtLeast(0).toFloat()) }
    val metrics = remember { mutableStateOf<GlassNavMetrics?>(null) }

    val wake = remember { Channel<Unit>(Channel.CONFLATED) }
    LaunchedEffect(motion) {
        drop.stiffness = motion.spatialStiffness * 1.15f
        drop.damping = motion.spatialDamping.coerceIn(0.66f, 1f)
    }
    LaunchedEffect(index, motion) {
        if (index < 0) return@LaunchedEffect
        if (motion.enabled) { drop.target = index.toFloat(); wake.trySend(Unit) } else drop.snapTo(index.toFloat())
    }
    LaunchedEffect(Unit) {
        for (go in wake) {
            var last = withFrameNanos { it }
            var moving = true
            while (moving) withFrameNanos { now -> moving = drop.step((now - last) / 1e9f); last = now }
        }
    }

    // The selected tab is as wide as the longest label needs, so its width does not change from tab to tab.
    val measurer = rememberTextMeasurer()
    val density = LocalDensity.current
    val widest = remember(items, labelStyle, density) {
        items.maxOfOrNull { measurer.measure(it.label, labelStyle, maxLines = 1).size.width } ?: 0
    }

    val itemsNow by rememberUpdatedState(items)
    val selectedNow by rememberUpdatedState(selected)
    val pick by rememberUpdatedState(onSelect)
    val drag = Modifier.pointerInput(motion.enabled, rtl) {
        if (!motion.enabled) return@pointerInput
        fun place(x: Float): Float = metrics.value?.positionAt(if (rtl) size.width - x else x) ?: 0f
        awaitEachGesture {
            // Watched before the tabs see it, and left alone until it is clearly a hold or a drag: a tap stays theirs.
            val down = awaitFirstDown(requireUnconsumed = false, pass = PointerEventPass.Initial)
            var grabbed = false
            var x = down.position.x
            var moved = 0f
            fun grab() {
                grabbed = true
                drop.grab(place(x), (itemsNow.size - 1).toFloat())
                haptics.select()
                wake.trySend(Unit)
            }
            while (true) {
                val event = if (grabbed) awaitPointerEvent(PointerEventPass.Initial) else {
                    val left = HOLD_MS - ((currentEvent.changes.firstOrNull()?.uptimeMillis ?: down.uptimeMillis) - down.uptimeMillis)
                    try {
                        withTimeout(left.coerceAtLeast(1L)) { awaitPointerEvent(PointerEventPass.Initial) }
                    } catch (_: PointerEventTimeoutCancellationException) {
                        grab()
                        continue
                    }
                }
                val change = event.changes.firstOrNull { it.id == down.id } ?: break
                if (!change.pressed) {
                    if (grabbed) change.consume()
                    break
                }
                x = change.position.x
                moved += change.positionChange().x
                if (!grabbed) {
                    if (abs(change.position.y - down.position.y) > viewConfiguration.touchSlop * 2) return@awaitEachGesture
                    if (abs(moved) > viewConfiguration.touchSlop * 0.6f) grab()
                }
                if (grabbed) {
                    val before = drop.at.roundToInt()
                    drop.drag(place(x), (itemsNow.size - 1).toFloat())
                    if (drop.at.roundToInt() != before) haptics.select()
                    change.consume()
                }
            }
            if (grabbed) {
                val chosen = itemsNow.getOrNull(drop.release((itemsNow.size - 1).toFloat()))
                wake.trySend(Unit)
                if (chosen != null && chosen.id != selectedNow) pick(chosen.id)
            }
        }
    }

    Box(
        modifier.fillMaxWidth().windowInsetsPadding(WindowInsets.navigationBars).padding(bottom = 12.dp),
        contentAlignment = Alignment.Center,
    ) {
        Layout(
            modifier = Modifier
                .padding(horizontal = 20.dp).widthIn(max = 480.dp).fillMaxWidth().height(height)
                .glassBar { g ->
                    val m = metrics.value ?: return@glassBar
                    val e = drop.energy
                    val s = drop.stretch
                    val w = m.wide * (1f + s) * (1f + 0.04f * e)
                    // Thinner while it is long, so its volume stays about the same; swollen while held.
                    val h = (m.height - 2 * m.inset) * (1f - 0.42f * s) * (1f + 0.20f * e)
                    val c = m.dropCentre(drop.at).let { if (rtl) size.width - it else it }
                    g.dropLeft = c - w / 2; g.dropRight = c + w / 2
                    g.dropTop = (size.height - h) / 2; g.dropBottom = (size.height + h) / 2
                    g.drop = shown.value
                    g.energy = e
                    g.melt = 16.dp.toPx() * e
                }
                .selectableGroup()
                .then(drag),
            content = {
                val presses = items.map { item -> remember(item.id) { MutableInteractionSource() } }
                items.forEachIndexed { i, item ->
                    Box(
                        Modifier
                            .selectable(i == index, interactionSource = presses[i], indication = null, role = Role.Tab) {
                                if (item.id != selected) haptics.select()
                                onSelect(item.id)
                            }
                            .semantics { contentDescription = item.label },
                    )
                }
                items.forEachIndexed { i, item ->
                    val pressed by presses[i].collectIsPressedAsState()
                    val squeeze = animateFloatAsState(if (pressed) 0.88f else 1f, if (pressed) motion.pressIn() else motion.pressOut(), label = "nav-press")
                    Box(
                        Modifier.clearAndSetSemantics { }.graphicsLayer { scaleX = squeeze.value; scaleY = squeeze.value },
                        contentAlignment = Alignment.Center,
                    ) {
                        val near = { (metrics.value?.nearness(i, drop.at) ?: 0f) * shown.value }
                        // Outline and filled icon cross-fade as the droplet arrives.
                        NavGlyph(item.icon, ink, badge = item.badge) { 0.80f * (1f - near()) }
                        NavGlyph(item.selectedIcon, ink, badge = false) { near() }
                    }
                }
                items.forEach { item ->
                    Text(
                        item.label, style = labelStyle, color = ink, maxLines = 1, overflow = TextOverflow.Ellipsis,
                        modifier = Modifier.clearAndSetSemantics { },
                    )
                }
            },
        ) { all, constraints ->
            val n = items.size
            val w = constraints.maxWidth
            val h = constraints.maxHeight
            val icon = 24.dp.roundToPx()
            val gap = 7.dp.roundToPx()
            val side = 16.dp.roundToPx()
            val m = GlassNavMetrics(
                n, w.toFloat(), h.toFloat(), 6.dp.toPx(), (icon + gap + widest + 2 * side).toFloat(), 46.dp.toPx(),
            )
            metrics.value = m
            val rest = index.coerceAtLeast(0).toFloat()
            val targets = List(n) { all[it].measure(Constraints.fixed(m.widthOf(it, rest).roundToInt(), h)) }
            val icons = List(n) { all[n + it].measure(Constraints()) }
            val room = (m.wide - icon - gap - 2 * 10.dp.toPx()).roundToInt().coerceAtLeast(0)
            val labels = List(n) { all[2 * n + it].measure(Constraints(maxWidth = room)) }
            layout(w, h) {
                // The touch targets are where the tabs rest; only what is seen moves.
                targets.forEachIndexed { i, p -> p.placeRelative(m.left(i, rest).roundToInt(), 0) }
                for (i in 0 until n) {
                    val ic = icons[i]
                    val lb = labels[i]
                    fun iconCentre(): Float {
                        val at = drop.at
                        val near = m.nearness(i, at) * shown.value
                        return m.left(i, at) + m.widthOf(i, at) / 2 - near * (gap + lb.width) / 2f
                    }
                    ic.placeWithLayer(0, (h - ic.height) / 2) {
                        val x = iconCentre()
                        translationX = (if (rtl) w - x else x) - ic.width / 2f
                    }
                    lb.placeWithLayer(0, (h - lb.height) / 2) {
                        val near = m.nearness(i, drop.at) * shown.value
                        val a = ((near - 0.45f) / 0.55f).coerceIn(0f, 1f)
                        alpha = a * a * (3f - 2f * a)
                        compositingStrategy = CompositingStrategy.ModulateAlpha
                        val x = iconCentre() + icon / 2f + gap
                        translationX = if (rtl) w - x - lb.width else x
                    }
                }
            }
        }
    }
}

@Composable
private fun NavGlyph(icon: ImageVector, tint: Color, badge: Boolean, alpha: () -> Float) {
    val fade = Modifier.graphicsLayer {
        this.alpha = alpha().coerceIn(0f, 1f)
        compositingStrategy = CompositingStrategy.ModulateAlpha
    }
    if (badge) {
        // The dot stays at full strength whichever icon is showing.
        BadgedBox(badge = { Badge(containerColor = MaterialTheme.colorScheme.error) }) {
            Icon(icon, null, tint = tint, modifier = Modifier.size(24.dp).then(fade))
        }
    } else {
        Icon(icon, null, tint = tint, modifier = Modifier.size(24.dp).then(fade))
    }
}

/** How long a still finger rests before the droplet comes to it. */
private const val HOLD_MS = 150L
