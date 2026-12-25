package com.droiddock.app.ui

import androidx.compose.ui.graphics.Color
import com.droiddock.app.ui.components.DropletMotion
import com.droiddock.app.ui.components.GlassNavMetrics
import com.droiddock.app.ui.theme.Appearance
import com.droiddock.app.ui.theme.UiStyle
import com.droiddock.app.ui.theme.glass.GlassSignals
import com.droiddock.app.ui.theme.glass.GlassTier
import com.droiddock.app.ui.theme.glass.resolveGlass
import com.droiddock.app.ui.theme.oklch
import com.droiddock.app.ui.theme.oklchOf
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import kotlin.math.abs

class GlassNavBarTest {
    private fun metrics(n: Int, width: Float = 960f, selected: Float = 330f) = GlassNavMetrics(n, width, 192f, 18f, selected, 138f)

    @Test fun `tabs always fill the bar exactly, wherever the droplet is`() {
        for (n in 1..5) {
            val m = metrics(n)
            for (k in 0..40) {
                val at = k / 40f * (n - 1)
                val sum = (0 until n).sumOf { m.widthOf(it, at).toDouble() }.toFloat()
                assertEquals("n=$n at=$at", 960f - 36f, sum, 0.5f)
                assertEquals(18f, m.left(0, at), 0.01f)
            }
        }
    }

    @Test fun `the droplet sits on the selected tab at rest`() {
        val m = metrics(4)
        for (i in 0..3) assertEquals(m.left(i, i.toFloat()) + m.widthOf(i, i.toFloat()) / 2, m.dropCentre(i.toFloat()), 0.5f)
    }

    @Test fun `finger to position and back is exact`() {
        val m = metrics(5)
        for (x in listOf(180f, 400f, 555f, 780f)) assertEquals(x, m.dropCentre(m.positionAt(x)), 0.01f)
    }

    @Test fun `a very long label never starves the other tabs`() {
        val m = metrics(5, selected = 2_000f)
        assertEquals(138f, m.base, 0.5f)
        assertTrue(m.wide > m.base)
    }

    private fun DropletMotion.settle(maxFrames: Int = 400): Int {
        var frames = 0
        while (step(1f / 120f)) { frames++; assertTrue("never settles", frames < maxFrames) }
        return frames
    }

    @Test fun `a tap flies to the tab and comes fully to rest`() {
        val d = DropletMotion(0f)
        d.target = 3f
        val frames = d.settle()
        assertEquals(3f, d.at, 0f)
        assertEquals(0f, d.stretch, 0f)
        assertEquals(0f, d.energy, 0f)
        assertTrue("took $frames frames", frames in 20..200)
    }

    @Test fun `a held droplet is under the finger in the same frame`() {
        val d = DropletMotion(0f)
        d.grab(0f, 3f)
        repeat(60) { d.step(1f / 120f) }
        for (k in 1..60) {
            val x = k * 0.03f
            d.drag(x, 3f)
            assertEquals(x, d.at, 0.002f)
            d.step(1f / 120f)
            assertEquals(x, d.at, 0.002f)
        }
        assertTrue(d.energy > 0.95f)
        assertTrue("stretches while moving", d.stretch > 0.05f)
    }

    @Test fun `grabbing away from the droplet does not jump`() {
        val d = DropletMotion(0f)
        d.grab(2f, 3f)
        d.drag(2f, 3f)
        assertEquals(0f, d.at, 0.001f)
        var before = d.at
        repeat(60) {
            d.step(1f / 120f)
            assertTrue(d.at >= before && d.at - before < 0.5f)
            before = d.at
        }
        assertEquals(2f, d.at, 0.01f)
    }

    @Test fun `release picks the nearest tab and stays in range`() {
        val d = DropletMotion(1f)
        d.grab(1f, 3f); d.drag(1.4f, 3f)
        assertEquals(1, d.release(3f))
        d.grab(9f, 3f)
        repeat(120) { d.step(1f / 120f) }
        assertTrue("gives at the end but stays on the bar", d.at in 3f..3.2f)
        assertEquals(3, d.release(3f))
        d.settle()
        assertEquals(3f, d.at, 0f)
    }

    @Test fun `a slow tap picks the tab under the finger, not the one the droplet is still leaving`() {
        for (frames in 0..12) {
            val d = DropletMotion(0f)
            d.grab(3f, 3f)
            repeat(frames) { d.step(1f / 120f) }
            assertEquals("after $frames frames", 3, d.release(3f))
            d.settle()
            assertEquals(3f, d.at, 0f)
        }
    }

    @Test fun `long frames stay stable`() {
        val d = DropletMotion(0f)
        d.target = 4f
        repeat(300) { d.step(0.5f); assertTrue(d.at in -1f..6f && abs(d.stretch) < 1f) }
        assertEquals(4f, d.at, 0f)
    }

    @Test fun `tier follows the API level and falls back when asked`() {
        val a = Appearance(style = UiStyle.LIQUID_GLASS)
        fun tier(s: GlassSignals = GlassSignals(), look: Appearance = a, sdk: Int = 36) = resolveGlass(look, s, false, Color.White, sdk)
        assertEquals(GlassTier.LENS, tier().tier)
        assertEquals(GlassTier.BLUR, tier(sdk = 31).tier)
        assertEquals(GlassTier.TINT, tier(sdk = 29).tier)
        assertEquals(GlassTier.TINT, tier(GlassSignals(powerSave = true)).tier)
        assertTrue("still glass on battery saver", tier(GlassSignals(powerSave = true)).glass)
        assertEquals(GlassTier.OFF, tier(GlassSignals(highContrast = true)).tier)
        assertFalse(tier(look = a.copy(reduceTransparency = true)).glass)
        assertFalse(tier(look = a.copy(style = UiStyle.REACH)).glass)
    }

    @Test fun `oklch round-trips and keeps the hue`() {
        for (hue in listOf(10f, 95f, 180f, 285f, 350f)) {
            val (c, h) = oklchOf(oklch(0.7f, 0.08f, hue))
            assertEquals(0.08f, c, 0.004f)
            assertTrue("$hue vs $h", abs(((h - hue + 540f) % 360f) - 180f) < 3f)
        }
    }
}
