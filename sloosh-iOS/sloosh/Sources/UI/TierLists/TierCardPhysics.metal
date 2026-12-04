#include <metal_stdlib>
using namespace metal;

/// 120Hz физическая деформация перетаскиваемой карточки тир-листа:
/// - Упругий инерционный шлейф дальних частей карточки относительно точки хвата (`grabAnchor`),
///   строго монотонный и без складок (fold-free).
/// - Направленное растяжение/сжатие вдоль вектора движения с сохранением площади (`stretchVector`).
/// - Упругое приземление и отскок самой карточки при посадке в слот (`landingSquash`).
[[ stitchable ]] float2 tierCardFluidPhysics(
    float2 position,
    float2 cardSize,
    float pad,
    float2 grabAnchor,
    float2 lagOffset,
    float2 stretchVector,
    float landingSquash
) {
    float2 safeSize = max(cardSize, float2(1.0f));
    float2 halfSize = safeSize * 0.5f;
    float2 center = float2(pad) + halfSize;
    float2 p = position - center;

    // 1. Обратное преобразование упругого приземления самой карточки (сохранение площади)
    float sq = clamp(landingSquash, -0.10f, 0.12f);
    if (abs(sq) > 0.0001f) {
        float sx = 1.0f + sq;
        float sy = 1.0f / sx;
        p.x /= sx;
        p.y /= sy;
    }

    // 2. Обратное направленное растяжение вдоль вектора скорости (сохранение площади)
    float stretchMag = length(stretchVector);
    if (stretchMag > 0.0001f) {
        float clampedMag = min(stretchMag, 0.08f);
        float2 axis = stretchVector / stretchMag;
        float2 perp = float2(-axis.y, axis.x);
        float s = 1.0f + clampedMag;
        float projAxis = dot(p, axis);
        float projPerp = dot(p, perp);
        p = axis * (projAxis / s) + perp * (projPerp * s);
    }

    // 3. Обратный упругий инерционный шлейф вокруг точки хвата пальцем
    float lagLen = length(lagOffset);
    if (lagLen > 0.001f) {
        float2 n = p / halfSize;
        float2 anchor = clamp(grabAnchor, float2(-0.85f), float2(0.85f));
        float dist = length(n - anchor);
        float t = smoothstep(0.0f, 2.25f, dist);
        float weight = t * (0.32f + 0.68f * min(dist * 0.5f, 1.0f));
        p -= lagOffset * weight;
    }

    float2 src = center + p;
    float2 maxCoord = safeSize + float2(pad * 2.0f) - float2(0.5f);
    return clamp(src, float2(0.5f), maxCoord);
}
