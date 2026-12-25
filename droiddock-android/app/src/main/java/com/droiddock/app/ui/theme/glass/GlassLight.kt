package com.droiddock.app.ui.theme.glass

import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import kotlin.math.abs
import kotlin.math.cos
import kotlin.math.sin

/**
 * Where the light that glass reflects comes from, in degrees: 90 = straight above, 0 = from the start side. Above and a
 * little to the start side, so a top edge carries the highlight and the far corner a weaker counter-reflection. The
 * same direction is LIGHT in GlassShaders.kt.
 *
 * It is fixed. It used to follow the phone's tilt, which repainted every live edge up to 16 times a second for as long
 * as the phone was in a moving hand.
 */
internal const val GLASS_LIGHT_DEG = 65f

/**
 * The line across a surface along which light travels, for a gradient that is brightest where the light lands (first)
 * and has its counter-reflection on the far side (second).
 */
internal fun lightAxis(size: Size, angleDeg: Float = GLASS_LIGHT_DEG): Pair<Offset, Offset> {
    val rad = Math.toRadians(angleDeg.toDouble())
    val dx = cos(rad).toFloat()
    val dy = sin(rad).toFloat()
    val cx = size.width / 2f
    val cy = size.height / 2f
    // Half-extent of the box along the direction, so the gradient spans exactly corner to corner.
    val half = abs(dx) * cx + abs(dy) * cy
    return Offset(cx - dx * half, cy - dy * half) to Offset(cx + dx * half, cy + dy * half)
}
