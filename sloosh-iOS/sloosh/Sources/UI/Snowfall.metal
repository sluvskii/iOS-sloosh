#include <metal_stdlib>
using namespace metal;

static inline float4 snowHash42(float2 p) {
    float4 p4 = fract(float4(p.xyxy) * float4(0.1031, 0.1030, 0.0973, 0.1099));
    p4 += dot(p4, p4.wzxy + 33.33);
    return fract((p4.xxyz + p4.yzzw) * p4.zywx);
}

static inline float snowLayer(
    float2 uv,
    float time,
    float gridScale,
    float fallSpeed,
    float windSpeed,
    float swayAmplitude,
    float densityThreshold,
    float minRadius,
    float maxRadius,
    float softness,
    float layerAlpha,
    float layerSeed
) {
    float2 p = uv * gridScale;
    // Continuous downward fall + gentle diagonal breeze
    p.y -= time * fallSpeed;
    p.x -= time * windSpeed + sin(time * 0.28 + layerSeed) * 0.18;

    float2 cell = floor(p);
    float2 local = fract(p);

    float4 h = snowHash42(cell + float2(layerSeed * 19.37, layerSeed * 41.13));
    if (h.w > densityThreshold) {
        return 0.0;
    }

    // Keep flake centers well inside [0.18, 0.82] so bokeh discs never clip cell edges
    float swayFreq = 0.75 + h.y * 0.95;
    float swayPhase = h.z * 6.2831853 + cell.y * 0.55;
    float centerX = 0.5 + (h.x - 0.5) * 0.34 + sin(time * swayFreq + swayPhase) * swayAmplitude;
    float centerY = 0.5 + (h.y - 0.5) * 0.42;

    float dist = length(local - float2(centerX, centerY));
    float radius = mix(minRadius, maxRadius, h.z);

    // Cinema bokeh halo + delicate frost core
    float halo = smoothstep(radius, radius * softness, dist);
    float core = smoothstep(radius * 0.46, 0.0, dist);
    float flake = halo * 0.62 + core * 0.38;

    // Gentle organic shimmer
    float twinkle = 0.80 + 0.20 * sin(time * (1.1 + h.x * 1.4) + h.y * 12.56637);
    float perFlakeAlpha = mix(0.55, 1.0, h.x);

    return flake * twinkle * perFlakeAlpha * layerAlpha;
}

[[ stitchable ]] half4 winterSnowfall(
    float2 position,
    half4 color,
    float time,
    float2 size,
    float isDarkMode,
    float intensity
) {
    float clampedIntensity = clamp(intensity, 0.0, 1.0);
    if (clampedIntensity <= 0.001 || size.x <= 1.0 || size.y <= 1.0) {
        return half4(0.0h);
    }

    // Aspect-preserving coordinates so every snowflake is a crisp circle
    float minDim = max(1.0, min(size.x, size.y));
    float2 uv = position / minDim;

    // Subtle atmospheric vertical mask: airy near top/header, whisper-quiet at bottom bar
    float ny = clamp(position.y / size.y, 0.0, 1.0);
    float topSoftEntry = smoothstep(0.0, 0.035, ny);
    float verticalFade = mix(1.0, 0.22, smoothstep(0.42, 0.96, ny));
    float atmosphericMask = topSoftEntry * verticalFade;

    float acc = 0.0;

    // Layer 0: Distant fine winter dust
    acc += snowLayer(
        uv, time,
        15.0,   // gridScale
        0.42,   // fallSpeed
        0.06,   // windSpeed
        0.10,   // swayAmplitude
        0.42,   // density
        0.042,  // minRadius
        0.072,  // maxRadius
        0.25,   // softness
        0.28,   // layerAlpha
        1.0
    );

    // Layer 1: Mid-far gentle snowflakes
    acc += snowLayer(
        uv, time,
        10.5,
        0.58,
        0.10,
        0.12,
        0.38,
        0.052,
        0.092,
        0.22,
        0.42,
        2.7
    );

    // Layer 2: Mid-near crisp snowflakes
    acc += snowLayer(
        uv, time,
        7.0,
        0.78,
        0.14,
        0.13,
        0.30,
        0.060,
        0.105,
        0.18,
        0.56,
        5.3
    );

    // Layer 3: Foreground soft out-of-focus bokeh flakes
    acc += snowLayer(
        uv, time,
        4.4,
        1.02,
        0.19,
        0.13,
        0.18,
        0.088,
        0.145,
        0.06,
        0.28,
        9.1
    );

    float rawAlpha = clamp(acc * atmosphericMask * clampedIntensity, 0.0, 1.0);

    // Adapt tint & visibility for Dark Mode (ice-white) vs Light Mode (delicate cool frost)
    half3 darkTint = half3(0.93h, 0.97h, 1.0h);
    half3 lightTint = half3(0.56h, 0.67h, 0.82h);
    half darkMix = half(clamp(isDarkMode, 0.0, 1.0));
    half3 tint = mix(lightTint, darkTint, darkMix);

    half maxAlpha = mix(0.42h, 0.74h, darkMix);
    half alpha = clamp(half(rawAlpha) * maxAlpha, 0.0h, maxAlpha);

    // Premultiplied alpha output required by SwiftUI .colorEffect
    return half4(tint * alpha, alpha);
}
