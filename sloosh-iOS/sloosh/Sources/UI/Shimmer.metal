#include <metal_stdlib>
using namespace metal;

[[ stitchable ]] half4 shimmerEffect(float2 position, half4 color, float time, float2 size) {
    if (color.a <= 0.001h || size.x <= 1.0 || size.y <= 1.0) {
        return color;
    }

    float angle = 0.42;
    float spread = 0.34;
    float speed = 0.58;

    float2 uv = position / size;
    float x = uv.x * cos(angle) - uv.y * sin(angle);
    float offset = fract(time * speed) * 2.8 - 0.9;

    float distance = abs(x - offset);
    float intensity = 1.0 - smoothstep(0.0, spread, distance);

    // Calm, refined pearlescent sweep preserving premultiplied alpha
    half3 shine = half3(0.22h, 0.23h, 0.26h) * half(intensity) * color.a;
    return half4(
        clamp(color.r + shine.r, 0.0h, color.a),
        clamp(color.g + shine.g, 0.0h, color.a),
        clamp(color.b + shine.b, 0.0h, color.a),
        color.a
    );
}
