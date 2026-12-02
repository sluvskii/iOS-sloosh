#include <metal_stdlib>
#include <SwiftUI/SwiftUI_Metal.h>
using namespace metal;

constant float kVortexOffsets[5] = { -1.0, -0.5, 0.0, 0.5, 1.0 };
constant float kVortexWeights[5] = { 0.14, 0.22, 0.28, 0.22, 0.14 };

static inline float sdRoundedBox(float2 p, float2 b, float r) {
    float2 q = abs(p) - b + r;
    return min(max(q.x, q.y), 0.0) + length(max(q, 0.0)) - r;
}

static inline float2 computeVortexSourcePoint(
    float2 p,
    float2 cardCenter,
    float2 cardSize,
    float2 sinkPos,
    float pull,
    float collapse,
    float time,
    float swirlDir,
    float refR,
    thread float &gravityField
) {
    float2 toCard = cardCenter - sinkPos;
    float cardDist = length(toCard);
    float2 axis = (cardDist > 1.0) ? (toCard / cardDist) : float2(0.0, -1.0);
    float2 perp = float2(-axis.y, axis.x);

    float2 d = p - sinkPos;
    float r = length(d);
    float nr = r / max(1.0, refR);

    // Гравитационное поле: максимально у центра сферы и плавно затухает к дальнему краю окна
    gravityField = exp(-nr * 2.15);

    // 1. Нелинейное радиальное втягивание (при pull=0, collapse=0 строго равно r)
    float radialZoom = 1.0
        + pull * (0.14 + 0.56 * gravityField)
        + collapse * (1.35 + 6.4 * collapse * collapse);
    float coreShift = collapse * refR * 0.42 * (1.0 - exp(-nr * 3.0));
    float R = r * radialZoom + coreShift;

    // 2. Плавное спиральное закручивание в воронку + лёгкая живая рябь при удержании
    float collapseSwirl = (collapse > 1e-5) ? pow(collapse, 0.92) : 0.0;
    float swirlMag = pull * 0.36 + collapseSwirl * 3.15;
    float swirlProfile = exp(-nr * 1.6);
    float liquidRipple = sin(nr * 15.0 - time * 6.0) * 0.028 * pull * (1.0 - collapse) * swirlProfile;
    float theta = swirlDir * (swirlMag * swirlProfile + liquidRipple);

    float c = cos(-theta);
    float s = sin(-theta);
    float2 dir = (r > 1e-4) ? (d / r) : axis;
    float2 warpedDir = float2(dir.x * c - dir.y * s, dir.x * s + dir.y * c);
    float2 relSrc = warpedDir * R;

    // 3. Genie-сужение горлышка в сторону оси к сфере закрытия
    float along = dot(relSrc, axis);
    float lat = dot(relSrc, perp);
    float neckFactor = exp(-max(0.0, along) / max(1.0, refR * 0.62));
    float funnel = (pull * 0.48 + collapse * 1.35) * neckFactor;
    float neckRipple = sin(along * 0.07 - time * 5.2) * 2.2 * pull * (1.0 - collapse) * neckFactor;

    float2 funnelRel = axis * along + perp * (lat * (1.0 + funnel) + neckRipple);
    return sinkPos + funnelRel;
}

/// GPU-шейдер жидкого гравитационного затягивания мини-плеера:
/// - При приближении (`pull` 0...1) ближайшая часть видео гнётся и вытягивается горлышком к сфере `sinkPos`
///   с лёгкой живой рябью и призматической дисперсией краёв.
/// - При отпускании (`progress` 0...1) кадр скручивается в плавную воронку с 5-сэмпловым направленным
///   размытием движения, стеклянным бликом на контуре и схлопыванием в точку.
[[ stitchable ]] half4 miniPlayerVortexEffect(
    float2 position,
    SwiftUI::Layer layer,
    float2 cardCenter,
    float2 cardSize,
    float2 sinkPos,
    float cornerRadius,
    float pull,
    float progress,
    float time,
    float swirlDir
) {
    float pPull = clamp(pull, 0.0, 1.0);
    float pProg = clamp(progress, 0.0, 1.0);
    float collapse = (pProg > 1e-5) ? pow(pProg, 1.4) : 0.0;

    float cardDist = length(cardCenter - sinkPos);
    float refR = max(max(cardSize.x, cardSize.y) * 0.72, cardDist + max(cardSize.x, cardSize.y) * 0.35);

    float gravityField = 0.0;
    float2 srcPos = computeVortexSourcePoint(
        position, cardCenter, cardSize, sinkPos,
        pPull, collapse, time, swirlDir, refR, gravityField
    );

    float2 halfSize = cardSize * 0.5;
    float sdCenter = sdRoundedBox(srcPos - cardCenter, halfSize, cornerRadius);

    // Быстрый выход для пикселей далеко за пределами деформированного контура
    if (sdCenter > 26.0) {
        return half4(0.0h);
    }

    float2 disp = srcPos - position;
    float dispLen = length(disp);
    float stretch = clamp(dispLen / max(1.0, refR * 0.85), 0.0, 1.5);
    float2 dispDir = (dispLen > 1e-4) ? (disp / dispLen) : float2(0.0, -1.0);

    // Направленное размытие движения вдоль линий тока воронки (5 сэмплов)
    float blurSpan = (pPull * 5.0 + collapse * 22.0) * clamp(stretch * 1.25, 0.0, 1.4);
    // Призматическая дисперсия RGB (эффект преломления Liquid Glass)
    float chromaPx = (pPull * 2.2 + collapse * 7.2) * clamp(stretch * 1.2 + gravityField * 0.35, 0.0, 1.35);
    float2 chromaOffset = dispDir * chromaPx;

    half3 accumRGB = half3(0.0h);
    half accumA = 0.0h;

    for (int i = 0; i < 5; ++i) {
        float2 q = srcPos + dispDir * (kVortexOffsets[i] * blurSpan);
        float w = kVortexWeights[i];

        float2 qR = q + chromaOffset;
        float2 qB = q - chromaOffset;

        float mR = 1.0 - smoothstep(-1.0, 1.0, sdRoundedBox(qR - cardCenter, halfSize, cornerRadius));
        float mG = 1.0 - smoothstep(-1.0, 1.0, sdRoundedBox(q - cardCenter, halfSize, cornerRadius));
        float mB = 1.0 - smoothstep(-1.0, 1.0, sdRoundedBox(qB - cardCenter, halfSize, cornerRadius));

        if (mR + mG + mB <= 0.001) {
            continue;
        }

        half4 sR = layer.sample(qR) * half(mR);
        half4 sG = layer.sample(q) * half(mG);
        half4 sB = layer.sample(qB) * half(mB);

        half sampleA = max(sG.a, max(sR.a, sB.a));
        half3 sampleRGB = min(half3(sR.r, sG.g, sB.b), half3(sampleA));

        accumRGB += sampleRGB * half(w);
        accumA += sampleA * half(w);
    }

    if (accumA <= 0.001h) {
        return half4(0.0h);
    }

    // Деликатный серебристо-белый блик преломления по кромке вытянутого контура (без красного оверлея)
    float edgeBand = 1.0 - smoothstep(0.0, 3.2, abs(sdCenter));
    half caustic = half(edgeBand * (pPull * 0.16 + collapse * 0.36) * clamp(stretch * 1.4, 0.0, 1.0));
    accumRGB = min(accumRGB + half3(caustic) * accumA, half3(accumA));

    // Плавное финальное растворение ядра воронки внутри сферы закрытия
    half finalFade = half(1.0 - smoothstep(0.76, 1.0, pProg));
    return half4(accumRGB * finalFade, accumA * finalFade);
}
