package com.droiddock.app.ui.theme.glass

import android.graphics.RuntimeShader
import androidx.annotation.RequiresApi

/*
 * The optics of a floating glass bar, as AGSL (Android 13+).
 *
 * The bar and the droplet inside it are ONE program over the blurred page. It works out how far a pixel is from the
 * outline and does everything from that number: bends what is behind the glass near the edge (the lens), tints it,
 * lights the rim, shades the side away from the light. Because the droplet is part of the same program there is no
 * second rendering mode: held, flying or resting, it is the same glass with different numbers.
 *
 * All lengths are pixels. `float` is used throughout: half precision cannot hold screen coordinates.
 */

internal const val GLASS_LIB = """
const float2 LIGHT = float2(-0.42, -0.907);

float box(float2 p, float2 b, float r) {
    float2 q = abs(p) - b + r;
    return length(max(q, float2(0.0))) + min(max(q.x, q.y), 0.0) - r;
}

float2 boxNormal(float2 p, float2 b, float r) {
    float2 q = abs(p) - b + r;
    float2 s = float2(p.x < 0.0 ? -1.0 : 1.0, p.y < 0.0 ? -1.0 : 1.0);
    if (q.x > 0.0 && q.y > 0.0) return s * normalize(q);
    return q.x > q.y ? float2(s.x, 0.0) : float2(0.0, s.y);
}

float soft(float x) {
    float s = clamp(0.5 - 0.5 * x, 0.0, 1.0);
    return s * s * (3.0 - 2.0 * s);
}

float lensDepth(float t) { return 1.0 - sqrt(max(1.0 - t * t, 0.0)); }

float luma(float3 c) { return dot(c, float3(0.2126, 0.7152, 0.0722)); }

float3 glassBody(float3 c, float4 tint, float adapt, float sat, float dark) {
    float l = luma(c);
    c = clamp(mix(float3(l), c, sat), 0.0, 1.0);
    float w = mix((1.0 - l) * (1.0 - l), l * l, dark);
    return mix(c, tint.rgb, clamp(tint.a + adapt * w, 0.0, 1.0));
}

float rimLine(float d, float w) { return clamp(1.0 - abs(d + 0.5 * w) / (0.5 * w), 0.0, 1.0); }

float rimLight(float2 n) {
    float f = dot(n, LIGHT);
    return 0.26 + 0.74 * max(f, 0.0) + 0.30 * max(-f, 0.0);
}

float3 glassEdge(float3 c, float d, float t, float2 n, float rim, float rimW, float dark) {
    float f = dot(n, LIGHT);
    float sink = t * t * max(-f, 0.0) * mix(0.10, 0.22, dark);
    float glow = t * t * t * (0.10 + 0.26 * max(f, 0.0) + 0.08 * max(-f, 0.0));
    c *= 1.0 - sink;
    return mix(c, float3(1.0), clamp((glow + rimLine(d, rimW) * rimLight(n)) * rim, 0.0, 1.0));
}
"""

private const val SHADOW = """
uniform float4 geo;
uniform float radius;
uniform float2 look;
uniform float3 color;
$GLASS_LIB
half4 main(float2 p) {
    float a = look.x * soft(box(p - geo.xy, geo.zw, radius) / look.y);
    return half4(half3(color * a), half(a));
}
"""

private const val BAR = """
uniform shader content;
uniform float4 bar;
uniform float barR;
uniform float4 drop;
uniform float dropR;
uniform float3 dropLook;
uniform float melt;
uniform float4 optics;
uniform float2 dropOptics;
uniform float dispersion;
uniform float rimW;
uniform float4 tint;
uniform float adapt;
uniform float dark;
$GLASS_LIB
float field(float2 p) {
    float a = box(p - bar.xy, bar.zw, barR);
    if (melt <= 0.0) return a;
    float b = box(p - drop.xy, drop.zw, dropR);
    float h = max(melt - abs(a - b), 0.0) / melt;
    return min(a, b) - h * h * melt * 0.25;
}
half4 main(float2 p) {
    float d = field(p);
    float cover = clamp(0.5 - d, 0.0, 1.0);
    if (cover <= 0.0) return half4(0.0);
    float t = clamp(1.0 + d / optics.x, 0.0, 1.0);
    float2 n = float2(0.0);
    float2 shift = float2(0.0);
    if (t > 0.0) {
        n = float2(field(p + float2(1.0, 0.0)) - field(p - float2(1.0, 0.0)),
                   field(p + float2(0.0, 1.0)) - field(p - float2(0.0, 1.0)));
        n = n / max(length(n), 0.0001);
        shift = n * optics.y * lensDepth(t);
    }
    float2 dc = p - drop.xy;
    float dd = box(dc, drop.zw, dropR);
    float inDrop = clamp(0.5 - dd, 0.0, 1.0) * dropLook.x;
    float dt = clamp(1.0 + dd / dropOptics.x, 0.0, 1.0);
    float2 dn = float2(0.0);
    if (inDrop > 0.0 && dt > 0.0) {
        dn = boxNormal(dc, drop.zw, dropR);
        shift += dn * dropOptics.y * lensDepth(dt) * inDrop;
    }
    float3 col = float3(content.eval(p - shift).rgb);
    if (dispersion > 0.0 && (t > 0.0 || inDrop > 0.0)) {
        col.r = float(content.eval(p - shift * (1.0 + dispersion)).r);
        col.b = float(content.eval(p - shift * (1.0 - dispersion)).b);
    }
    col = glassBody(col, tint, adapt, optics.w, dark);
    float halo = soft((box(dc - float2(0.0, rimW * 2.0), drop.zw, dropR)) / (rimW * 9.0)) * dropLook.x * (1.0 - inDrop);
    col *= 1.0 - halo * mix(0.10, 0.26, dark);
    col = mix(col, float3(1.0), inDrop * dropLook.y);
    if (inDrop > 0.0) {
        float3 lit = glassEdge(col, dd, dt, dn, optics.z * dropLook.z, rimW, dark);
        col = mix(col, lit, inDrop);
    }
    col = glassEdge(col, d, t, n, optics.z, rimW, dark);
    return half4(half3(col * cover), half(cover));
}
"""

/**
 * The compiled programs, one instance each for the whole app. Compiling AGSL costs a millisecond or more, so a program
 * per surface would be paid for on every tab change. Sharing is safe: a draw call (and a RenderEffect) snapshots the
 * uniforms at the moment it is recorded, and everything here runs on the main thread.
 */
@RequiresApi(33)
internal object GlassShaders {
    val bar: RuntimeShader by lazy(LazyThreadSafetyMode.NONE) { RuntimeShader(BAR) }
    val shadow: RuntimeShader by lazy(LazyThreadSafetyMode.NONE) { RuntimeShader(SHADOW) }
}
