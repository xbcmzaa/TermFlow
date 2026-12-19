import SwiftUI
import Foundation

// MARK: - TF-LIQUID-GLASS-02：Liquid Glass 透镜组件
//
// 分层职责（按渲染成本从低到高）：
//   1. 玻璃容器        —— 调用方决定要不要套 `GlassEffectContainer`（系统液态玻璃的合并语义）
//   2. 玻璃主体        —— 系统 `glassEffect`（macOS 26+）/ `.thinMaterial`（更低调回退）
//   3. 透镜折射        —— 作用在玻璃**下方**的内容层（见 OpticalGlassRefractionModifier）
//   4. 边缘厚度        —— 独立一层的边缘光（Metal layerEffect）
//   5. 表面反射        —— 一层低频、带方向的渐变（不覆盖玻璃内部背景）
//   6. 动态形变        —— `OpticalGlassDeformer` 输出的拉伸量落到几何上（本组件只消费结果）
//   7. 明暗适配        —— `OpticalGlassParameters.dark / .light` 两套参数，组件不写死颜色

/// 一块 Liquid Glass 透镜。
///
/// 只负责"画玻璃"：位置、尺寸、形变量都由调用方逐帧给出，组件本身不持有动画状态。
public struct OpticalGlassLens: View {
    /// 形变之后的几何（绝对坐标）
    public var geometry: OpticalGlassGeometry
    public var parameters: OpticalGlassParameters
    public var phase: OpticalGlassPhase
    /// 降低透明度（系统辅助功能）→ 不画玻璃与边缘光
    public var reduceTransparency: Bool
    /// 表面反射偏移（-1…1，跟随速度）
    public var sheenShift: CGFloat
    /// 触点位置（0…1，相对透镜矩形）；为空则不画接触光
    public var contactPoint: UnitPoint?
    /// 触点光强度倍率（0…1，由按压弹簧驱动）
    public var contactStrength: Double
    /// 显现时机：交互显现时静止阶段不绘制玻璃，由宿主保留原状态
    public var appearance: QyinGlassAppearance
    /// 减少动态效果：不画接触光与方向高光
    public var reduceMotion: Bool

    public init(geometry: OpticalGlassGeometry,
                parameters: OpticalGlassParameters,
                phase: OpticalGlassPhase = .resting,
                reduceTransparency: Bool = false,
                sheenShift: CGFloat = 0,
                contactPoint: UnitPoint? = nil,
                contactStrength: Double = 1,
                appearance: QyinGlassAppearance = .persistent,
                reduceMotion: Bool = false) {
        self.geometry = geometry
        self.parameters = parameters
        self.phase = phase
        self.reduceTransparency = reduceTransparency
        self.sheenShift = sheenShift
        self.contactPoint = contactPoint
        self.contactStrength = contactStrength
        self.appearance = appearance
        self.reduceMotion = reduceMotion
    }

    private var resolved: OpticalGlassParameters {
        parameters.resolved(for: phase)
    }

    private var isVisible: Bool {
        geometry.rect.width > 1 && geometry.rect.height > 1
    }

    private var showsGlass: Bool {
        appearance == .persistent || phase != .resting
    }

    private var surfaceOpacity: Double {
        guard resolved.surfaceOpacity.isFinite else { return 1 }
        return min(1, max(0, resolved.surfaceOpacity))
    }

    private var localShape: OpticalGlassShape {
        let rect = geometry.rect
        return OpticalGlassShape(
            rect: CGRect(origin: .zero, size: rect.size),
            cornerRadius: geometry.cornerRadius)
    }

    public var body: some View {
        ZStack(alignment: .topLeading) {
            if isVisible && !reduceTransparency && showsGlass {
                shadowLayer
                    .opacity(surfaceOpacity)
                Group {
                    glassLayer
                    ambientTintLayer
                    rimLayer
                    sheenLayer
                    glintLayer
                    contactLayer
                }
                .opacity(surfaceOpacity)
            }
        }
        .allowsHitTesting(false)
    }

    // MARK: 玻璃下方的投影
    //
    // 单独画在玻璃外面：直接给玻璃挂 shadow 会让系统材质离屏合成，折射会塌掉。

    private var shadowLayer: some View {
        OpticalGlassShape(geometry: geometry)
            .fill(Color.black.opacity(0.001))
            .shadow(color: .black.opacity(resolved.shadowOpacity),
                    radius: resolved.shadowRadius,
                    y: resolved.shadowOffsetY)
    }

    // MARK: 玻璃主体

    @ViewBuilder
    private var glassLayer: some View {
        let shape = OpticalGlassShape(geometry: geometry)
        if #available(macOS 26.0, *) {
            Color.clear
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .glassEffect(glassValue, in: shape)
        } else {
            shape.fill(.thinMaterial)
        }
    }

    @available(macOS 26.0, *)
    private var glassValue: Glass {
        var glass: Glass = resolved.material == .clear ? .clear : .regular
        if resolved.tintOpacity > 0.0001 {
            glass = glass.tint(resolved.tintColor.opacity(resolved.tintOpacity))
        }
        if phase.isEngaged {
            glass = glass.interactive()
        }
        return glass
    }

    // MARK: 边缘厚度

    @ViewBuilder
    private var rimLayer: some View {
        if OpticalGlassShaderLibrary.isAvailable {
            OpticalGlassShape(geometry: geometry)
                .fill(Color.white)
                .opticalGlassRim(geometry: geometry, parameters: resolved)
        }
    }

    // MARK: 环境色（青音反光档位）

    @ViewBuilder
    private var ambientTintLayer: some View {
        if resolved.ambientTintOpacity > 0.0001 {
            OpticalGlassShape(geometry: geometry)
                .fill(resolved.ambientTintColor.opacity(resolved.ambientTintOpacity))
        }
    }

    // MARK: 表面反射

    @ViewBuilder
    private var sheenLayer: some View {
        if resolved.sheenOpacity > 0.0001 {
            let rect = geometry.rect
            sheenGradient
                .frame(width: rect.width, height: rect.height)
                .clipShape(localShape)
                .offset(x: rect.minX, y: rect.minY)
        }
    }

    private var sheenGradient: some View {
        let parameters = resolved
        let peak = parameters.sheenOpacity
        let reach = max(min(parameters.sheenReach, 0.95), 0.1)
        let shift = max(min(sheenShift, 1), -1)
        let startX = 0.28 + 0.18 * shift
        let endX = 0.72 + 0.18 * shift
        return LinearGradient(
            stops: [
                .init(color: .white.opacity(peak), location: 0),
                .init(color: .white.opacity(peak * 0.55), location: reach * 0.55),
                .init(color: .white.opacity(0), location: reach)
            ],
            startPoint: UnitPoint(x: startX, y: 0),
            endPoint: UnitPoint(x: endX, y: 1)
        )
    }

    // MARK: 方向性高光（crystal 档位）

    @ViewBuilder
    private var glintLayer: some View {
        if !reduceMotion && resolved.glintOpacity > 0.0001 && resolved.glintWidth > 0.01 {
            let rect = geometry.rect
            glintGradient
                .frame(width: rect.width, height: rect.height)
                .clipShape(localShape)
                .offset(x: rect.minX, y: rect.minY)
        }
    }

    private var glintGradient: some View {
        let parameters = resolved
        let peak = max(0, min(0.5, parameters.glintOpacity))
        let shift = max(min(sheenShift, 1), -1)
        let half = max(0.04, parameters.glintWidth) * 0.5
        let center = min(1 - half, max(half, 0.46 + 0.10 * shift))
        let outer = min(1, center + half * 2)
        let outerStart = max(0, center - half * 2)
        return LinearGradient(
            stops: [
                .init(color: .white.opacity(0), location: outerStart),
                .init(color: .white.opacity(peak * 0.28), location: max(outerStart, center - half)),
                .init(color: .white.opacity(peak), location: center),
                .init(color: .white.opacity(peak * 0.28), location: min(outer, center + half)),
                .init(color: .white.opacity(0), location: outer)
            ],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    // MARK: 接触光（soft / subtle / crystal 的触点局部提亮）

    @ViewBuilder
    private var contactLayer: some View {
        if !reduceMotion,
           let point = contactPoint,
           resolved.contactHighlight > 0.0001,
           contactStrength > 0.0001 {
            let rect = geometry.rect
            let peak = max(0, min(1, resolved.contactHighlight * contactStrength))
            let radius = max(8, min(rect.width, rect.height) * max(0.1, resolved.contactRadius))
            RadialGradient(
                stops: [
                    .init(color: .white.opacity(peak), location: 0),
                    .init(color: .white.opacity(peak * 0.35), location: 0.45),
                    .init(color: .white.opacity(0), location: 1)
                ],
                center: UnitPoint(x: min(1, max(0, point.x)), y: min(1, max(0, point.y))),
                startRadius: 0,
                endRadius: radius
            )
            .frame(width: rect.width, height: rect.height)
            .clipShape(localShape)
            .offset(x: rect.minX, y: rect.minY)
        }
    }
}

// MARK: - 玻璃容器

/// 玻璃容器：macOS 26 起交给系统 `GlassEffectContainer` 合并材质，
/// 更低版本直接透传（内容仍然由 `.thinMaterial` 回退绘制）。
public struct OpticalGlassContainer<Content: View>: View {
    public var spacing: CGFloat
    @ViewBuilder public var content: () -> Content

    public init(spacing: CGFloat = 0, @ViewBuilder content: @escaping () -> Content) {
        self.spacing = spacing
        self.content = content
    }

    public var body: some View {
        if #available(macOS 26.0, *) {
            GlassEffectContainer(spacing: spacing, content: content)
        } else {
            content()
        }
    }
}
