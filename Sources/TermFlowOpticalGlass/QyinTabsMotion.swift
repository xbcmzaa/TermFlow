import Foundation
import CoreGraphics

// MARK: - 青音连续切换栏（tabs）运动引擎
//
// 与青音 2.0 tabs 语义对应：
//   · 按下：按压弹簧 28/0.78 鼓起
//   · 拖动：位置弹簧 39*follow/0.86 跟随抓取偏移，边缘带阻力
//   · 松手：有效用 17.8/release/0.85，无效/取消用 23/release/0.85 回弹
//   · 收口：位置基本静止后，按压用 18.5/release/0.72 回落
//   · 形变：横向速度驱动拉伸/收窄（sx / sy 随 press 与速度变化）
//
// 纯值类型，坐标单位 pt，可确定性测试；不提交业务选中态（由宿主在松手时确认一次）。

public struct QyinTabsMotion: Sendable {
    public private(set) var press = QyinSpring(frequency: 28, damping: 0.78)
    public private(set) var center = QyinSpring(frequency: 39, damping: 0.86)
    public private(set) var width = QyinSpring(frequency: 39, damping: 0.86)

    public private(set) var top: CGFloat
    public private(set) var height: CGFloat
    public private(set) var targetRect: CGRect
    public private(set) var trackLeft: CGFloat
    public private(set) var trackRight: CGFloat

    public private(set) var stretchMultiplier: Double = 1
    public private(set) var follow: Double = 1
    public private(set) var release: Double = 1
    public private(set) var reduceMotion = false
    public private(set) var isDragging = false

    private var pressReleasing = false
    private var isActive = false

    public init(rect: CGRect,
                trackLeft: CGFloat,
                trackRight: CGFloat,
                configuration: QyinGlassConfiguration = .builtin,
                reduceMotion: Bool = false) {
        self.top = rect.minY
        self.height = rect.height
        self.targetRect = rect
        self.trackLeft = trackLeft
        self.trackRight = trackRight
        self.center = QyinSpring(value: rect.midX,
                                 target: rect.midX,
                                 frequency: 39,
                                 damping: 0.86)
        self.width = QyinSpring(value: rect.width,
                                target: rect.width,
                                frequency: 39,
                                damping: 0.86)
        self.press = QyinSpring(value: 0, target: 0, frequency: 28, damping: 0.78)
        configure(configuration, reduceMotion: reduceMotion)
    }

    public mutating func configure(_ configuration: QyinGlassConfiguration, reduceMotion: Bool) {
        stretchMultiplier = configuration.stretch
        follow = configuration.follow
        release = configuration.release
        self.reduceMotion = reduceMotion
    }

    public mutating func setTrack(left: CGFloat, right: CGFloat) {
        trackLeft = left
        trackRight = max(right, left + 2)
    }

    public var rect: CGRect {
        if !isActive {
            return targetRect
        }
        let clampedWidth = max(min(width.value, trackWidth), 2)
        let clampedCenter = clampCenter(center.value, width: clampedWidth)
        return CGRect(x: clampedCenter - clampedWidth / 2,
                      y: top,
                      width: clampedWidth,
                      height: max(height, 2))
    }

    public var isAnimating: Bool {
        guard isActive else { return false }
        let tolerance = Self.positionTolerance(forWidth: width.target)
        let allSettled = center.isSettled(tolerance: tolerance)
            && width.isSettled(tolerance: tolerance)
            && press.isSettled
        return !(allSettled && !pressReleasing)
    }

    public var isSettled: Bool {
        guard isActive else { return true }
        let tolerance = Self.positionTolerance(forWidth: width.target)
        return !isDragging
            && !pressReleasing
            && center.isSettled(tolerance: tolerance)
            && width.isSettled(tolerance: tolerance)
            && press.isSettled
    }

    public var pressAmount: CGFloat {
        guard !reduceMotion else { return 0 }
        return min(1.15, max(0, press.value))
    }

    /// 归一化横向速度（页签宽度 / 秒），用于拉伸形变与反射偏移
    public var velocityRatio: CGFloat {
        guard !reduceMotion else { return 0 }
        let reference = max(32, min(width.value, trackWidth))
        return center.velocity / reference
    }

    public var stretchAmount: CGFloat {
        guard !reduceMotion else { return 0 }
        let raw = velocityRatio * CGFloat(max(0, min(2, stretchMultiplier)))
        return min(2.5, max(-2.5, raw))
    }

    /// 表面反射偏移（-1…1）
    public var sheenShift: CGFloat {
        min(1, max(-1, velocityRatio * 0.55))
    }

    /// 按压与速度共同作用的视觉矩形（围绕中心缩放，不改真实目标）
    public var visualRect: CGRect {
        let base = rect
        guard !reduceMotion, isActive || press.value > 0.0001 else { return base }
        let a = pressAmount
        let stretch = stretchAmount
        let sx = min(1.35, max(0.7, 1 + a * (0.15 + 0.28 * stretch)))
        let sy = min(1.35, max(0.7, 1 + a * (0.29 - 0.24 * stretch)))
        let scaledWidth = base.width * sx
        let scaledHeight = max(base.height * sy, 2)
        // 横向形变后仍被页签栏夹住，避免玻璃泡溢出轨道
        let centerX = clampCenter(base.midX, width: min(scaledWidth, trackWidth))
        return CGRect(x: centerX - scaledWidth / 2,
                      y: base.midY - scaledHeight / 2,
                      width: scaledWidth,
                      height: scaledHeight)
    }

    // MARK: 交互

    /// 按下：玻璃泡朝指针最近的页签起步（仅预览，不提交选中），按压弹簧鼓起
    public mutating func press(to rect: CGRect, trackLeft: CGFloat, trackRight: CGFloat) {
        setTrack(left: trackLeft, right: trackRight)
        let destination = normalizedTarget(rect)
        activateFromCurrentIfNeeded()
        targetRect = destination
        top = destination.minY
        height = destination.height
        isDragging = true
        pressReleasing = false
        press.tune(frequency: 28, damping: 0.78)
        press.target = 1
        let dragFrequency = 39 * CGFloat(max(0.35, min(2, follow)))
        center.tune(frequency: dragFrequency, damping: QyinTabsMotion.dragDamping)
        center.target = destination.midX
        width.tune(frequency: dragFrequency, damping: QyinTabsMotion.dragDamping)
        width.target = destination.width
        if reduceMotion {
            snapInternal()
        }
    }

    public mutating func pressDown() {
        if !isActive {
            center.reset(targetRect.midX)
            width.reset(targetRect.width)
            press.reset(0)
            isActive = true
        }
        pressReleasing = false
        press.tune(frequency: 28, damping: 0.78)
        press.target = 1
        isDragging = true
        if reduceMotion {
            snapInternal()
        }
    }

    /// 拖动预览：目标来自指针（已含抓取偏移与边缘阻力）
    public mutating func move(to rect: CGRect, trackLeft: CGFloat, trackRight: CGFloat) {
        setTrack(left: trackLeft, right: trackRight)
        let destination = normalizedTarget(rect)
        activateFromCurrentIfNeeded()
        targetRect = destination
        top = destination.minY
        height = destination.height
        pressReleasing = false
        press.tune(frequency: 28, damping: 0.78)
        press.target = 1
        isDragging = true
        let dragFrequency = 39 * CGFloat(max(0.35, min(2, follow)))
        center.tune(frequency: dragFrequency, damping: QyinTabsMotion.dragDamping)
        center.target = destination.midX
        width.tune(frequency: dragFrequency, damping: QyinTabsMotion.dragDamping)
        width.target = destination.width
        if reduceMotion {
            snapInternal()
        }
    }

    /// 选中变化 / 程序切换：用松手弹簧滑到新目标；若位置已一致则只重设弹簧，不打断按压
    public mutating func glide(to rect: CGRect, trackLeft: CGFloat, trackRight: CGFloat) {
        setTrack(left: trackLeft, right: trackRight)
        let destination = normalizedTarget(rect)
        let sameTarget = abs(targetRect.midX - destination.midX) < 0.01
            && abs(targetRect.width - destination.width) < 0.01
            && abs(targetRect.minY - destination.minY) < 0.01
            && abs(targetRect.height - destination.height) < 0.01
        if sameTarget && isActive {
            return
        }
        activateFromCurrentIfNeeded()
        targetRect = destination
        top = destination.minY
        height = destination.height
        isDragging = false
        let releaseRate = CGFloat(max(0.35, min(2, release)))
        let frequency = QyinTabsMotion.releaseFrequency / releaseRate
        center.tune(frequency: frequency, damping: QyinTabsMotion.releaseDamping)
        center.target = destination.midX
        width.tune(frequency: frequency, damping: QyinTabsMotion.releaseDamping)
        width.target = destination.width
        pressReleasing = press.value > 0.05 || press.target > 0.05
        if reduceMotion {
            snapInternal()
        }
    }

    /// 松手：`accepted` 为 true 用 tabsRelease；false（取消/无效）用 tabsCancel 回弹
    public mutating func release(to rect: CGRect,
                                 accepted: Bool,
                                 trackLeft: CGFloat,
                                 trackRight: CGFloat) {
        setTrack(left: trackLeft, right: trackRight)
        let destination = normalizedTarget(rect)
        activateFromCurrentIfNeeded()
        targetRect = destination
        top = destination.minY
        height = destination.height
        isDragging = false
        let releaseRate = CGFloat(max(0.35, min(2, release)))
        let frequency = (accepted ? QyinTabsMotion.releaseFrequency : QyinTabsMotion.cancelFrequency) / releaseRate
        center.tune(frequency: frequency, damping: QyinTabsMotion.releaseDamping)
        center.target = destination.midX
        width.tune(frequency: frequency, damping: QyinTabsMotion.releaseDamping)
        width.target = destination.width
        pressReleasing = true
        if reduceMotion {
            snapInternal()
        }
    }

    public mutating func snap(to rect: CGRect, trackLeft: CGFloat, trackRight: CGFloat) {
        setTrack(left: trackLeft, right: trackRight)
        let destination = normalizedTarget(rect)
        targetRect = destination
        top = destination.minY
        height = destination.height
        snapInternal()
    }

    private func normalizedTarget(_ rect: CGRect) -> CGRect {
        let widthValue = max(rect.width, 2)
        let clampedCenter = clampCenter(rect.midX, width: widthValue)
        return CGRect(x: clampedCenter - widthValue / 2,
                      y: rect.minY,
                      width: widthValue,
                      height: max(rect.height, 2))
    }

    private mutating func activateFromCurrentIfNeeded() {
        if !isActive {
            center.reset(targetRect.midX)
            width.reset(max(targetRect.width, 2))
            press.reset(0)
            isActive = true
        }
    }

    public mutating func step(dt: TimeInterval) {
        guard isActive, dt > 0 else { return }
        guard !reduceMotion else {
            snapInternal()
            return
        }
        let clamped = min(dt, 0.04)
        let steps = max(1, Int(ceil(clamped * 240)))
        let h = clamped / Double(steps)
        for _ in 0..<steps {
            center.step(dt: h)
            width.step(dt: h)
            press.step(dt: h)
            if pressReleasing && positionReachedReleaseThreshold {
                pressReleasing = false
                press.tune(frequency: 18.5 / CGFloat(max(0.35, min(2, release))),
                           damping: 0.72)
                press.target = 0
            }
        }
        // 位置夹取：视觉几何始终留在轨道内
        let clampedWidth = max(min(width.value, trackWidth), 2)
        if abs(width.value - clampedWidth) > 0.001 { width.value = clampedWidth }
        let clampedCenter = clampCenter(center.value, width: clampedWidth)
        if abs(center.value - clampedCenter) > 0.001 { center.value = clampedCenter }
        if isSettled {
            snapInternal()
        }
    }

    // MARK: 内部

    private static let dragDamping: CGFloat = 0.86
    private static let releaseDamping: CGFloat = 0.85
    private static let releaseFrequency: CGFloat = 17.8
    private static let cancelFrequency: CGFloat = 23
    private static let settleDistance: CGFloat = 0.105
    private static let settleSpeed: CGFloat = 2.8

    private var trackWidth: CGFloat {
        max(trackRight - trackLeft, 2)
    }

    private func clampCenter(_ raw: CGFloat, width widthValue: CGFloat) -> CGFloat {
        let half = max(widthValue, 2) / 2
        let lower = trackLeft + half
        let upper = max(trackRight - half, lower)
        return min(max(raw, lower), upper)
    }

    private static func positionTolerance(forWidth width: CGFloat) -> CGFloat {
        // Qyin 的 0.00065 是归一化单位：换算成像素时与页签宽度成比例
        0.00065 * max(32, width)
    }

    private var positionReachedReleaseThreshold: Bool {
        let reference = max(32, width.target)
        return abs(center.target - center.value) < Self.settleDistance * reference
            && abs(center.velocity) < Self.settleSpeed * reference
    }

    private mutating func snapInternal() {
        let clampedWidth = max(min(targetRect.width, trackWidth), 2)
        let clampedCenter = clampCenter(targetRect.midX, width: clampedWidth)
        let finalRect = CGRect(x: clampedCenter - clampedWidth / 2,
                               y: targetRect.minY,
                               width: clampedWidth,
                               height: max(targetRect.height, 2))
        targetRect = finalRect
        top = finalRect.minY
        height = finalRect.height
        center.reset(finalRect.midX)
        width.reset(finalRect.width)
        press.reset(0)
        pressReleasing = false
        isDragging = false
        isActive = false
    }

    /// 拖动时的边缘阻力：在轨道内单调，越界时以 0.18 宽度为上限渐近（tanh）
    public static func resistedCenter(rawCenter: CGFloat,
                                      width: CGFloat,
                                      trackLeft: CGFloat,
                                      trackRight: CGFloat) -> CGFloat {
        let half = max(width, 2) / 2
        let lower = trackLeft + half
        let upper = max(trackRight - half, lower)
        let bounded = min(upper, max(lower, rawCenter))
        let slack = min(0.18 * max(width, 2), 4)
        guard abs(rawCenter - bounded) > 0.0001, slack > 0.0001 else { return bounded }
        let resisted = bounded + slack * tanh((rawCenter - bounded) / slack)
        return min(trackRight - half, max(trackLeft + half, resisted))
    }
}
