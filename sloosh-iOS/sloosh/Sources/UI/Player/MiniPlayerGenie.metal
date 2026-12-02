#include <metal_stdlib>
using namespace metal;

struct GenieVertexIn {
    float2 gridUV [[attribute(0)]]; // u, v in [0, 1]
};

struct GenieUniforms {
    float4 uvRect;           // (originU, originV, sizeU, sizeV) для resizeAspectFill (offset 0, align 16)
    float2 viewportSize;     // размер холста в points (offset 16)
    float2 cardCenter;       // текущий центр карточки (с инерцией) в points (offset 24)
    float2 cardSize;         // ширина x высота карточки в points (offset 32)
    float2 sinkPos;          // цель всасывания (центр сферы ×) в points (offset 40)
    float2 topInertiaOffset; // инерционное смещение хвоста при движении/броске (offset 48)
    float cornerRadius;      // offset 56
    float curveProgress;     // 0...1 — изгиб в S-воронку (offset 60)
    float slideProgress;     // 0...1 — перетекание кадра внутрь цели (offset 64)
    float globalScale;       // плавное общее масштабирование без скачков (offset 68)
    float sinkWidth;         // ширина горлышка (offset 72)
    float alpha;             // offset 76
    float hasTexture;        // offset 80
    float isTopSink;         // зарезервировано для совместимости uniform-буфера (offset 84)
};

struct GenieVertexOut {
    float4 position [[position]];
    float2 localUV;          // исходные 0...1 координаты внутри карточки (для SDF-скругления)
    float curveIntensity;    // степень сжатия в воронке для мягкого оптического блика
};

/// Безсингулярная и строго монотонная 2D Genie-деформация (принцип Apple BCGenieEffect):
/// - Продольная проекция на ось `cardCenter -> sinkPos` гарантирует `zTail <= zNose` на любом
///   расстоянии (включая полное перекрытие карты со сферой `×`): треугольники никогда не выворачиваются
///   и не складываются гармошкой.
/// - Поперечное сужение вдоль кубической S-кривой всегда остаётся строго положительным (`perpScale >= 0.05`).
vertex GenieVertexOut miniPlayerGenieVertex(
    GenieVertexIn in [[stage_in]],
    constant GenieUniforms &u [[buffer(1)]]
) {
    GenieVertexOut out;
    (void)u.isTopSink;

    float2 centeredUV = in.gridUV - 0.5;
    float2 scaledHalf = max(float2(1.0), u.cardSize * 0.5 * u.globalScale);
    float2 localPt = centeredUV * (scaledHalf * 2.0);

    float2 delta = u.sinkPos - u.cardCenter;
    float distSq = dot(delta, delta);
    float dist = sqrt(distSq);
    // Мягкая регуляризация (+ 1600 = 40pt²): обнуляет направленность без скачков в центре цели
    float2 dir = delta * rsqrt(distSq + 1600.0);
    float dLen = clamp(length(dir), 0.0, 1.0);
    float2 unitDir = (dLen > 1e-4) ? (dir / dLen) : float2(0.0, 1.0);
    float2 unitPerp = float2(-unitDir.y, unitDir.x);

    float maxExtent = scaledHalf.x * abs(unitDir.x) + scaledHalf.y * abs(unitDir.y);
    float localLong = dot(localPt, unitDir);
    float localPerp = dot(localPt, unitPerp);

    // Строго возрастающий параметр [0, 1]: 0 — дальний хвост, 1 — нос у сферы ×
    float tRaw = clamp(0.5 + 0.5 * (localLong / max(1.0, maxExtent)), 0.0, 1.0);
    float edgeT = mix(0.5, tRaw, dLen);
    float sCurve = edgeT * edgeT * (3.0 - 2.0 * edgeT);

    float curveP = clamp(u.curveProgress, 0.0, 1.0);
    float slideP = clamp(u.slideProgress, 0.0, 1.0);

    // 1. Поперечное сужение горлышка вдоль кубической S-кривой (строго > 0, без выворота сетки)
    float minNeckFactor = clamp(u.sinkWidth / max(1.0, min(u.cardSize.x, u.cardSize.y)), 0.05, 0.35);
    float neckCompress = clamp(curveP * (0.66 * (1.0 - minNeckFactor)) + slideP * 0.31, 0.0, 0.94);
    float perpScale = max(0.04, 1.0 - neckCompress * sCurve);

    // 2. Монотонный поток к sinkPos: dot(cardCenter - sinkPos, unitDir) == -dist <= 0 всегда,
    //    поэтому zTail = (-dist - maxExtent) * (1 - trailFlow) <= zNose = (-dist + maxExtent) * (1 - leadFlow)
    float trailFlowDir = pow(slideP, 1.75);
    float leadFlowDir = min(1.0, slideP * 1.38 + curveP * 0.14);
    float centerFlow = slideP;
    float trailFlow = mix(centerFlow, trailFlowDir, dLen);
    float leadFlow = mix(centerFlow, leadFlowDir, dLen);

    float zTail = (-dist - maxExtent) * (1.0 - trailFlow);
    float zNose = (-dist + maxExtent) * (1.0 - leadFlow);
    float warpedLong = mix(zTail, zNose, tRaw);

    float radialShrink = 1.0 - (curveP * 0.18 + slideP * 0.72) * (1.0 - dLen);
    float tailTighten = 1.0 - trailFlow * 0.45;
    float warpedPerp = localPerp * perpScale * radialShrink * tailTighten;

    float2 warpedPoint = u.sinkPos + unitDir * warpedLong + unitPerp * warpedPerp;

    // Инерция широкого хвоста: затухает к передней кромке и к концу всасывания
    float tailWeight = (1.0 - sCurve) * (1.0 - trailFlowDir);
    warpedPoint += u.topInertiaOffset * tailWeight;

    float2 ndc = float2(
        (warpedPoint.x / max(1.0, u.viewportSize.x)) * 2.0 - 1.0,
        1.0 - (warpedPoint.y / max(1.0, u.viewportSize.y)) * 2.0
    );

    out.position = float4(ndc, 0.0, 1.0);
    out.localUV = in.gridUV;
    out.curveIntensity = sCurve * curveP * dLen;
    return out;
}

static inline float sdRoundedBox(float2 p, float2 b, float r) {
    float2 q = abs(p) - b + r;
    return min(max(q.x, q.y), 0.0) + length(max(q, 0.0)) - r;
}

fragment half4 miniPlayerGenieFragment(
    GenieVertexOut in [[stage_in]],
    constant GenieUniforms &u [[buffer(1)]],
    texture2d<half> videoTex [[texture(0)]]
) {
    constexpr sampler linearSampler(coord::normalized, address::clamp_to_edge, filter::linear);

    float2 halfBox = u.cardSize * 0.5;
    float2 p = (in.localUV - 0.5) * u.cardSize;
    float sd = sdRoundedBox(p, halfBox, u.cornerRadius);
    // Ограничиваем fwidth сверху (<= 2.25pt), чтобы сильное сжатие горлышка не "съедало" края
    float aa = clamp(fwidth(sd), 0.75, 2.25);
    float mask = 1.0 - smoothstep(-aa, aa, sd);

    if (mask <= 0.001) {
        discard_fragment();
    }

    half3 rgb = half3(0.08h, 0.08h, 0.09h);
    if (u.hasTexture > 0.5) {
        float2 sampleUV = u.uvRect.xy + in.localUV * u.uvRect.zw;
        rgb = videoTex.sample(linearSampler, sampleUV).rgb;
    }

    // Деликатный светлый блик преломления по кромке горлышка
    float edgeHighlight = (1.0 - smoothstep(0.0, clamp(aa * 2.2, 2.0, 4.5), abs(sd))) * in.curveIntensity * 0.14;
    rgb = min(rgb + half3(half(edgeHighlight)), half3(1.0h));

    // Лёгкая глубина по мере входа в сферу закрытия
    float depthFade = mix(1.0, 0.85, clamp(u.slideProgress * in.curveIntensity, 0.0, 1.0));
    rgb *= half(depthFade);

    half a = half(mask * u.alpha);
    return half4(rgb * a, a);
}
