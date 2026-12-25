package com.droiddock.app.ui.theme.glass

import android.graphics.Paint
import android.graphics.RuntimeShader
import androidx.annotation.RequiresApi
import androidx.compose.ui.geometry.RoundRect
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.drawscope.DrawScope
import androidx.compose.ui.graphics.drawscope.drawIntoCanvas
import androidx.compose.ui.graphics.nativeCanvas
import androidx.compose.ui.unit.Dp

/*
 * Glass that does not sample what is behind it (cards, buttons, chips, wells), as ONE translucent quad: the body, the
 * light gathered inside the edge, the lit rim and the shade on the far side all come from the distance to the outline,
 * the same optics as the bars. It replaces a gradient fill and five gradient strokes per surface. Translucent, so it
 * needs to know nothing about the page and a scroll never redraws it.
 */

private const val SLAB = """
uniform float4 geo;
uniform float radius;
uniform float4 top;
uniform float4 bottom;
uniform float band;
uniform float rim;
uniform float rimW;
uniform float dark;
$GLASS_LIB
half4 main(float2 p) {
    float2 c = p - geo.xy;
    float d = box(c, geo.zw, radius);
    float cover = clamp(0.5 - d, 0.0, 1.0);
    if (cover <= 0.0) return half4(0.0);
    float4 fill = mix(top, bottom, clamp(0.5 + 0.5 * c.y / geo.w, 0.0, 1.0));
    float a = fill.a;
    float3 pm = fill.rgb * a;
    float t = clamp(1.0 + d / band, 0.0, 1.0);
    if (t > 0.0) {
        float2 n = boxNormal(c, geo.zw, min(radius * 1.35, min(geo.z, geo.w)));
        float f = dot(n, LIGHT);
        float sink = max(-f, 0.0);
        float ink = clamp(t * t * sink * mix(0.055, 0.16, dark) + (1.0 - dark) * rimLine(d, rimW) * (0.05 + 0.09 * sink), 0.0, 1.0);
        ink *= min(rim * 1.4, 1.0);
        pm = pm * (1.0 - ink) + float3(0.09, 0.09, 0.20) * (1.0 - dark) * ink;
        a = a + ink * (1.0 - a);
        float lit = t * t * t * (0.06 + 0.30 * max(f, 0.0) + 0.12 * sink) + rimLine(d + rimW * 0.7 * (1.0 - dark), rimW) * rimLight(n);
        lit = clamp(lit * rim, 0.0, 1.0);
        pm = pm * (1.0 - lit) + float3(lit);
        a = a + lit * (1.0 - a);
    }
    return half4(half3(pm * cover), half(a * cover));
}
"""

/** A drop shadow with the shape cut out of it, so it never stains the translucent surface that casts it. */
private const val CAST = """
uniform float4 geo;
uniform float radius;
uniform float4 look;
uniform float3 color;
$GLASS_LIB
half4 main(float2 p) {
    float2 c = p - geo.xy;
    float outside = clamp(0.5 + box(c, geo.zw, radius), 0.0, 1.0);
    if (outside <= 0.0) return half4(0.0);
    float a = look.x * soft(box(c - float2(0.0, look.z), geo.zw - look.w, radius) / look.y) * outside;
    return half4(half3(color * a), half(a));
}
"""

@RequiresApi(33)
internal object GlassSlab {
    private val slab: RuntimeShader by lazy(LazyThreadSafetyMode.NONE) { RuntimeShader(SLAB) }
    private val cast: RuntimeShader by lazy(LazyThreadSafetyMode.NONE) { RuntimeShader(CAST) }

    private fun RuntimeShader.color(name: String, c: Color) = setFloatUniform(name, c.red, c.green, c.blue, c.alpha)

    fun DrawScope.drawGlassSlab(paint: Paint, rr: RoundRect, top: Color, bottom: Color, band: Dp, rim: Float, rimWidth: Dp, dark: Boolean) {
        with(slab) {
            setFloatUniform("geo", (rr.left + rr.right) / 2, (rr.top + rr.bottom) / 2, rr.width / 2, rr.height / 2)
            setFloatUniform("radius", rr.topLeftCornerRadius.x.coerceAtMost(minOf(rr.width, rr.height) / 2))
            color("top", top)
            color("bottom", bottom)
            setFloatUniform("band", band.toPx().coerceAtMost(minOf(rr.width, rr.height) / 3).coerceAtLeast(1f))
            setFloatUniform("rim", rim.coerceIn(0f, 1f))
            setFloatUniform("rimW", rimWidth.toPx().coerceAtLeast(1f))
            setFloatUniform("dark", if (dark) 1f else 0f)
        }
        paint.shader = slab
        drawIntoCanvas { it.nativeCanvas.drawRect(rr.left, rr.top, rr.right, rr.bottom, paint) }
    }

    fun DrawScope.drawGlassCast(paint: Paint, rr: RoundRect, color: Color, blur: Dp, drop: Dp, inset: Dp) {
        val b = blur.toPx()
        val dy = drop.toPx()
        with(cast) {
            setFloatUniform("geo", (rr.left + rr.right) / 2, (rr.top + rr.bottom) / 2, rr.width / 2, rr.height / 2)
            setFloatUniform("radius", rr.topLeftCornerRadius.x.coerceAtMost(minOf(rr.width, rr.height) / 2))
            setFloatUniform("look", color.alpha, b, dy, inset.toPx())
            setFloatUniform("color", color.red, color.green, color.blue)
        }
        paint.shader = cast
        drawIntoCanvas { it.nativeCanvas.drawRect(rr.left - b, rr.top - b + dy, rr.right + b, rr.bottom + b + dy, paint) }
    }
}
