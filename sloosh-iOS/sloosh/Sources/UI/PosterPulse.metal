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

static inline float roundedBoxSDF(float2 position, float2 halfSize, float radius) {
    float r = clamp(max(radius, 0.0), 0.0, min(halfSize.x, halfSize.y));
    float2 boxHalf = halfSize - float2(r);
    float2 dVec = abs(position - halfSize) - boxHalf;
    return length(max(dVec, 0.0)) + min(max(dVec.x, dVec.y), 0.0) - r;
}

/// Shared halftone surface for full posters and individual skeleton shapes.
static inline float4 shadeGeminiHalftoneSurface(
    float2 position,
    float2 halfSize,
    float refScale,
    float time,
    float isDarkMode,
    float phase,
    float fillOpacity,
    float rim
) {
    float pitch = clamp(refScale * 0.021, 2.35, 2.85);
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
    float2 p = (cellPos - halfSize) / refScale;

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
    // over a clean silver-pearl core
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

    // Composite the tint and dots independently so glass keeps its underlying hue.
    // Backdrops pass zero fill and therefore remain clear between dots.
    float3 tint = mix(float3(0.10, 0.15, 0.24), float3(0.91, 0.95, 1.0), darkMix);
    float baseAlpha = fillOpacity + rim * (1.0 - fillOpacity);
    float3 ink = float3(0.20, 0.25, 0.36) + 0.24 * (pearlTint - 0.85)
               + 0.42 * (dispersed - float3(energy));
    float3 pearl = 0.22 * pearlTint + 0.78 * dotLight;
    float3 pigment = clamp(mix(ink, pearl, darkMix), 0.0, 1.0);
    float dotAlpha = dotMask * shapedEnergy * mix(0.74, 0.82, darkMix);

    // A soft opposite-tone fringe keeps the crest legible over mixed luminance.
    float fringe = (1.0 - smoothstep(radius, radius + 0.17, distToCenter))
                 * dotPresence * energy * (1.0 - dotMask) * 0.25;
    float3 under = (1.0 - tint) * fringe + tint * baseAlpha * (1.0 - fringe);
    float underAlpha = fringe + baseAlpha * (1.0 - fringe);
    return float4(mix(under, pigment, dotAlpha), mix(underAlpha, 1.0, dotAlpha));
}

/// Gemini-inspired fluid luminous wave through a crisp 45-degree micro-halftone
/// dot matrix with optical RGB dispersion and full-footprint soft perimeter vignette.
/// Zero loops, zero texture reads, premultiplied alpha output for SwiftUI `.colorEffect`.
[[ stitchable ]] half4 posterHalftoneWave(
    float2 position,
    half4 color,
    float time,
    float2 size,
    float isDarkMode,
    float phase,
    float cornerRadius,
    float fillOpacity,
    float glass
) {
    if (color.a <= 0.001h || size.x <= 1.0 || size.y <= 1.0) {
        return half4(0.0h);
    }

    float minDim = max(1.0, min(size.x, size.y));
    float2 halfSize = 0.5 * size;

    // Exact card footprint (same cornerRadius as real poster!) with tight velvety outer feather
    // and subtle inner vignette depth so loading cards match loaded posters 1:1 in perceived size.
    float sdf = roundedBoxSDF(position, halfSize, cornerRadius);
    if (sdf >= 0.0) {
        return half4(0.0h);
    }
    float insetPt = -sdf;
    // Keep the full poster wave visible in thin captions, small badges and wide backdrops.
    float waveScale = clamp(max(minDim, max(size.x, size.y) * 0.48), 48.0, 190.0);
    float vignetteWidth = min(minDim * 0.20, clamp(minDim * 0.046, 4.2, 7.5));
    float edgeT = smoothstep(0.0, vignetteWidth, insetPt);
    float outerFeather = mix(pow(max(edgeT, 0.0001), 0.62), smoothstep(0.0, 0.65, insetPt), glass);
    float rim = glass * (1.0 - smoothstep(0.35, 1.2, insetPt))
              * mix(0.045, 0.20, 1.0 - position.y / size.y);
    float innerDepth = mix(0.80, 1.0, smoothstep(0.0, minDim * 0.16, insetPt));

    float4 wave = shadeGeminiHalftoneSurface(
        position,
        halfSize,
        waveScale,
        time,
        isDarkMode,
        phase,
        fillOpacity * innerDepth,
        rim
    );
    return half4(wave * (float(color.a) * outerFeather));
}

/// Gemini-inspired squircle vignette & 45-degree halftone crystallization reveal for decoded posters.
/// Active strictly during the ~0.54s materialization transition, then detached for zero steady-state cost.
/// Zero loops, zero texture reads, premultiplied alpha safe.
[[ stitchable ]] half4 posterVignetteReveal(
    float2 position,
    half4 color,
    float progress,
    float2 size,
    float cornerRadius
) {
    if (progress >= 0.999) {
        return color;
    }
    if (progress <= 0.001 || color.a <= 0.001h || size.x <= 1.0 || size.y <= 1.0) {
        return half4(0.0h);
    }

    float minDim = max(1.0, min(size.x, size.y));
    float2 halfSize = 0.5 * size;

    // Aspect-normalized squircle distance (0 at center -> 1 at rounded card edges)
    // Guarantees a graceful proportional iris on any 2:3, 16:9, or square card.
    float nx = abs(position.x - halfSize.x) / max(halfSize.x, 1.0);
    float ny = abs(position.y - halfSize.y) / max(halfSize.y, 1.0);
    float sSum = pow(max(nx, 0.0001), 2.6) + pow(max(ny, 0.0001), 2.6);
    float squircle = pow(max(sSum, 0.0001), 1.0 / 2.6);
    float vigField = clamp(squircle * 0.86, 0.0, 1.15);

    // Matching 45-degree micro-halftone lattice so the poster crystallizes directly out of the dots
    float pitch = clamp(minDim * 0.021, 2.35, 3.10);
    constexpr float invSqrt2 = 0.70710678;
    float2 rotPos = float2(
        (position.x - position.y) * invSqrt2,
        (position.x + position.y) * invSqrt2
    );
    float2 cellLocal = fract(rotPos / pitch) - 0.5;
    float dotDist = length(cellLocal);

    float frontier = mix(0.08, 1.34, progress);
    float band = mix(0.58, 0.22, progress);
    float fadeEnd = 1.0 - smoothstep(0.76, 1.0, progress);
    float dotMod = (dotDist - 0.25) * 0.16 * fadeEnd;

    float rawMask = 1.0 - smoothstep(frontier - band, frontier + 0.08, vigField + dotMod);
    float rampIn = smoothstep(0.0, 0.22, progress);
    float revealAlpha = clamp(rawMask * rampIn, 0.0, 1.0);
    revealAlpha = mix(revealAlpha, 1.0, smoothstep(0.88, 1.0, progress));

    // Contracting optical perimeter vignette that settles into crisp full-bleed artwork
    float sdf = roundedBoxSDF(position, halfSize, cornerRadius);
    float edgeNorm = clamp(-sdf / (0.5 * minDim), 0.0, 1.0);
    float edgeVignette = mix(
        mix(0.66, 1.0, smoothstep(0.0, 0.92, progress)),
        1.0,
        smoothstep(0.0, 0.30, edgeNorm)
    );

    // Subtle cool-pearl luminous glint along the crystallizing halftone frontier
    float rim = revealAlpha * (1.0 - revealAlpha) * 4.0 * fadeEnd;
    float rimSpark = 0.78 + 0.44 * (1.0 - smoothstep(0.14, 0.40, dotDist));
    float3 rimGlow = float3(0.13, 0.14, 0.16) * (rim * rimSpark);

    // Un-premultiply incoming color safely, apply vignette + frontier bloom, re-premultiply
    float srcAlpha = float(color.a);
    float3 straightRgb = float3(color.rgb) / max(srcAlpha, 0.001);
    float3 outRgb = clamp(straightRgb * edgeVignette + rimGlow, 0.0, 1.0);
    float finalAlpha = srcAlpha * revealAlpha;

    return half4(half3(outRgb * finalAlpha), half(finalAlpha));
}
