#include <metal_stdlib>
using namespace metal;

static inline float evaluateGeminiWave(float2 p, float u, float phase, float shift) {
    // Primary bold asymmetric sweeping wavefront orbiting cleanly across the full card
    float ang1 = u * 0.85 + 0.52 * sin(u * 0.62 + 0.7);
    float ca1 = cos(ang1);
    float sa1 = sin(ang1);
    float2 rp1 = float2(p.x * ca1 - p.y * sa1, p.x * sa1 + p.y * ca1);

    float bend1 = 0.22 * sin(rp1.x * 2.45 + u * 1.15 + phase * 0.5)
                + 0.09 * cos(rp1.x * 4.20 - u * 0.76);
    float sweep1 = 0.58 * sin(u * 1.02 + 0.35 * cos(u * 0.52));
    float d1 = rp1.y + bend1 - sweep1 + shift;
    float k1 = (d1 < 0.0) ? 16.0 : 3.3;
    float w1 = exp(-d1 * d1 * k1);

    // Delicate corner-kissing echo wave
    float ang2 = -u * 0.62 + 2.0 + 0.38 * cos(u * 0.48);
    float ca2 = cos(ang2);
    float sa2 = sin(ang2);
    float2 rp2 = float2(p.x * ca2 - p.y * sa2, p.x * sa2 + p.y * ca2);

    float bend2 = 0.16 * sin(rp2.x * 2.80 - u * 0.90);
    float sweep2 = 0.78 * cos(u * 0.86 + 1.40);
    float d2 = rp2.y + bend2 - sweep2 - shift * 0.85;
    float k2 = (d2 < 0.0) ? 15.0 : 5.5;
    float w2 = exp(-d2 * d2 * k2) * 0.32;

    return clamp(max(w1, w2) + min(w1, w2) * 0.20, 0.0, 1.0);
}

/// Gemini-inspired fluid luminous wave through a crisp 45-degree micro-halftone
/// dot matrix with optical RGB dispersion and soft rounded-rect perimeter vignette.
/// Zero loops, zero texture reads, premultiplied alpha output for SwiftUI `.colorEffect`.
[[ stitchable ]] half4 posterHalftoneWave(
    float2 position,
    half4 color,
    float time,
    float2 size,
    float isDarkMode,
    float phase,
    float cornerRadius
) {
    if (color.a <= 0.001h || size.x <= 1.0 || size.y <= 1.0) {
        return half4(0.0h);
    }

    float minDim = max(1.0, min(size.x, size.y));
    float2 halfSize = 0.5 * size;

    // Soft velvety rounded-rect SDF perimeter vignette (feathers card edge cleanly like Gemini)
    float vignetteWidth = clamp(minDim * 0.095, 9.0, 15.0);
    float effectiveRadius = clamp(max(cornerRadius, 0.0) + vignetteWidth * 0.35, 0.0, min(halfSize.x, halfSize.y));
    float2 boxHalf = halfSize - float2(effectiveRadius);
    float2 dVec = abs(position - halfSize) - boxHalf;
    float sdf = length(max(dVec, 0.0)) + min(max(dVec.x, dVec.y), 0.0) - effectiveRadius;
    if (sdf >= 0.0) {
        return half4(0.0h);
    }
    float cardVignette = smoothstep(0.0, vignetteWidth, -sdf);
    cardVignette *= (0.45 + 0.55 * cardVignette);

    // Ultra-fine crisp 45-degree diamond micro-halftone matrix
    float pitch = clamp(minDim * 0.021, 2.35, 3.10);
    constexpr float invSqrt2 = 0.70710678;
    float2 rotPos = float2(
        (position.x - position.y) * invSqrt2,
        (position.x + position.y) * invSqrt2
    );
    float2 gridCoord = rotPos / pitch;
    float2 cellIdx = floor(gridCoord);
    float2 cellLocal = fract(gridCoord) - 0.5;
    float distToCenter = length(cellLocal);

    // Sample wave energy at quantized dot center for uniform pin-sharp circular dots
    float2 cellRotCenter = (cellIdx + 0.5) * pitch;
    float2 cellPos = float2(
        (cellRotCenter.x + cellRotCenter.y) * invSqrt2,
        (cellRotCenter.y - cellRotCenter.x) * invSqrt2
    );
    float2 p = (cellPos - halfSize) / minDim;

    // Lively, fluid ~4-second full-card sweep cadence
    float u = time * 1.55 + phase;

    // Optical RGB chromatic dispersion along the steep wavefront normal
    float eR = evaluateGeminiWave(p, u, phase, -0.062);
    float eG = evaluateGeminiWave(p, u, phase,  0.000);
    float eB = evaluateGeminiWave(p, u, phase, +0.062);
    float energy = (eR + eG + eB) * 0.333333;

    // Micro-dots bloom cleanly inside the wave and vanish completely in the calm charcoal zone
    float dotPresence = smoothstep(0.06, 0.20, energy);
    float shapedEnergy = pow(max(energy, 0.0001), 0.78);
    float radius = mix(0.06, 0.36, shapedEnergy) * dotPresence;
    float aa = clamp(0.24 / pitch, 0.06, 0.09);
    float dotMask = (1.0 - smoothstep(radius - aa, radius + aa, distToCenter)) * dotPresence;

    // Amplify optical dispersion chroma (cool cyan/indigo front vs warm rose/peach edge)
    // over a clean silver-pearl core — zero garish rainbow or yellow-green cast
    float chromaBoost = 1.65;
    float3 dispersed = clamp(
        float3(energy) + (float3(eR, eG, eB) - float3(energy)) * chromaBoost,
        0.0,
        1.0
    );

    float cellPhase = fract(sin(dot(cellIdx, float2(12.9898, 78.233))) * 43758.5453);
    float hueArg = (p.x * 0.45 - p.y * 0.35) + u * 0.12 + cellPhase * 0.05;
    float3 pearlTint = float3(
        0.86 + 0.14 * cos(6.2831853 * (hueArg + 0.00)),
        0.86 + 0.14 * cos(6.2831853 * (hueArg + 0.28)),
        0.90 + 0.10 * cos(6.2831853 * (hueArg + 0.58))
    );
    float microSparkle = 0.94 + 0.06 * sin(u * 2.2 + cellPhase * 6.2831853);
    float3 dotLight = dispersed * pearlTint * microSparkle;

    float darkMix = clamp(isDarkMode, 0.0, 1.0);

    // Dark Mode: clearly visible velvety matte charcoal card + soft low aura + crisp luminous micro-dots
    float3 darkBase = float3(0.114, 0.116, 0.124);
    float3 darkGlow = (0.036 * energy * energy) * (float3(0.90) + 0.25 * dotLight);
    float3 darkColor = clamp(darkBase + darkGlow + dotLight * (0.58 * dotMask), 0.0, 1.0);

    // Light Mode: refined architectural stone card + airy sheen + crisp graphite/iridescent micro-dots
    float3 lightBase = float3(0.885, 0.892, 0.908);
    float3 lightSheen = float3(0.055, 0.060, 0.072) * (energy * energy);
    float3 lightDotInk = mix(float3(0.42, 0.46, 0.55), dispersed * 0.68, 0.35);
    float3 lightColor = clamp(
        mix(lightBase + lightSheen, lightDotInk, clamp(energy * dotMask * 0.46, 0.0, 0.50)),
        0.0,
        1.0
    );

    half3 finalRgb = half3(mix(lightColor, darkColor, darkMix));
    half outAlpha = color.a * half(cardVignette);
    return half4(finalRgb * outAlpha, outAlpha);
}
