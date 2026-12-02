#include <metal_stdlib>
#include <SwiftUI/SwiftUI_Metal.h>
using namespace metal;

constant float kVortexOffsets[7] = { -1.0, -0.66, -0.33, 0.0, 0.33, 0.66, 1.0 };
constant float kVortexWeights[7] = { 0.07, 0.13, 0.19, 0.22, 0.19, 0.13, 0.07 };

static inline float sdRoundedBox(float2 p, float2 b, float r) {
    float2 q = abs(p) - b + r;
    return min(max(q.x, q.y), 0.0) + length(max(q, 0.0)) - r;
}

/// Симметричная оптическая Metal-воронка (Liquid Glass Singularity):
/// - При приближении (`pull` 0...1): мягкая радиальная линзовая тяга к сфере `sinkPos`
///   без диагонального перекоса и полос — контур остаётся чистым, плавно втягиваясь к центру сферы.
/// - При отпускании (`progress` 0...1): гиперболическое спиральное затягивание всех 4 углов
///   к центру сферы с 7-сэмпловым вихревым motion blur, призматической дисперсией и мягким бликом.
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
    (void)time;
    float pPull = clamp(pull, 0.0, 1.0);
    float pProg = clamp(progress, 0.0, 1.0);
    float collapse = (pProg > 1e-5) ? pow(pProg, 1.55) : 0.0;

    // При схлопывании плавно стягиваем центр карточки в центр сферы закрытия
    float centerPull = smoothstep(0.0, 0.62, pProg);
    float2 activeCenter = mix(cardCenter, sinkPos, centerPull);

    float2 d = position - sinkPos;
    float r = length(d);
    float2 halfSize = cardSize * 0.5;
    float cardRadius = length(halfSize);
    float refR = max(cardRadius * 1.15, length(cardCenter - sinkPos) + cardRadius * 0.65);
    float nr = r / max(1.0, refR);

    // Мягкое радиальное поле притяжения вокруг сферы
    float lensField = exp(-nr * 2.2);

    // 1. Симметричный радиальный коллапс (при pull=0, collapse=0 строго равно r)
    float globalShrink = 1.0 / max(0.035, 1.0 - collapse * 0.965);
    float corePinch = 1.0 + pPull * 0.24 * lensField + collapse * 0.85 * exp(-nr * 1.75);
    float R = r * globalShrink * corePinch;

    // 2. Плавный спиральный вихрь (деликатный при наведении, выразительный ~145° при схлопывании)
    float collapseTwist = (collapse > 1e-5) ? pow(collapse, 0.95) : 0.0;
    float theta = swirlDir * (pPull * 0.09 + collapseTwist * 2.55) * exp(-nr * 1.1);

    float c = cos(-theta);
    float s = sin(-theta);
    float2 dir = (r > 1e-4) ? (d / r) : float2(0.0, -1.0);
    float2 rotDir = float2(dir.x * c - dir.y * s, dir.x * s + dir.y * c);

    float2 srcPos = sinkPos + rotDir * R + (cardCenter - activeCenter);

    // Быстрый отсев пикселей далеко за пределами скруглённой карточки
    float sdCenter = sdRoundedBox(srcPos - cardCenter, halfSize, cornerRadius);
    if (sdCenter > 30.0) {
        return half4(0.0h);
    }

    // 3. 7-сэмпловое размытие вдоль вихревых линий тока + тонкая призматическая дисперсия RGB
    float2 tangent = float2(-rotDir.y, rotDir.x) * swirlDir;
    float swirlRatio = clamp(collapse * 0.72, 0.0, 0.72);
    float2 flowDir = normalize(mix(rotDir, tangent, swirlRatio));

    float blurPx = (pPull * 2.5 + collapse * 24.0) * clamp(nr * 1.35 + 0.15, 0.15, 1.25);
    float chromaPx = (pPull * 1.1 + collapse * 5.2) * smoothstep(0.04, 0.75, nr);
    float2 chromaVec = rotDir * chromaPx;

    half3 accumRGB = half3(0.0h);
    half accumA = 0.0h;

    for (int i = 0; i < 7; ++i) {
        float2 q = srcPos + flowDir * (kVortexOffsets[i] * blurPx);
        float w = kVortexWeights[i];

        float2 qR = q + chromaVec;
        float2 qB = q - chromaVec;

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

    // 4. Деликатный серебристый оптический блик по контуру во время схлопывания
    float edgeGlow = (1.0 - smoothstep(0.0, 3.0, abs(sdCenter))) * (pPull * 0.08 + collapse * 0.34);
    accumRGB = min(accumRGB + half3(half(edgeGlow)) * accumA, half3(accumA));

    // Плавное финальное растворение ядра воронки внутри сферы закрытия
    half finalFade = half(1.0 - smoothstep(0.74, 0.99, pProg));
    return half4(accumRGB * finalFade, accumA * finalFade);
}
