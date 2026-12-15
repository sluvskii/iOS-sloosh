#include <metal_stdlib>
using namespace metal;

static inline float posterWaveRidge(float2 p, float t, float phase, float angleOffset, float freqScale) {
    float angle = t * 0.42 + angleOffset + 0.34 * sin(t * 0.29 + phase * 0.5);
    float ca = cos(angle);
    float sa = sin(angle);
    float2 rp = float2(p.x * ca - p.y * sa, p.x * sa + p.y * ca);

    // Organic fluid S-curve ribbon undulation
    float warp = 0.28 * sin(rp.x * (2.35 * freqScale) + t * 0.92 + phase)
               + 0.13 * cos(rp.x * (4.10 * freqScale) - t * 0.54 + phase * 1.3)
               + 0.08 * sin(rp.y * 2.10 + t * 0.62);
    float drift = 0.24 * sin(t * 0.76 + phase * 0.85 + angleOffset);
    return rp.y + warp - drift;
}

static inline float evaluateWaveEnergy(float2 p, float t, float phase, float edgeFade, float shift) {
    float d1 = posterWaveRidge(p, t, phase, 0.45, 1.0) + shift;
    float w1 = exp(-d1 * d1 * 5.0);

    float d2 = posterWaveRidge(p, t * 0.82, phase + 2.1, 2.05, 0.85) - shift * 0.7;
    float w2 = exp(-d2 * d2 * 4.4) * 0.44;

    float combined = max(w1, w2) + min(w1, w2) * 0.35;
    return clamp(combined * (0.22 + 0.78 * edgeFade), 0.0, 1.0);
}

/// Gemini-inspired organic luminous wave rendered through a crisp 45-degree micro halftone
/// dot matrix with subtle optical prismatic RGB dispersion along wave boundaries.
/// Zero loops, zero texture reads, premultiplied alpha output for SwiftUI `.colorEffect`.
[[ stitchable ]] half4 posterHalftoneWave(
    float2 position,
    half4 color,
    float time,
    float2 size,
    float isDarkMode,
    float phase
) {
    if (color.a <= 0.001h || size.x <= 1.0 || size.y <= 1.0) {
        return half4(0.0h);
    }

    float minDim = max(1.0, min(size.x, size.y));
    // Adaptive fine halftone pitch in logical points (3.6..4.8 pt => crisp 11..14px @3x, zero Moire)
    float pitch = clamp(minDim * 0.032, 3.6, 4.8);

    // 45-degree rotated diamond dot lattice
    constexpr float invSqrt2 = 0.70710678;
    float2 rotPos = float2(
        (position.x - position.y) * invSqrt2,
        (position.x + position.y) * invSqrt2
    );
    float2 gridCoord = rotPos / pitch;
    float2 cellIdx = floor(gridCoord);
    float2 cellLocal = fract(gridCoord) - 0.5;
    float distToCenter = length(cellLocal);

    // Reconstruct the dot center in card coordinates so every micro-dot has clean uniform illumination
    float2 cellRotCenter = (cellIdx + 0.5) * pitch;
    float2 cellPos = float2(
        (cellRotCenter.x + cellRotCenter.y) * invSqrt2,
        (cellRotCenter.y - cellRotCenter.x) * invSqrt2
    );

    float2 p = (cellPos - 0.5 * size) / minDim;
    float2 uv = clamp(cellPos / size, 0.0, 1.0);
    float edgeDist = min(min(uv.x, 1.0 - uv.x), min(uv.y, 1.0 - uv.y));
    float edgeFade = smoothstep(0.0, 0.13, edgeDist);

    float t = time * 0.74;

    // Physical-style optical chromatic dispersion across the wave normal (R, G, B slightly offset)
    float eR = evaluateWaveEnergy(p, t, phase, edgeFade, -0.044);
    float eG = evaluateWaveEnergy(p, t, phase, edgeFade,  0.000);
    float eB = evaluateWaveEnergy(p, t, phase, edgeFade, +0.044);
    float energy = (eR + eG + eB) * 0.333333;

    // Halftone radius blooms cleanly inside the wave and shrinks into calm stillness outside.
    // Guard pow() base > 0 to avoid fast-math NaN on Apple GPUs when energy == 0.
    float shapedEnergy = pow(max(energy, 0.0001), 0.80);
    float radius = mix(0.08, 0.40, shapedEnergy);
    float aa = clamp(0.32 / pitch, 0.065, 0.095);
    float dotMask = 1.0 - smoothstep(radius - aa, radius + aa, distToCenter);

    // Subtle pearlescent micro-prism iridescence (understated silver-white core, delicate spectral fringes)
    float cellPhase = fract(sin(dot(cellIdx, float2(12.9898, 78.233))) * 43758.5453);
    float hueArg = (p.x * 0.48 - p.y * 0.36) + t * 0.11 + cellPhase * 0.08;
    float3 prism = 0.58 + 0.42 * cos(6.2831853 * (hueArg + float3(0.00, 0.33, 0.67)));

    // Combine dispersion + subtle prism while preserving a luminous neutral core at wave peak
    float3 rawChannel = float3(eR, eG, eB);
    float corePurity = smoothstep(0.55, 0.95, energy);
    float3 spectralTint = mix(mix(float3(1.0), prism, 0.36), float3(1.0), corePurity * 0.62);
    float3 dotLight = rawChannel * spectralTint;

    // Delicate per-dot crystalline micro-shimmer
    float microSparkle = 0.92 + 0.08 * sin(t * 2.1 + cellPhase * 6.2831853);
    dotLight *= microSparkle;

    float darkMix = clamp(isDarkMode, 0.0, 1.0);

    // Dark Mode: obsidian matte surface + soft volumetric under-glow + silver/iridescent micro-dots
    float3 darkBase = float3(0.082, 0.085, 0.094);
    float3 darkGlow = float3(0.068, 0.074, 0.088) * (energy * energy);
    float3 darkDots = dotLight * (0.64 * dotMask);
    float3 darkColor = clamp(darkBase + darkGlow + darkDots, 0.0, 1.0);

    // Light Mode: soft architectural stone surface + airy pearlescent sheen + graphite-iridescent micro-dots
    float3 lightBase = float3(0.906, 0.912, 0.925);
    float3 lightSheen = float3(0.055, 0.060, 0.072) * (energy * energy);
    float3 lightDotTint = mix(float3(0.50, 0.54, 0.62), prism * 0.72, 0.32);
    float3 lightColor = clamp(
        mix(lightBase + lightSheen, lightDotTint, clamp(energy * dotMask * 0.44, 0.0, 0.48)),
        0.0,
        1.0
    );

    half3 finalRgb = half3(mix(lightColor, darkColor, darkMix));
    half alpha = color.a;
    return half4(finalRgb * alpha, alpha);
}
