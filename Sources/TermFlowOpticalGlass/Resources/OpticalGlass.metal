// TF-LIQUID-GLASS-02：Liquid Glass 光学着色器
//
// 系统 glassEffect 只做「采样 + 模糊 + 染色」，不做像素位移、也不暴露边缘光照参数。
// 想要真正的透镜感，只能由我们自己补两层逐像素处理：
//
//  1. opticalLensWarp —— distortionEffect：位移玻璃**下方**的内容层
//     · 边缘带：采样点沿边界法线向外推（玻璃边缘的曲面压缩）
//     · 中心区：采样点向中心收（局部放大），两者用 SDF 深度平滑混合
//
//  2. opticalRim —— layerEffect：只输出一圈窄边缘光
//     · 亮度由该点法线与「上方来光」夹角决定，圆角处自然连续
//     · 不采样图层内容，因此不会把系统玻璃材质压平
//
// 两个着色器都只在运动中 / 操作中启用；静止时不产生任何逐像素计算。

#include <SwiftUI/SwiftUI_Metal.h>
#include <metal_stdlib>
using namespace metal;

// 圆角矩形有符号距离场：内部为负值，外部为正值
static float opticalRoundedRectSDF(float2 p, float2 halfSize, float radius) {
    float2 q = abs(p) - halfSize + radius;
    return length(max(q, float2(0.0))) + min(max(q.x, q.y), 0.0) - radius;
}

// 边界法线：SDF 的有限差分梯度，直边与圆角都正确
static float2 opticalSDFNormal(float2 local, float2 halfSize, float radius) {
    const float e = 0.5;
    float2 gradient = float2(
        opticalRoundedRectSDF(local + float2(e, 0.0), halfSize, radius)
            - opticalRoundedRectSDF(local - float2(e, 0.0), halfSize, radius),
        opticalRoundedRectSDF(local + float2(0.0, e), halfSize, radius)
            - opticalRoundedRectSDF(local - float2(0.0, e), halfSize, radius));
    float length2 = length(gradient);
    return length2 > 1e-5 ? gradient / length2 : float2(0.0, -1.0);
}

// 折射：透镜外原样返回，透镜内叠加「边缘外推 + 中心放大」。
// lensRect        透镜在本视图坐标系内的 (x, y, w, h)，单位 pt
// cornerRadius    与透镜形状一致的圆角半径
// edgeBand        发生边缘折射的带宽（pt）
// edgeBend        边缘最大外推位移（pt），与 maxSampleOffset 对应
// magnification   中心放大倍率（>= 1）
[[ stitchable ]]
float2 opticalLensWarp(float2 position,
                       float4 lensRect,
                       float cornerRadius,
                       float edgeBand,
                       float edgeBend,
                       float magnification) {
    float2 halfSize = max(lensRect.zw, float2(1.0)) * 0.5;
    float2 center = lensRect.xy + halfSize;
    float2 local = position - center;
    float distance = opticalRoundedRectSDF(local, halfSize, cornerRadius);
    if (distance > 0.0) {
        return position;
    }

    // 边缘带：贴边处位移最大，向内二次衰减（避免出现可见接缝）
    float band = clamp(-distance / max(edgeBand, 0.5), 0.0, 1.0);
    float bendFalloff = (1.0 - band) * (1.0 - band);
    float2 normal = opticalSDFNormal(local, halfSize, cornerRadius);
    float2 offset = normal * (bendFalloff * edgeBend);

    // 中心区：采样点向中心收 → 背景被局部放大；边缘带内自动淡出，与上面的外推连续衔接
    float inner = clamp((-distance - edgeBand) / max(edgeBand, 1.0), 0.0, 1.0);
    inner = inner * inner * (3.0 - 2.0 * inner);
    float scale = max(magnification, 1.0);
    offset += local * (1.0 / scale - 1.0) * inner;

    return position + offset;
}

// 边缘厚度：一圈带方向性的窄光。
// rimBand / rimHighlight / rimShade 控制宽度与强度；lightVerticality 控制光从正上方来多少。
[[ stitchable ]]
half4 opticalRim(float2 position,
                 SwiftUI::Layer layer,
                 float4 lensRect,
                 float cornerRadius,
                 float rimBand,
                 half4 topColor,
                 half4 bottomColor,
                 float topStrength,
                 float bottomStrength,
                 float lightVerticality) {
    float2 halfSize = max(lensRect.zw, float2(1.0)) * 0.5;
    float2 local = position - (lensRect.xy + halfSize);
    float distance = opticalRoundedRectSDF(local, halfSize, cornerRadius);
    if (distance > 0.0) {
        return half4(0.0);
    }

    // 只有靠近边界的一圈参与，向内快速淡出
    float depth = -distance;
    float band = 1.0 - smoothstep(0.0, max(rimBand, 0.5), depth);
    band = pow(band, 1.8);
    if (band <= 0.001) {
        return half4(0.0);
    }

    // 方向性：法线朝上 → 顶部受光；朝下 → 只留一点反射
    float2 normal = opticalSDFNormal(local, halfSize, cornerRadius);
    float top = clamp(-normal.y, 0.0, 1.0);
    // 左右两侧按 lightVerticality 保留一部分亮度，避免边缘中断
    float side = 1.0 - top - clamp(normal.y, 0.0, 1.0);
    float sideWeight = side * (1.0 - lightVerticality) * 0.6;
    float topWeight = top * lightVerticality + sideWeight;
    float bottomWeight = clamp(normal.y, 0.0, 1.0) * lightVerticality + sideWeight;

    float weight = topWeight + bottomWeight;
    float3 color = (float3(topColor.rgb) * topWeight + float3(bottomColor.rgb) * bottomWeight)
        / max(weight, 1e-4);
    float strength = (topStrength * topWeight + bottomStrength * bottomWeight) / max(weight, 1e-4);
    float alpha = band * clamp(strength, 0.0, 1.0);
    return half4(half3(color * alpha), half(alpha));
}
