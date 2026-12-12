import SwiftUI
import Foundation

// MARK: - TF-LIQUID-GLASS-02：着色器桥接
//
// 只做三件事：把参数翻译成 Shader 调用、算出精确的 maxSampleOffset、在 metallib 缺失时
// 整体禁用（宁可什么都不做，也不能让内容层消失或退回错误结果）。

/// 着色器可用性：随包分发的 default.metallib 存在才启用。
///
/// 注意：`Bundle.module` 一定存在，metallib 可能因为打包裁剪而缺失；
/// 渲染失败时调用方必须能回退到原生玻璃材质（这里返回 false 即可）。
public enum OpticalGlassShaderLibrary {
    public nonisolated(unsafe) static let isAvailable: Bool = Bundle.module
        .url(forResource: "default", withExtension: "metallib") != nil

    public static var shaderLibrary: ShaderLibrary {
        ShaderLibrary.bundle(Bundle.module)
    }
}

// MARK: - 折射

/// 把内容层按透镜形状做位移（边缘外推 + 中心放大）。
///
/// 应用于**玻璃下方**的兄弟图层：页签栏底板、页签文字、展示台背景等。
/// 玻璃材质本身不参与位移，仍由系统 `glassEffect` 提供。
public struct OpticalGlassRefractionModifier: ViewModifier {
    public var geometry: OpticalGlassGeometry
    public var parameters: OpticalGlassParameters
    public var isEnabled: Bool

    public init(geometry: OpticalGlassGeometry,
                parameters: OpticalGlassParameters,
                isEnabled: Bool) {
        self.geometry = geometry
        self.parameters = parameters
        self.isEnabled = isEnabled
    }

    private var isActive: Bool {
        isEnabled && parameters.refractionEnabled && OpticalGlassShaderLibrary.isAvailable
            && geometry.rect.width > 1 && geometry.rect.height > 1
    }

    /// 着色器可能产生的最大位移：边缘外推 + 中心放大在角点的最大收缩量
    private var maxSampleOffset: CGSize {
        let rect = geometry.rect
        let halfWidth = rect.width / 2
        let halfHeight = rect.height / 2
        let diagonal = (halfWidth * halfWidth + halfHeight * halfHeight).squareRoot()
        let magnification = max(parameters.refractionMagnification, 1)
        let magOffset = diagonal * (1 - 1 / magnification)
        let bound = parameters.refractionBend + magOffset + 0.5
        return CGSize(width: bound, height: bound)
    }

    public func body(content: Content) -> some View {
        content.distortionEffect(
            OpticalGlassShaderLibrary.shaderLibrary.opticalLensWarp(
                .float4(geometry.rect.minX, geometry.rect.minY,
                        geometry.rect.width, geometry.rect.height),
                .float(geometry.cornerRadius),
                .float(parameters.refractionEdgeBand),
                .float(parameters.refractionBend),
                .float(parameters.refractionMagnification)
            ),
            maxSampleOffset: maxSampleOffset,
            isEnabled: isActive
        )
    }
}

// MARK: - 边缘厚度

/// 只输出一圈带方向性的边缘光（顶部亮、底部弱），圆角处连续。
///
/// 必须挂在**独立的一层**上，不要挂在系统玻璃上：系统材质被额外滤镜包裹会离屏合成，
/// 玻璃的折射会塌掉。
public struct OpticalGlassRimModifier: ViewModifier {
    public var geometry: OpticalGlassGeometry
    public var parameters: OpticalGlassParameters
    public var isEnabled: Bool

    public init(geometry: OpticalGlassGeometry,
                parameters: OpticalGlassParameters,
                isEnabled: Bool) {
        self.geometry = geometry
        self.parameters = parameters
        self.isEnabled = isEnabled
    }

    private var isActive: Bool {
        isEnabled && OpticalGlassShaderLibrary.isAvailable
            && geometry.rect.width > 1 && geometry.rect.height > 1
            && (parameters.rimHighlight > 0.001 || parameters.rimShade > 0.001)
    }

    public func body(content: Content) -> some View {
        content.layerEffect(
            OpticalGlassShaderLibrary.shaderLibrary.opticalRim(
                .float4(geometry.rect.minX, geometry.rect.minY,
                        geometry.rect.width, geometry.rect.height),
                .float(geometry.cornerRadius),
                .float(parameters.rimBand),
                .color(parameters.rimTopColor),
                .color(parameters.rimBottomColor),
                .float(parameters.rimHighlight),
                .float(parameters.rimShade),
                .float(parameters.rimLightVerticality)
            ),
            maxSampleOffset: .zero,
            isEnabled: isActive
        )
    }
}

public extension View {
    /// 玻璃下方内容层的折射（边缘外推 + 中心局部放大）
    func opticalGlassRefraction(geometry: OpticalGlassGeometry,
                                parameters: OpticalGlassParameters,
                                isEnabled: Bool = true) -> some View {
        modifier(OpticalGlassRefractionModifier(geometry: geometry,
                                                parameters: parameters,
                                                isEnabled: isEnabled))
    }

    /// 玻璃边缘厚度（逐像素光照，不采样图层内容）
    func opticalGlassRim(geometry: OpticalGlassGeometry,
                         parameters: OpticalGlassParameters,
                         isEnabled: Bool = true) -> some View {
        modifier(OpticalGlassRimModifier(geometry: geometry,
                                         parameters: parameters,
                                         isEnabled: isEnabled))
    }
}
