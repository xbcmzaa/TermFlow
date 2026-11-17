// Phase 9：页签栏液态玻璃透镜的折射着色器。
//
// 系统 glassEffect 只做采样 + 模糊 + 染色，不做像素位移；想要「透镜把下面的
// 文字/描边掰弯」的效果，只能由我们自己位移**玻璃下面的内容层**：
// 对圆角矩形（透镜）内部的像素，沿最近的边界法线把采样点往透镜外侧推，
// 越靠近边缘推得越多。玻璃材质本身仍交给系统，着色器只负责让玻璃后面
// 有「值得折射的东西」。

#include <metal_stdlib>
using namespace metal;

// 圆角矩形的有符号距离场：内部为负值，外部为正值。
static float roundedRectSDF(float2 p, float2 halfSize, float radius) {
    float2 q = abs(p) - halfSize + radius;
    return length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - radius;
}

// 透镜折射：透镜矩形外的像素原样返回，矩形内越靠近边缘位移越大。
// lensRect     透视镜在本视图坐标系内的 (x, y, w, h)，单位 pt
// cornerRadius 与透镜形状一致的圆角半径
// edgeWidth    发生折射的边缘厚度（pt）
// bend         边缘处的最大采样位移（pt），必须 <= maxSampleOffset
[[ stitchable ]]
float2 lensWarp(float2 position,
                float4 lensRect,
                float cornerRadius,
                float edgeWidth,
                float bend) {
    float2 halfSize = max(lensRect.zw, float2(1.0)) * 0.5;
    float2 local = position - (lensRect.xy + halfSize);
    float distance = roundedRectSDF(local, halfSize, cornerRadius);
    if (distance > 0.0) {
        return position;
    }

    // 边缘处为 1，向透镜内部迅速衰减到 0（二次曲线，避免出现可见的接缝）
    float t = clamp(-distance / max(edgeWidth, 0.5), 0.0, 1.0);
    float falloff = (1.0 - t) * (1.0 - t);

    // 边界法线：用 SDF 的有限差分梯度，直边与圆角都能得到正确方向
    const float e = 0.5;
    float2 gradient = float2(
        roundedRectSDF(local + float2(e, 0.0), halfSize, cornerRadius)
            - roundedRectSDF(local - float2(e, 0.0), halfSize, cornerRadius),
        roundedRectSDF(local + float2(0.0, e), halfSize, cornerRadius)
            - roundedRectSDF(local - float2(0.0, e), halfSize, cornerRadius));
    float gradientLength = length(gradient);
    float2 normal = gradientLength > 1e-5 ? gradient / gradientLength : float2(1.0, 0.0);

    return position + normal * (falloff * bend);
}
