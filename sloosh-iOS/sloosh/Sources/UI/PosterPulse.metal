#include <metal_stdlib>
#include <SwiftUI/SwiftUI_Metal.h>
using namespace metal;

static inline float roundedBoxSDF(float2 position, float2 halfSize, float radius) {
    float r = clamp(max(radius, 0.0), 0.0, min(halfSize.x, halfSize.y));
    float2 boxHalf = halfSize - float2(r);
    float2 dVec = abs(position - halfSize) - boxHalf;
    return length(max(dVec, 0.0)) + min(max(dVec.x, dVec.y), 0.0) - r;
}

// A rounded box inset by d also loses d from its corner radius. The mask
// reaches half opacity at 0.60 * width, so restore that much radius there.
// Keep square backdrops square and let roundedBoxSDF cap circles and capsules.
static inline float posterFeather(float2 position, float2 size, float cornerRadius) {
    float shortSide = max(1.0, min(size.x, size.y));
    float width = min(shortSide * 0.25, 3.0 + shortSide * 0.040);
    float radius = min(cornerRadius, shortSide * 0.5);
    float inset = -roundedBoxSDF(position, 0.5 * size, radius + min(radius, 0.60 * width));
    float edge = smoothstep(0.0, width, inset);
    return edge * mix(0.72, 1.0, smoothstep(0.0, width * 2.2, inset));
}

static inline float2 posterLattice(float2 point, float pitch) {
    return float2(0.92718 * point.x - 0.37461 * point.y,
                  0.37461 * point.x + 0.92718 * point.y) / pitch;
}

// Advect the lattice and the light through the same smooth displacement field.
// The front curls back near the ends. Long cards keep round, evenly spaced dots.
[[ stitchable ]] half4 posterHalftoneWave(
    float2 position,
    half4 color,
    float time,
    float2 size,
    float isDarkMode,
    float phase,
    float cornerRadius,
    float fillOpacity
) {
    if (color.a <= 0.001h || size.x <= 1.0 || size.y <= 1.0) {
        return half4(0.0h);
    }
    float2 halfSize = size * 0.5;
    float shortSide = min(size.x, size.y);
    float feather = posterFeather(position, size, cornerRadius);
    if (feather <= 0.0) {
        return half4(0.0h);
    }
    float u = time * 1.22 + phase;
    float2 p = (position - halfSize) / size;
    float2 flow = float2(
        sin(5.3 * p.y - u * 1.7 + 1.2 * sin(3.6 * p.x + u)),
        cos(5.8 * p.x + u * 1.3 + 1.1 * cos(4.2 * p.y - u))
    );
    float2 warped = p + 0.038 * flow;
    float angle = 0.83 + 0.78 * sin(u + 0.45) + 0.24 * sin(2.0 * u);
    float2 axis = float2(cos(angle), sin(angle));
    float across = dot(warped, axis);
    float along = dot(warped, float2(-axis.y, axis.x));
    float bend = 0.12 * sin(5.2 * along - u * 1.6) + 1.5 * along * along * along;
    float travel = (across + bend) * 0.59 + u * 0.39;
    // Wrap the travelling crest outside its visible tail, keeping the loop seamless.
    float d = (fract(travel + 0.5) - 0.5) * 1.695;
    float energy = exp(-d * d * (d < 0.0 ? 8.0 : 16.0)) * (1.0 - smoothstep(0.72, 0.84, abs(d)));

    float pitch = clamp(shortSide * 0.021, 2.45, 3.15);
    float2 offset = min(shortSide, 190.0) * (0.023 * flow + 0.014 * energy * axis);
    float2 grid = posterLattice(position + offset, pitch);
    float2 cell = fract(grid) - 0.5;
    float radius = 0.14 + 0.16 * energy;
    float dots = 1.0 - smoothstep(radius - 0.12, radius + 0.12, length(cell));

    // Slightly offset RGB subpixels give the crest an iridescent grain, with
    // opposite warm and cool tails. Leave a low, continuous glow between dots.
    float hue = dot(floor(grid), float2(2.0944, -2.0944)) + 0.65 * flow.y + u;
    float3 grain = cos(float3(hue, hue + 2.0944, hue - 2.0944));
    float3 dispersion = float3(0.34, 0.02, -0.32) * clamp(d * 3.0, -1.0, 1.0);
    float3 light = 0.84 + dispersion + 0.22 * grain;
    float3 ink = 0.22 + 0.7 * dispersion + 0.15 * grain;
    float3 pigment = clamp(mix(ink, light, isDarkMode), 0.0, 1.0);
    float3 tint = mix(float3(0.12, 0.16, 0.23), float3(0.94, 0.96, 1.0), isDarkMode);
    float haze = mix(0.09, 0.21, isDarkMode) * energy * energy;
    float baseAlpha = fillOpacity + (1.0 - fillOpacity) * haze;
    float dotAlpha = dots * energy * mix(0.60, 0.72, isDarkMode);
    float3 rgb = mix(tint * baseAlpha, pigment, dotAlpha);
    float alpha = mix(baseAlpha, 1.0, dotAlpha);
    return half4(float4(rgb, alpha) * (float(color.a) * feather));
}

// White captions can require a scrim on light backgrounds. It must not
// reintroduce a hard rectangle over the loading wave.
[[ stitchable ]] half4 posterCaptionFade(float2 position, half4 color, float2 size, float cornerRadius) {
    return color * half(posterFeather(position, size, cornerRadius));
}

/// Gemini-inspired squircle vignette & halftone crystallization reveal for decoded posters.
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

    float pitch = clamp(minDim * 0.021, 2.45, 3.15);
    float2 cellLocal = fract(posterLattice(position, pitch)) - 0.5;
    float dotDist = length(cellLocal);

    float frontier = mix(0.08, 1.34, progress);
    float band = mix(0.58, 0.22, progress);
    float fadeEnd = 1.0 - smoothstep(0.76, 1.0, progress);
    float dotMod = (dotDist - 0.25) * 0.16 * fadeEnd;

    float rawMask = 1.0 - smoothstep(frontier - band, frontier + 0.08, vigField + dotMod);
    float rampIn = smoothstep(0.0, 0.22, progress);
    float revealAlpha = clamp(rawMask * rampIn, 0.0, 1.0);
    revealAlpha = mix(revealAlpha, 1.0, smoothstep(0.88, 1.0, progress));

    // Keep soft edges during the transition, then restore the original pixels.
    float edge = mix(posterFeather(position, size, cornerRadius), 1.0, smoothstep(0.55, 1.0, progress));
    return color * half(revealAlpha * edge);
}

// A single diagonal swell passes behind the wordmark during launch.
// Reuse the poster lattice at screen scale and tint it with the app accent.
static inline half4 launchField(float2 position, half4 color, float2 size, float progress, float dark, float lens) {
    if (size.x <= 1.0 || size.y <= 1.0) return half4(0.0h);
    float span = min(size.x, size.y);
    float2 center = position - 0.5 * size;
    float2 p = center / span;
    float t = progress * 4.2;
    float bend = sin(4.4 * p.x + 1.2 * p.y - t);
    float curl = cos(4.8 * p.y + 2.0 * p.x + t);
    float d = p.y * 0.86 - p.x * 0.46 + 0.13 * bend + 0.06 * curl
            + mix(-0.74, 0.95, progress);
    float crest = exp(-d * d * 11.0);
    float tail = exp(-5.0 * (d - 0.38) * (d - 0.38));
    float2 flow = float2(curl, bend) * min(span, 540.0) * 0.036;
    float2 grid = posterLattice(position + flow, clamp(span * 0.0105, 3.2, 5.2));
    float radius = 0.10 + 0.20 * crest + 0.04 * tail;
    float dots = 1.0 - smoothstep(radius - 0.09, radius + 0.09, length(fract(grid) - 0.5));
    float2 logo = center / float2(min(118.0, span * 0.42), 36.0);
    float space = mix(0.33 + 0.67 * smoothstep(0.78, 1.86, length(logo)), 1.0, lens);
    float edge = 1.0 - smoothstep(0.48, 1.08, length(p));
    float alpha = (crest * 0.68 + tail * 0.19) * dots * space + 0.12 * crest + 0.05 * tail;
    float3 tint = mix(float3(0.22, 0.80, 0.46), float3(1.0), crest);
    float strength = alpha * edge * mix(0.65, 1.0, dark);
    return half4(float4(float3(color.rgb) * tint, float(color.a)) * strength);
}

[[ stitchable ]] half4 launchWave(float2 position, half4 color, float2 size, float progress, float dark) {
    return launchField(position, color, size, progress, dark, 0.0);
}

// Derive the lens normal from the actual wordmark alpha, including the counters.
// Only the small logo layer needs these taps. No full-screen capture or blur.
[[ stitchable ]] half4 launchGlass(float2 position, SwiftUI::Layer layer, float2 bounds,
                                    float2 screen, float progress, float dark, float scale) {
    half4 ink = layer.sample(position);
    if (ink.a <= 0.001h) return half4(0.0h);
    float2 normal = float2(0.0);
    float rim = 0.0;
    for (int i = 0; i < 8; ++i) {
        float angle = float(i) * 0.7853981634;
        float2 ray = float2(cos(angle), sin(angle));
        float nearEdge = 1.0 - float(layer.sample(position + ray * 0.85).a);
        float slope = nearEdge;
        for (int j = 1; j <= 5; ++j) {
            slope += 1.0 - float(layer.sample(position + ray * (0.85 + float(j))).a);
        }
        normal += ray * (slope / 6.0);
        rim += nearEdge;
    }
    normal *= 0.38;
    rim = saturate(rim * 0.5);
    float2 local = (position - 0.5 * bounds) * scale;
    float2 samplePoint = 0.5 * screen + local * 0.91 - normal * 5.5;
    float3 accent = float3(ink.rgb) / float(ink.a);
    float4 wave = float4(launchField(samplePoint, half4(half3(accent), 1.0h), screen, progress, dark, 1.0));
    float3 transmitted = wave.rgb + (1.0 - dark) * (1.0 - wave.a);
    float facing = dot(normal, float2(-0.45, -0.89));
    float sweep = (local.x + local.y * 1.6) / 105.0 - mix(-1.9, 1.9, progress);
    float sheen = exp(-sweep * sweep * 3.2);
    float depth = saturate(0.5 + 0.44 * facing - local.y * 0.008);
    float3 dye = mix(float3(0.08, 0.29, 0.07), accent, depth);
    float3 body = mix(transmitted, dye, mix(0.79, 0.57, dark));
    body *= mix(0.76, 1.0, dark);
    body += accent * (0.20 * dark + 0.12 * sheen + 0.12 * abs(facing));
    float gloss = rim * (0.24 + 0.56 * abs(facing)) + 0.22 * sheen + 0.20 * max(facing, 0.0);
    float3 result = mix(saturate(body), float3(1.0), saturate(gloss));
    return half4(half3(result) * ink.a, ink.a);
}

// Slow, periodic counterpart to the launch wave. The two folds share one
// warped lattice so their tails never produce a second interference pattern.
[[ stitchable ]] half4 authWave(float2 position, half4 color, float2 size, float phase) {
    if (size.x <= 1.0 || size.y <= 1.0) return half4(0.0h);
    float2 uv = position / size;
    float span = min(size.x, size.y);
    float x = (position.x - 0.5 * size.x) / min(size.x, 1.5 * span);
    float y = uv.y;
    float bend = sin(5.2 * x + 2.4 * y - phase);
    float curl = cos(3.6 * x - 5.0 * y + 2.0 * phase);
    float ripple = sin(8.0 * x + 4.0 * y + phase);
    float upper = y - 0.235 + 0.095 * bend + 0.036 * curl;
    float lower = y - 0.655 - 0.080 * curl + 0.030 * ripple;
    float crest = exp(-175.0 * upper * upper) + 0.74 * exp(-205.0 * lower * lower);
    float haze = exp(-46.0 * upper * upper) + 0.65 * exp(-58.0 * lower * lower);
    float2 flow = float2(curl + 0.3 * ripple, bend) * min(span, 540.0) * 0.027;
    float2 grid = posterLattice(position + flow, clamp(span * 0.0105, 3.2, 5.2));
    float radius = 0.065 + 0.235 * crest;
    float dots = 1.0 - smoothstep(radius - 0.085, radius + 0.085, length(fract(grid) - 0.5));

    // Reserve contrast for the wordmark, centered phrase and actions.
    float margin = smoothstep(0.06, 0.18, y) * (1.0 - smoothstep(0.68, 0.81, y));
    float quiet = smoothstep(0.07, 0.235, abs(y - 0.435) + 0.32 * x * x);
    float alpha = margin * quiet * (0.65 * dots * crest + 0.115 * haze);
    float3 tint = mix(float3(0.20, 0.74, 0.48), float3(1.0), min(crest, 1.0));
    return half4(float4(float3(color.rgb) * tint, float(color.a)) * alpha);
}
