#include <metal_stdlib>
#include <SwiftUI/SwiftUI_Metal.h>
using namespace metal;

constant float kGenieOffsets[5] = { -1.0, -0.5, 0.0, 0.5, 1.0 };
constant float kGenieWeights[5] = { 0.14, 0.22, 0.28, 0.22, 0.14 };

static inline float sdRoundedBox(float2 p, float2 b, float r) {
    float2 q = abs(p) - b + r;
    return min(max(q.x, q.y), 0.0) + length(max(q, 0.0)) - r;
}

/// Чистое оптическое Metal-искажение без вращения (Apple Genie + упругая инерция):
/// - При приближении к крестику (`pull` 0...1): миниатюра плавно уменьшается (`1.0 -> 0.58`),
///   а ближний к крестику край мягко вытягивается и сужается плавной S-кривой в сторону цели.
/// - При отпускании (`progress` 0...1): карточка летит по реальной инерционной пружине с исходной
///   скоростью броска (`velocity`), слегка вытягивается вдоль вектора движения с мягким
///   направленным motion blur и аккуратно сжимается внутрь сферы `×`.
[[ stitchable ]] half4 miniPlayerGenieEffect(
    float2 position,
    SwiftUI::Layer layer,
    float2 sourceCenter,
    float2 renderCenter,
    float2 cardSize,
    float2 sinkPos,
    float cornerRadius,
    float pull,
    float progress,
    float2 velocity
) {
    float pPull = clamp(pull, 0.0, 1.0);
    float pProg = clamp(progress, 0.0, 1.0);
    float collapse = (pProg > 1e-5) ? pow(pProg, 1.45) : 0.0;

    float2 halfSize = cardSize * 0.5;
    float halfW = max(1.0, halfSize.x);
    float halfH = max(1.0, halfSize.y);

    // 1. Масштаб: уменьшается при приближении к крестику и плавно сжимается в точку при отпускании
    float dragScale = mix(1.0, 0.58, pPull);
    float currentScale = max(0.03, mix(dragScale, 0.03, collapse));

    // Локальные координаты относительно текущего инерционного центра карточки
    float2 rel = (position - renderCenter) / currentScale;

    // 2. Упругое вытягивание вдоль вектора скорости (реальная инерция броска, сохранение площади)
    float speed = length(velocity);
    float speedNorm = clamp(speed / 1500.0, 0.0, 1.0);
    if (speed > 20.0) {
        float2 vDir = velocity / speed;
        float2 vPerp = float2(-vDir.y, vDir.x);
        float stretch = 1.0 + speedNorm * (0.06 + collapse * 0.16);
        float alongV = dot(rel, vDir);
        float perpV = dot(rel, vPerp);
        rel = vDir * (alongV / stretch) + vPerp * (perpV * sqrt(stretch));
    }

    // 3. Классическое Genie-сужение (строго без вращения!): сужается край, ближайший к крестику
    float2 toSink = sinkPos - renderCenter;
    float verticalSep = clamp(abs(toSink.y) / max(1.0, halfH * 0.9), 0.0, 1.0);
    float signY = (toSink.y >= 0.0) ? 1.0 : -1.0;

    // ny = 0 у дальнего от крестика края, 1 у ближнего к крестику края
    float rawNy = clamp((rel.y + halfH) / (2.0 * halfH), 0.0, 1.0);
    float edgeT = (signY > 0.0) ? rawNy : (1.0 - rawNy);
    float sCurve = edgeT * edgeT * (3.0 - 2.0 * edgeT);

    float genieStrength = (pPull * 0.55 + collapse * 0.85) * (0.35 + 0.65 * verticalSep);

    // Смещение сужающегося края горизонтально в сторону sinkPos.x
    float shiftX = clamp(toSink.x / max(0.25, currentScale), -halfW * 1.15, halfW * 1.15)
        * (pPull * 0.28 + collapse * 0.55) * sCurve;

    // Плавное сужение ширины к горлышку + лёгкая тяга ближнего края навстречу сфере
    float invWidth = 1.0 / max(0.30, 1.0 - genieStrength * 0.56 * sCurve);
    float srcLocalX = (rel.x - shiftX) * invWidth;
    float srcLocalY = rel.y - signY * (pPull * 0.11 + collapse * 0.22) * halfH * sCurve * verticalSep;

    // При нахождении строго поверх крестика (verticalSep мал) добавляем мягкое симметричное линзирование
    float radialPinch = (1.0 - verticalSep) * (pPull * 0.14 + collapse * 0.30);
    float2 localPos = float2(srcLocalX, srcLocalY);
    if (radialPinch > 0.001) {
        float nr = length(localPos) / max(1.0, length(halfSize));
        localPos *= (1.0 + radialPinch * exp(-nr * 1.8));
    }

    float2 srcPos = sourceCenter + localPos;

    // Быстрый отсев пикселей далеко за пределами скруглённой карточки
    float sdCenter = sdRoundedBox(localPos, halfSize, cornerRadius);
    if (sdCenter > 24.0) {
        return half4(0.0h);
    }

    // 4. Мягкий направленный motion blur вдоль движения / притяжения + деликатная дисперсия краёв
    float2 pullDir = (length(toSink) > 1.0) ? normalize(toSink) : float2(0.0, 1.0);
    float2 motionDir = (speed > 40.0) ? normalize(mix(pullDir, velocity / speed, 0.72)) : pullDir;
    float blurPx = (pPull * 2.2 + collapse * 15.0 + speedNorm * (pPull * 3.0 + collapse * 11.0));
    float chromaPx = (pPull * 1.0 + collapse * 3.6) * clamp(sCurve * 0.8 + 0.2, 0.0, 1.0);
    float2 chromaVec = motionDir * chromaPx;

    half3 accumRGB = half3(0.0h);
    half accumA = 0.0h;

    for (int i = 0; i < 5; ++i) {
        float2 qLocal = localPos + motionDir * (kGenieOffsets[i] * blurPx);
        float w = kGenieWeights[i];

        float2 qR = qLocal + chromaVec;
        float2 qB = qLocal - chromaVec;

        float mR = 1.0 - smoothstep(-1.0, 1.0, sdRoundedBox(qR, halfSize, cornerRadius));
        float mG = 1.0 - smoothstep(-1.0, 1.0, sdRoundedBox(qLocal, halfSize, cornerRadius));
        float mB = 1.0 - smoothstep(-1.0, 1.0, sdRoundedBox(qB, halfSize, cornerRadius));

        if (mR + mG + mB <= 0.001) {
            continue;
        }

        half4 sR = layer.sample(sourceCenter + qR) * half(mR);
        half4 sG = layer.sample(sourceCenter + qLocal) * half(mG);
        half4 sB = layer.sample(sourceCenter + qB) * half(mB);

        half sampleA = max(sG.a, max(sR.a, sB.a));
        half3 sampleRGB = min(half3(sR.r, sG.g, sB.b), half3(sampleA));

        accumRGB += sampleRGB * half(w);
        accumA += sampleA * half(w);
    }

    if (accumA <= 0.001h) {
        return half4(0.0h);
    }

    // Деликатный светлый блик преломления по кромке сужающегося стекла
    float edgeBand = 1.0 - smoothstep(0.0, 2.6, abs(sdCenter));
    half rimGlow = half(edgeBand * (pPull * 0.08 + collapse * 0.24) * (0.3 + 0.7 * sCurve));
    accumRGB = min(accumRGB + half3(rimGlow) * accumA, half3(accumA));

    half finalFade = half(1.0 - smoothstep(0.72, 0.98, pProg));
    return half4(accumRGB * finalFade, accumA * finalFade);
}
