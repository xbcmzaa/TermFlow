import SwiftUI
import Foundation

// MARK: - TF-LIQUID-GLASS-02：几何与形变
//
// 几何使用「绝对坐标矩形 + 显式圆角」：形状始终铺满父视图，只按记录的矩形出轮廓。
// 这样玻璃每帧平移 / 形变都不重建视图层级，也不会触发父容器的重新布局。

/// 一块玻璃透镜的几何：容器坐标空间里的矩形 + 圆角半径。
public struct OpticalGlassGeometry: Equatable, Sendable {
    public var rect: CGRect
    public var cornerRadius: CGFloat

    public init(rect: CGRect, cornerRadius: CGFloat) {
        self.rect = rect
        self.cornerRadius = cornerRadius
    }

    public static let zero = OpticalGlassGeometry(rect: .zero, cornerRadius: 0)

    /// 居中缩放（形变用）
    public func insetBy(dx: CGFloat, dy: CGFloat) -> OpticalGlassGeometry {
        let rect = self.rect.insetBy(dx: dx, dy: dy)
        return OpticalGlassGeometry(rect: rect, cornerRadius: cornerRadius)
    }

    /// 外扩（操作态玻璃泡比闲置态更大）
    public func expandedBy(dx: CGFloat, dy: CGFloat) -> OpticalGlassGeometry {
        insetBy(dx: -dx, dy: -dy)
    }
}

/// 圆角矩形轮廓（圆角用三次贝塞尔近似四分之一圆）。
///
/// 与折射 / 边缘着色器共用同一个矩形与半径，保证「画出来的形状」和「算出来的光学」严格一致。
public struct OpticalGlassShape: Shape, InsettableShape {
    public var geometry: OpticalGlassGeometry

    /// 三次贝塞尔近似四分之一圆的控制点比例
    private static let kappa: CGFloat = 0.5522847498307936

    public init(geometry: OpticalGlassGeometry) {
        self.geometry = geometry
    }

    public init(rect: CGRect, cornerRadius: CGFloat) {
        self.geometry = OpticalGlassGeometry(rect: rect, cornerRadius: cornerRadius)
    }

    /// 落在容器内的有效半径：不能超过半宽 / 半高
    private var clampedRadius: CGFloat {
        let rect = geometry.rect
        return max(min(geometry.cornerRadius, min(rect.width, rect.height) / 2), 0.5)
    }

    public func path(in rect: CGRect) -> Path {
        let target = geometry.rect
        let left = target.minX.isFinite ? target.minX : 0
        let right = target.maxX.isFinite ? max(target.maxX, left) : left
        let top = target.minY.isFinite ? target.minY : 0
        let bottom = target.maxY.isFinite ? max(target.maxY, top) : top
        let width = right - left
        let height = bottom - top
        guard width > 0.5, height > 0.5 else { return Path() }

        let radius = clampedRadius
        let midY = top + height / 2
        let k = Self.kappa

        var path = Path()
        path.move(to: CGPoint(x: left, y: midY))
        path.addCurve(to: CGPoint(x: left + radius, y: top),
                      control1: CGPoint(x: left, y: midY - radius * k),
                      control2: CGPoint(x: left + radius * (1 - k), y: top))
        path.addLine(to: CGPoint(x: right - radius, y: top))
        path.addCurve(to: CGPoint(x: right, y: midY),
                      control1: CGPoint(x: right - radius * (1 - k), y: top),
                      control2: CGPoint(x: right, y: midY - radius * k))
        path.addCurve(to: CGPoint(x: right - radius, y: bottom),
                      control1: CGPoint(x: right, y: midY + radius * k),
                      control2: CGPoint(x: right - radius * (1 - k), y: bottom))
        path.addLine(to: CGPoint(x: left + radius, y: bottom))
        path.addCurve(to: CGPoint(x: left, y: midY),
                      control1: CGPoint(x: left + radius * (1 - k), y: bottom),
                      control2: CGPoint(x: left, y: midY + radius * k))
        path.closeSubpath()
        return path
    }

    public func inset(by amount: CGFloat) -> OpticalGlassShape {
        OpticalGlassShape(geometry: geometry.insetBy(dx: amount, dy: amount))
    }
}

// MARK: - 分段控件的选中透镜几何

/// 选中透镜的横向范围：以「分段矩形内缩」为基准，但**必须包住真实内容**。
///
/// 修复的正是"文字溢出胶囊"：分段等宽 + 无内边距时，`SSH 密钥` 这类长文案会宽于
/// 分段矩形内缩 2.5pt 后的范围，胶囊就会比文字窄。这里改为以实测内容
/// （图标 + 文字 + 内边距）为准：内容比基准宽就把透镜往外扩，最多越过分段边界
/// `maximumOverhang`（默认 2pt，恰好到相邻分段的间隙，不会压到邻居文字）。
public enum OpticalSegmentedLens {
    /// 透镜与内容之间至少留出的横向间隙
    public static let contentMargin: CGFloat = 3.5
    /// 透镜最多越过分段矩形多少（不超过 HStack 的 2pt 间隙）
    public static let maximumOverhang: CGFloat = 2

    /// 返回选中透镜的左右边界（容器坐标）
    public static func horizontalBounds(itemRect: CGRect,
                                        contentRect: CGRect?,
                                        inset: CGFloat,
                                        contentMargin: CGFloat = contentMargin,
                                        maximumOverhang: CGFloat = maximumOverhang)
        -> (left: CGFloat, right: CGFloat) {
        var left = itemRect.minX + inset
        var right = itemRect.maxX - inset

        if let contentRect, contentRect.width > 0.5 {
            // 内容比基准宽 → 向外扩，保证文字完整落在玻璃内
            left = min(left, contentRect.minX - contentMargin)
            right = max(right, contentRect.maxX + contentMargin)
        }

        // 但不能无限越界：最多到相邻分段之间的间隙
        left = max(left, itemRect.minX - maximumOverhang)
        right = min(right, itemRect.maxX + maximumOverhang)

        // 退化保护：宽度至少 4pt
        if right - left < 4 {
            right = left + 4
        }
        return (left, right)
    }
}

// MARK: - 形变

/// 一帧的形变量：横向拉伸 + 表面反射的横向偏移。
public struct OpticalGlassStretch: Equatable, Sendable {
    /// 横向拉伸量（pt，可以为负 = 挤压），左右对称
    public var amount: CGFloat = 0
    /// 表面反射偏移（-1…1，跟随速度方向）
    public var sheenShift: CGFloat = 0
    /// 拉伸时的高度回缩比例
    public var squashRatio: CGFloat = 0.4

    public static let neutral = OpticalGlassStretch()

    public init(amount: CGFloat = 0,
                sheenShift: CGFloat = 0,
                squashRatio: CGFloat = 0.4) {
        self.amount = amount
        self.sheenShift = sheenShift
        self.squashRatio = squashRatio
    }

    public var isNeutral: Bool { abs(amount) < 0.01 && abs(sheenShift) < 0.01 }

    /// 把形变落到矩形上：中心不动，左右各扩 `amount/2`，高度按比例回缩，纵向中心不动。
    public func applied(to rect: CGRect) -> CGRect {
        guard !isNeutral else { return rect }
        let grow = amount
        let shrink = grow * squashRatio
        return CGRect(x: rect.minX - grow / 2,
                      y: rect.minY + shrink / 2,
                      width: max(rect.width + grow, 1),
                      height: max(rect.height - shrink, 1))
    }
}

/// 速度驱动的形变积分器。
///
/// 职责边界：只输出「相对基准矩形的形变量」，位置与尺寸策略仍由调用方决定。
/// 拉伸量本身走一个阻尼弹簧（ζ≈0.62），所以滑块加速时轻微拉长、到达目标后自然收缩，
/// 并带一次克制的回弹；速度平滑衰减保证收敛，不会永远抖动。
public struct OpticalGlassDeformer: Sendable {
    public private(set) var stretch = OpticalGlassStretch.neutral

    /// 上一次的锚点位置（通常传透镜中心 x）
    private var lastAnchor: CGFloat?
    private var lastTime: TimeInterval?
    /// 平滑后的横向速度（pt/s）
    private var velocity: CGFloat = 0
    /// 弹簧状态
    private var springOffset: CGFloat = 0
    private var springVelocity: CGFloat = 0

    public init() {}

    /// 已经静止（可以停帧）
    public var isSettled: Bool {
        abs(springOffset) < 0.02 && abs(springVelocity) < 0.05 && abs(velocity) < 8
    }

    /// 无动画落位：清掉全部速度与残余形变
    public mutating func reset(anchor: CGFloat? = nil, at time: TimeInterval? = nil) {
        stretch = .neutral
        lastAnchor = anchor
        lastTime = time
        velocity = 0
        springOffset = 0
        springVelocity = 0
    }

    /// 推进一帧。`anchor` 建议传透镜中心的横坐标；`dt` 由内部按时间戳计算并截断。
    @discardableResult
    public mutating func update(anchor: CGFloat,
                                at time: TimeInterval,
                                parameters: OpticalGlassParameters,
                                isEnabled: Bool = true) -> OpticalGlassStretch {
        defer {
            lastAnchor = anchor
            lastTime = time
        }

        guard let lastAnchor, let lastTime else {
            return stretch
        }
        let dt = min(max(time - lastTime, 0), 1.0 / 30)
        guard dt > 0 else { return stretch }

        // 1. 平滑速度（EMA）：拖动时紧，松手后自然衰减
        let instant = (anchor - lastAnchor) / CGFloat(dt)
        let follow = 1 - exp(-CGFloat(dt) / max(parameters.velocityTau, 0.001))
        velocity += (instant - velocity) * follow

        guard isEnabled else {
            if stretch != .neutral { stretch = .neutral }
            springOffset = 0
            springVelocity = 0
            return stretch
        }

        // 2. 目标拉伸量：与速度成正比，带上限
        let targetOffset = min(parameters.maxStretch,
                               abs(velocity) * parameters.stretchPerVelocity)

        // 3. 阻尼弹簧：先拉长，到达后收回来，回弹一次即停
        let omega = parameters.stretchFrequency
        let zeta = parameters.stretchDamping
        let acceleration = omega * omega * (targetOffset - springOffset)
            - 2 * zeta * omega * springVelocity
        springVelocity += acceleration * CGFloat(dt)
        springOffset += springVelocity * CGFloat(dt)

        if abs(springOffset) < 0.005 && abs(springVelocity) < 0.02 {
            springOffset = 0
            springVelocity = 0
        }

        // 4. 反射偏移跟随速度方向
        let shift = max(-1, min(1, velocity / 900))

        stretch = OpticalGlassStretch(amount: springOffset,
                                      sheenShift: shift,
                                      squashRatio: parameters.squashRatio)
        return stretch
    }
}
