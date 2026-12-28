#include <metal_stdlib>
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
[[ stitchable ]] half4 launchWave(float2 position, half4 color, float2 size, float progress, float dark) {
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
    float space = 0.55 + 0.45 * smoothstep(0.78, 1.86, length(logo));
    float edge = 1.0 - smoothstep(0.48, 1.08, length(p));
    float alpha = (crest * 0.68 + tail * 0.19) * dots * space + 0.12 * crest + 0.05 * tail;
    float3 tint = mix(float3(0.22, 0.80, 0.46), float3(1.0), crest);
    float strength = alpha * edge * mix(0.65, 1.0, dark);
    return half4(float4(float3(color.rgb) * tint, float(color.a)) * strength);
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

// Keep a continuous, readable title underneath the moving halftone crest.
// A color effect preserves glyph coverage, including antialiased edges.
[[ stitchable ]] half4 detailTitleWave(float2 position, half4 color, float2 size, float time) {
    if (color.a <= 0.001h || min(size.x, size.y) < 1.0) return color;
    float2 uv = position / size;
    float t = time * 2.8;
    float bend = sin(4.0 * uv.y + t) + 0.5 * sin(7.0 * uv.x - t);
    float phase = 0.62 * uv.x + 0.08 * uv.y + 0.035 * bend - time * 0.53;
    float d = fract(phase + 0.5) - 0.5;
    float crest = exp(-48.0 * d * d);
    float2 flow = float2(bend, cos(t + uv.x * 4.0)) * min(1.6, size.y * 0.03);
    float2 cell = fract(posterLattice(position + flow, clamp(size.y * 0.04, 1.7, 2.65))) - 0.5;
    float dots = 1.0 - smoothstep(0.18, 0.38, length(cell));
    float3 glint = mix(float3(0.60, 0.94, 1.0), float3(0.79, 1.0, 0.38), smoothstep(-0.17, 0.15, d));
    float3 base = float3(color.rgb) * (0.74 + 0.16 * crest);
    float3 ink = mix(base, glint * float(color.a), crest * (0.28 + 0.72 * dots));
    return half4(half3(ink), color.a);
}

// A restrained optical press gleam for *existing* wordmark ink. Reuse the
// poster skeleton's flowing front and lattice, not its surface/feather mask.
// There is no sampling outside the current pixel, no new alpha and no plate.
static inline half4 wordmarkPressInk(
    float2 position, half4 color, float2 size, float time, float amount
) {
    if (color.a <= 0.001h || min(size.x, size.y) < 1.0 || amount <= 0.0) return color;
    float strength = clamp(amount, 0.0, 1.0);
    float u = max(time, 0.0) * 1.22;
    float2 p = (position - 0.5 * size) / size;
    // The same organic advection as posterHalftoneWave, at a quieter amplitude.
    float2 flow = float2(
        sin(5.3 * p.y - u * 1.7 + 1.2 * sin(3.6 * p.x + u)),
        cos(5.8 * p.x + u * 1.3 + 1.1 * cos(4.2 * p.y - u))
    );
    float2 warped = p + 0.026 * flow;
    float angle = 0.62 + 0.16 * sin(u + 0.45);
    float2 axis = float2(cos(angle), sin(angle));
    float across = dot(warped, axis);
    float along = dot(warped, float2(-axis.y, axis.x));
    float bend = 0.075 * sin(5.2 * along - u * 1.6) + 0.35 * along * along * along;
    // Begin with the crest entering the left edge; a normal short tap can
    // show it, and a long hold travels smoothly without a flashing loop seam.
    float travel = (across + bend) * 0.82 + 0.27 - u * 0.53;
    float d = fract(travel + 0.5) - 0.5;
    float crest = exp(-72.0 * d * d) * (1.0 - smoothstep(0.37, 0.49, abs(d)));
    float shortSide = min(size.x, size.y);
    float2 grid = posterLattice(position + min(shortSide, 64.0) * 0.014 * flow,
                               clamp(shortSide * 0.037, 1.5, 2.45));
    float dots = 1.0 - smoothstep(0.16, 0.39, length(fract(grid) - 0.5));
    float sheen = crest * (0.78 + 0.22 * dots);

    // Work in straight RGB, then restore the *exact* source alpha. Even
    // antialiased edges retain their coverage. White ink has a moving bright
    // crest against a slightly dimmed base; black ink gains only charcoal
    // sheen on light backgrounds. Saturated brands get less neutral lift.
    float alpha = float(color.a);
    float3 ink = clamp(float3(color.rgb) / alpha, 0.0, 1.0);
    float chroma = max(ink.r, max(ink.g, ink.b)) - min(ink.r, min(ink.g, ink.b));
    float luminance = dot(ink, float3(0.2126, 0.7152, 0.0722));
    float brightInk = smoothstep(0.40, 0.88, luminance);
    float lift = mix(0.24, 0.12, smoothstep(0.12, 0.55, chroma));
    float3 base = ink * (1.0 - strength * (0.035 + 0.105 * brightInk));
    float3 highlight = mix(ink, float3(1.0), strength * lift);
    float3 result = mix(base, highlight, sheen);
    return half4(half3(clamp(result, 0.0, 1.0) * alpha), color.a);
}

[[ stitchable ]] half4 wordmarkPressWave(
    float2 position, half4 color, float2 size, float time, float amount
) {
    return wordmarkPressInk(position, color, size, time, amount);
}
