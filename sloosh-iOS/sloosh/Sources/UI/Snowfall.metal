#include <metal_stdlib>
using namespace metal;

static inline float4 snowHash42(float2 p) {
    float4 p4 = fract(float4(p.xyxy) * float4(0.1031, 0.1030, 0.0973, 0.1099));
    p4 += dot(p4, p4.wzxy + 33.33);
    return fract((p4.xxyz + p4.yzzw) * p4.zywx);
}

static inline float snowSegmentDistanceSquared(float2 p, float2 a, float2 b) {
    float2 ab = b - a;
    float2 ap = p - a;
    float2 nearest = ap - ab * clamp(dot(ap, ab) / dot(ab, ab), 0.0, 1.0);
    return dot(nearest, nearest);
}

// Rotate once, then fold all six arms into one 30-degree sector. The stem
// and its two mirrored branches form an actual six-fold dendritic crystal
// silhouette. Only pixels close enough to a flake execute this helper.
static inline float snowCrystalInk(float2 delta, float radius, float angle, float detail) {
    float sn = sin(angle);
    float cs = cos(angle);
    float2 q = abs(float2(cs * delta.x - sn * delta.y, sn * delta.x + cs * delta.y));
    float2 arm;
    if (q.x > q.y * 0.577350269) {
        arm = float2(abs(q.x * 0.5 - q.y * 0.866025404),
                     q.x * 0.866025404 + q.y * 0.5);
    } else {
        arm = q;
    }

    float d2 = snowSegmentDistanceSquared(arm, float2(0.0), float2(0.0, radius));
    d2 = min(d2, snowSegmentDistanceSquared(
        arm, float2(0.0, radius * 0.43), float2(radius * 0.29, radius * 0.70)));
    if (detail > 0.5) {
        d2 = min(d2, snowSegmentDistanceSquared(
            arm, float2(0.0, radius * 0.69), float2(radius * 0.18, radius * 0.88)));
    }

    // Point-space stroke and coverage: sharply defined arms even at small
    // sizes, with a subpoint antialiased edge instead of a bokeh halo.
    float stroke = clamp(radius * 0.075, 0.36, 0.74);
    float edge = 0.24;
    return 1.0 - smoothstep(max(0.0, stroke - edge), stroke + edge, sqrt(d2));
}

static inline float snowLayer(
    float2 position,
    float time,
    float2 scrollOffset,
    float parallax,
    float cellSize,
    float fallSpeed,
    float windSpeed,
    float swayAmplitude,
    float densityThreshold,
    float minRadius,
    float maxRadius,
    float detail,
    float layerAlpha,
    float layerSeed
) {
    float2 p = (position - scrollOffset * parallax) / cellSize;
    p.y -= time * fallSpeed / cellSize;
    p.x -= time * windSpeed / cellSize;
    float2 cell = floor(p);
    float4 h = snowHash42(cell + float2(layerSeed * 19.37, layerSeed * 41.13));
    if (h.w > densityThreshold) { return 0.0; }

    // Centers remain well inside their cells; the largest arm plus its
    // coverage fits even at maximum sway. No neighbor sampling is needed.
    float swayPhase = h.z * 6.2831853;
    float centerX = 0.5 + (h.x - 0.5) * 0.32
        + sin(time * (0.32 + h.y * 0.25) + swayPhase) * swayAmplitude;
    float centerY = 0.5 + (h.y - 0.5) * 0.36;
    float2 delta = (fract(p) - float2(centerX, centerY)) * cellSize;
    float radius = mix(minRadius, maxRadius, h.z);
    float coverageRadius = radius + 1.0;
    if (dot(delta, delta) > coverageRadius * coverageRadius) { return 0.0; }

    // Slow independent tumbling, rather than synchronized spinning.
    float direction = h.x < 0.5 ? -1.0 : 1.0;
    float angle = swayPhase + time * direction * (0.055 + h.y * 0.10)
        + sin(time * 0.42 + swayPhase) * 0.17;
    float ink = snowCrystalInk(delta, radius, angle, detail);
    float shimmer = 0.92 + 0.08 * sin(time * (0.65 + h.x * 0.4) + swayPhase);
    return ink * shimmer * mix(0.72, 1.0, h.x) * layerAlpha;
}

[[ stitchable ]] half4 winterSnowfall(
    float2 position,
    half4 color,
    float time,
    float2 size,
    float isDarkMode,
    float intensity,
    float2 scrollOffset
) {
    float clampedIntensity = clamp(intensity, 0.0, 1.0);
    if (clampedIntensity <= 0.001 || size.x <= 1.0 || size.y <= 1.0) {
        return half4(0.0h);
    }

    // Screen-point geometry preserves crisp crystal sizes across devices.
    float ny = clamp(position.y / size.y, 0.0, 1.0);
    float topSoftEntry = smoothstep(0.0, 0.035, ny);
    float verticalFade = mix(1.0, 0.26, smoothstep(0.42, 0.96, ny));
    float atmosphericMask = topSoftEntry * verticalFade;

    // Three sparse depth bands with a constant three-cell sampling budget.
    // Even the distant particles have branches, never a blurred dot.
    float acc = snowLayer(position, time, scrollOffset, 0.28,
                         37.0, 13.0, 2.2, 0.09, 0.15,
                         3.2, 4.7, 0.0, 0.42, 1.0);
    acc += snowLayer(position, time, scrollOffset, 0.56,
                     64.0, 23.0, 3.5, 0.11, 0.32,
                     5.2, 7.3, 1.0, 0.68, 2.7);
    acc += snowLayer(position, time, scrollOffset, 0.88,
                     101.0, 34.0, 5.3, 0.12, 0.28,
                     7.6, 11.0, 1.0, 0.86, 5.3);

    float rawAlpha = clamp(acc * atmosphericMask * clampedIntensity, 0.0, 1.0);
    half3 darkTint = half3(0.95h, 0.98h, 1.0h);
    half3 lightTint = half3(0.44h, 0.56h, 0.72h);
    half darkMix = half(clamp(isDarkMode, 0.0, 1.0));
    half3 tint = mix(lightTint, darkTint, darkMix);
    half maxAlpha = mix(0.48h, 0.78h, darkMix);
    half alpha = clamp(half(rawAlpha) * maxAlpha, 0.0h, maxAlpha);

    // Premultiplied alpha output required by SwiftUI .colorEffect.
    return half4(tint * alpha, alpha);
}
