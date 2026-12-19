import SwiftUI
import AppKit
import TermFlowOpticalGlass

// MARK: - 液态玻璃选中区（Phase 9）
//
// 原生 Glass Material + 自定义 Shape（绝对坐标）。
// 一块**尺寸固定**的玻璃透镜在页签栏内横向滑动：形状全程不变，不做拉伸/挤压/回弹；
// 拖动时跟随指针平移，点击时平滑滑入。玻璃材质仍由系统 `glassEffect` 提供。

// MARK: - 几何

/// 选中区一帧内的几何快照（单位：页签栏坐标空间 pt）。
struct LiquidSelectionGeometry: Equatable, Sendable {
    /// 左缘 / 右缘的横坐标
    var left: CGFloat
    var right: CGFloat
    /// 顶边纵坐标与高度（页签高度减去内缩）
    var top: CGFloat
    var height: CGFloat

    var width: CGFloat { max(right - left, 0) }
    var midX: CGFloat { (left + right) / 2 }

    /// 转成矩形（交给光学组件时使用绝对坐标）
    var cgRect: CGRect {
        CGRect(x: left, y: top, width: width, height: height)
    }

    /// 向内收缩一份（用于画玻璃内圈边缘线）
    func inset(by distance: CGFloat) -> LiquidSelectionGeometry {
        LiquidSelectionGeometry(left: left + distance, right: right - distance,
                                top: top + distance,
                                height: max(height - distance * 2, 2))
    }

    /// 向外扩一份（选中/操作态的玻璃泡比闲置态更大）
    func expanded(dx: CGFloat, dy: CGFloat) -> LiquidSelectionGeometry {
        LiquidSelectionGeometry(left: left - dx, right: right + dx,
                                top: top - dy, height: height + dy * 2)
    }

    static let zero = LiquidSelectionGeometry(left: 0, right: 0, top: 0, height: 0)
}

/// 动画目标：一帧内不变量，只有切换/尺寸变化时才更新。
struct LiquidSelectionTarget: Equatable, Sendable {
    var left: CGFloat
    var right: CGFloat
    var top: CGFloat
    var height: CGFloat
    /// 轨道边界：选中玻璃始终被夹在页签栏内
    var trackLeft: CGFloat = 0
    var trackRight: CGFloat = .greatestFiniteMagnitude
}

// MARK: - 形态

/// 固定形态：高度决定的胶囊，位置由绝对坐标给出。
///
/// 坐标使用页签栏的绝对坐标（`rect` 不参与计算）：本 Shape 始终铺满整个页签栏，
/// 由内部记录的 left/right/top/height 决定轮廓位置，这样玻璃形状随帧平移、
/// 而视图本身与尺寸都不重建。任何一帧的输出都是连续、闭合的有效 Path。
struct LiquidSelectionShape: Shape {
    var geometry: LiquidSelectionGeometry

    /// 三次贝塞尔近似四分之一圆的控制点比例
    private static let kappa: CGFloat = 0.5522847498307936
    /// 圆角占高度的比例（0.5 = 胶囊）
    private static let cornerRatio: CGFloat = 0.46

    func path(in rect: CGRect) -> Path {
        var path = Path()

        let rawLeft = min(geometry.left, geometry.right)
        let rawRight = max(geometry.left, geometry.right)
        let left = rawLeft.isFinite ? rawLeft : 0
        let right = rawRight.isFinite ? rawRight : left + 1
        let width = max(right - left, 1)
        let height = max(abs(geometry.height.isFinite ? geometry.height : 0), 2)
        let top = geometry.top.isFinite ? geometry.top : 0
        // 圆角：略小于半高，读起来是"玻璃泡"而不是胶囊芯片
        let radius = max(min(height * Self.cornerRatio, width / 2), 0.5)

        let midY = top + height / 2
        let topY = top
        let bottomY = top + height
        let k = Self.kappa

        let leftTop = CGPoint(x: left + radius, y: topY)
        let rightTop = CGPoint(x: right - radius, y: topY)
        let rightBottom = CGPoint(x: right - radius, y: bottomY)
        let leftBottom = CGPoint(x: left + radius, y: bottomY)

        path.move(to: CGPoint(x: left, y: midY))
        // 左端上半
        path.addCurve(to: leftTop,
                      control1: CGPoint(x: left, y: midY - radius * k),
                      control2: CGPoint(x: left + radius * (1 - k), y: topY))
        path.addLine(to: rightTop)
        // 右端上半
        path.addCurve(to: CGPoint(x: right, y: midY),
                      control1: CGPoint(x: right - radius * (1 - k), y: topY),
                      control2: CGPoint(x: right, y: midY - radius * k))
        // 右端下半
        path.addCurve(to: rightBottom,
                      control1: CGPoint(x: right, y: midY + radius * k),
                      control2: CGPoint(x: right - radius * (1 - k), y: bottomY))
        path.addLine(to: leftBottom)
        // 左端下半
        path.addCurve(to: CGPoint(x: left, y: midY),
                      control1: CGPoint(x: left + radius * (1 - k), y: bottomY),
                      control2: CGPoint(x: left, y: midY + radius * k))
        path.closeSubpath()
        return path
    }
}

extension LiquidSelectionShape {
    /// 与 `path(in:)` 完全一致的圆角半径（折射着色器的 SDF 需要同一个数字）
    static func cornerRadius(for geometry: LiquidSelectionGeometry) -> CGFloat {
        let width = max(abs(geometry.right - geometry.left), 1)
        let height = max(abs(geometry.height), 2)
        return max(min(height * cornerRatio, width / 2), 0.5)
    }
}

extension LiquidSelectionShape: InsettableShape {
    typealias InsetShape = LiquidSelectionShape

    /// 向内收缩（用于画玻璃边缘的多层折射剖面）
    func inset(by amount: CGFloat) -> LiquidSelectionShape {
        LiquidSelectionShape(geometry: geometry.inset(by: amount))
    }
}

// MARK: - 运动积分
/// 位置指数跟随（纯值类型，可确定性测试）。
///
/// 只有位置在变，尺寸恒定：透镜从起点平滑滑到目标，无回弹、无拉伸。
/// 指数跟随与帧率无关（dt 驱动），不会过冲，接近目标后一次性落位收口。
struct LiquidSelectionMotion: Sendable {
    /// 指数跟随的时间常数：拖动时紧贴指针，点击后稍慢滑入
    private static let dragTau: CGFloat = 0.035
    private static let glideTau: CGFloat = 0.09
    /// 落位阈值：距离足够小才收口（指数跟随永远到不了目标）
    private static let settleDistance: CGFloat = 0.15
    /// 单步最大 dt：防止卡顿/挂起后一次跨过整段动画
    private static let maxStep: CGFloat = 1.0 / 30

    private(set) var geometry: LiquidSelectionGeometry
    private(set) var target: LiquidSelectionTarget
    private(set) var isAnimating = false
    /// 是否处于拖动中（拖动时跟随更紧）
    private(set) var isDragging = false

    init(target: LiquidSelectionTarget = LiquidSelectionTarget(left: 0, right: 0, top: 0, height: 0)) {
        self.target = target
        self.geometry = LiquidSelectionGeometry(left: target.left, right: target.right,
                                                top: target.top, height: target.height)
    }

    /// 无动画落位（首帧、窗口缩放、Reduce Motion 分支同步状态）
    mutating func snap(to newTarget: LiquidSelectionTarget) {
        let newTarget = clamped(newTarget)
        target = newTarget
        geometry = LiquidSelectionGeometry(left: newTarget.left, right: newTarget.right,
                                           top: newTarget.top, height: newTarget.height)
        isDragging = false
        isAnimating = false
    }

    /// 点击切换：从当前位置平滑滑到目标，无回弹。
    mutating func glide(to newTarget: LiquidSelectionTarget) {
        target = clamped(newTarget)
        isDragging = false
        isAnimating = true
    }

    /// 拖动中：目标直接来自指针（可自由跨页签），跟随更紧。
    mutating func drag(to newTarget: LiquidSelectionTarget) {
        target = clamped(newTarget)
        isDragging = true
        isAnimating = true
    }

    /// 目标必须落在轨道内，否则夹取后的几何永远到不了目标，会一直"运动中"
    private func clamped(_ newTarget: LiquidSelectionTarget) -> LiquidSelectionTarget {
        var result = newTarget
        let upper = max(newTarget.trackRight, newTarget.trackLeft + 2)
        result.left = min(max(newTarget.left, newTarget.trackLeft), upper - 2)
        result.right = min(max(newTarget.right, result.left + 2), upper)
        return result
    }

    /// 推进一帧（dt 秒）
    mutating func step(dt raw: CGFloat) {
        guard isAnimating else { return }
        let dt = min(max(raw, 0), Self.maxStep)
        guard dt > 0 else { return }

        // 指数跟随（无过冲）：拖动时紧，松手/点击时稍慢
        let tau = isDragging ? Self.dragTau : Self.glideTau
        let factor = 1 - exp(-dt / tau)
        geometry.left += (target.left - geometry.left) * factor
        geometry.right += (target.right - geometry.right) * factor
        geometry.top += (target.top - geometry.top) * factor
        geometry.height += (target.height - geometry.height) * factor

        // 轨道夹取：任何情况下都不越出页签栏
        let lower = target.trackLeft
        let upper = max(target.trackRight, lower + 2)
        geometry.left = min(max(geometry.left, lower), upper - 2)
        geometry.right = min(max(geometry.right, geometry.left + 2), upper)

        if isSettled { settle() }
    }

    private var isSettled: Bool {
        abs(geometry.left - target.left) <= Self.settleDistance
            && abs(geometry.right - target.right) <= Self.settleDistance
            && abs(geometry.top - target.top) <= Self.settleDistance
            && abs(geometry.height - target.height) <= Self.settleDistance
    }

    private mutating func settle() {
        geometry = LiquidSelectionGeometry(left: target.left, right: target.right,
                                           top: target.top, height: target.height)
        isAnimating = false
    }
}

// MARK: - 逐帧驱动器

/// 把 `LiquidSelectionMotion` 接到 SwiftUI 的动画时间线上。
/// 只在运动期间输出 `isAnimating = true`，页面静止时 TimelineView 暂停，不产生逐帧开销。
@MainActor
final class LiquidSelectionAnimator: ObservableObject {
    /// 是否处于运动状态（驱动 TimelineView 的 paused）
    @Published private(set) var isAnimating = false
    private(set) var motion: LiquidSelectionMotion
    /// 青音液态玻璃 2.0：页签栏专用弹簧引擎（按压鼓起 / 抓取偏移 / 边缘阻力 / 松手最近项）
    private var qyinTabs: QyinTabsMotion?
    private var qyinTarget: LiquidSelectionTarget?
    /// 当前帧的视觉矩形（含按压缩放与速度拉伸；静止时为几何矩形）
    private(set) var qyinVisualRect: CGRect?
    private(set) var qyinPressAmount: CGFloat = 0
    private(set) var qyinStretchAmount: CGFloat = 0
    private(set) var qyinSheenShiftValue: CGFloat = 0
    /// TF-LIQUID-GLASS-02：速度驱动的形变（拉伸 / 收缩 / 回弹），只输出形变量，不改位置策略
    private var deformer = OpticalGlassDeformer()
    private var lastTick: Date?
    /// 已把「收口」排到下一轮主队列，避免每帧重复调度
    private var isSettleScheduled = false
    /// 状态世代：每次 snap / glide / drag 都 +1。
    ///
    /// 「收口」必须排到下一轮主队列（不能在视图更新里改 @Published），而排队的任务
    /// 可能在用户下一次切换之后才执行。若不认世代，上一次的收口会把**刚开始**的
    /// 动画时间线关掉：帧停了、几何停在中途，透镜就永久横跨在两个页签之间。
    private var epoch = 0
    /// 兜底守候：时间线因窗口遮挡 / 系统降频 / 掉帧不再出帧时，强制落位。
    /// 判据是「还有没有帧在推进」而不是「总耗时」——正常的长距离缓动不会被打断；
    /// 正常收口会把它取消，所以静止时不存在任何常驻计时。
    private var watchdog: Task<Void, Never>?
    /// 最近一次真正推进帧的时刻（守候用它判断时间线是否还活着）
    private var lastFrameAt = Date.distantPast
    private static var watchdogTick: Duration { .milliseconds(250) }
    private static var watchdogStall: TimeInterval { 0.5 }
#if DEBUG
    /// 帧间隔诊断（仅 DEBUG）：环境变量值 = 输出文件路径；未设置该变量时不产生任何开销
    private static let statsPath = ProcessInfo.processInfo.environment["TERMFLOW_GLASS_STATS"]
    private var frameDeltas: [Double] = []
#endif

    var geometry: LiquidSelectionGeometry {
        if let qyin = qyinTabs {
            let rect = qyin.rect
            return LiquidSelectionGeometry(left: rect.minX, right: rect.maxX,
                                           top: rect.minY, height: rect.height)
        }
        return motion.geometry
    }

    /// 当前形变量（拉伸量 + 表面反射偏移）
    var stretch: OpticalGlassStretch { deformer.stretch }

    init(target: LiquidSelectionTarget = LiquidSelectionTarget(left: 0, right: 0, top: 0, height: 0)) {
        motion = LiquidSelectionMotion(target: target)
    }

    func snap(to target: LiquidSelectionTarget) {
        epoch &+= 1
        let token = epoch
        watchdog?.cancel()
        watchdog = nil
        clearQyinState()
        motion.snap(to: target)
        deformer.reset(anchor: motion.geometry.midX,
                       at: Date().timeIntervalSinceReferenceDate)
        lastTick = Date()
        isSettleScheduled = false
        // 暂停中的 TimelineView 不会因几何变化自动重绘：先放行一帧，保证静止态被画出来，
        // 否则首次布局/窗口缩放之后选中玻璃可能整块不显示。
        isAnimating = true
        Task { @MainActor [weak self] in
            guard let self, self.epoch == token else { return }
            self.isSettleScheduled = false
            self.isAnimating = false
        }
    }

    /// 点击切换：平滑滑入，无回弹
    func glide(to target: LiquidSelectionTarget) {
        epoch &+= 1
        clearQyinState()
        motion.glide(to: target)
        // 只在从静止启动时重置计时基准：重新瞄准不该让 dt 缩水，否则动画会被拖慢
        if !isAnimating {
            lastTick = Date()
            isAnimating = true
        }
        lastFrameAt = Date()
        isSettleScheduled = false
        armWatchdog(token: epoch)
    }

    /// 拖动中：目标直接跟随指针
    func drag(to target: LiquidSelectionTarget) {
        epoch &+= 1
        clearQyinState()
        motion.drag(to: target)
        if !isAnimating {
            lastTick = Date()
            isAnimating = true
        }
        lastFrameAt = Date()
        isSettleScheduled = false
        armWatchdog(token: epoch)
    }

    // MARK: - 青音液态玻璃（tabs）

    /// 无动画落位到目标（首帧 / 窗口缩放 / Reduce Motion）
    func qyinSnap(to target: LiquidSelectionTarget,
                  configuration: QyinGlassConfiguration,
                  reduceMotion: Bool) {
        epoch &+= 1
        let token = epoch
        watchdog?.cancel()
        watchdog = nil
        let rect = Self.rect(for: target)
        var engine = QyinTabsMotion(rect: rect,
                                    trackLeft: target.trackLeft,
                                    trackRight: target.trackRight,
                                    configuration: configuration,
                                    reduceMotion: reduceMotion)
        engine.snap(to: rect, trackLeft: target.trackLeft, trackRight: target.trackRight)
        qyinTabs = engine
        qyinTarget = target
        motion.snap(to: target)
        deformer.reset(anchor: rect.midX, at: Date().timeIntervalSinceReferenceDate)
        updateQyinVisual()
        lastTick = Date()
        isSettleScheduled = false
        isAnimating = true
        Task { @MainActor [weak self] in
            guard let self, self.epoch == token else { return }
            self.isSettleScheduled = false
            self.isAnimating = false
        }
    }

    /// 程序/键盘切换：用青音松手弹簧滑到新目标（不臆造按压）
    func qyinGlide(to target: LiquidSelectionTarget,
                   configuration: QyinGlassConfiguration,
                   reduceMotion: Bool) {
        epoch &+= 1
        let destinationRect = Self.rect(for: target)
        if qyinTabs == nil {
            let current = self.rect(for: geometry, track: target)
            qyinTabs = QyinTabsMotion(rect: current,
                                      trackLeft: target.trackLeft,
                                      trackRight: target.trackRight,
                                      configuration: configuration,
                                      reduceMotion: reduceMotion)
        }
        qyinTabs?.configure(configuration, reduceMotion: reduceMotion)
        qyinTabs?.glide(to: destinationRect, trackLeft: target.trackLeft, trackRight: target.trackRight)
        qyinTarget = target
        updateQyinVisual()
        if !isAnimating {
            lastTick = Date()
            isAnimating = true
        }
        lastFrameAt = Date()
        isSettleScheduled = false
        armWatchdog(token: epoch)
    }

    /// 按下：玻璃泡朝按下位置的页签起步并鼓起（只预览，不提交选中）
    func qyinPress(from geometry: LiquidSelectionGeometry,
                   to previewTarget: LiquidSelectionTarget,
                   configuration: QyinGlassConfiguration,
                   reduceMotion: Bool) {
        epoch &+= 1
        let destinationRect = Self.rect(for: previewTarget)
        if qyinTabs == nil {
            let current = self.rect(for: geometry, track: previewTarget)
            qyinTabs = QyinTabsMotion(rect: current,
                                      trackLeft: previewTarget.trackLeft,
                                      trackRight: previewTarget.trackRight,
                                      configuration: configuration,
                                      reduceMotion: reduceMotion)
        }
        qyinTabs?.configure(configuration, reduceMotion: reduceMotion)
        qyinTabs?.press(to: destinationRect,
                        trackLeft: previewTarget.trackLeft,
                        trackRight: previewTarget.trackRight)
        qyinTarget = previewTarget
        updateQyinVisual()
        if !isAnimating {
            lastTick = Date()
            isAnimating = true
        }
        lastFrameAt = Date()
        isSettleScheduled = false
        armWatchdog(token: epoch)
    }

    /// 拖动中：预览目标跟随指针（可折返，不提交选中）
    func qyinDrag(to target: LiquidSelectionTarget,
                  configuration: QyinGlassConfiguration,
                  reduceMotion: Bool) {
        epoch &+= 1
        let destinationRect = Self.rect(for: target)
        if qyinTabs == nil {
            let current = self.rect(for: geometry, track: target)
            qyinTabs = QyinTabsMotion(rect: current,
                                      trackLeft: target.trackLeft,
                                      trackRight: target.trackRight,
                                      configuration: configuration,
                                      reduceMotion: reduceMotion)
        }
        qyinTabs?.configure(configuration, reduceMotion: reduceMotion)
        qyinTabs?.move(to: destinationRect, trackLeft: target.trackLeft, trackRight: target.trackRight)
        qyinTarget = target
        updateQyinVisual()
        if !isAnimating {
            lastTick = Date()
            isAnimating = true
        }
        lastFrameAt = Date()
        isSettleScheduled = false
        armWatchdog(token: epoch)
    }

    /// 松手：有效目标用 tabsRelease；取消/无效用 tabsCancel 回弹且不提交
    func qyinRelease(to target: LiquidSelectionTarget,
                     accepted: Bool,
                     configuration: QyinGlassConfiguration,
                     reduceMotion: Bool) {
        epoch &+= 1
        let destinationRect = Self.rect(for: target)
        if qyinTabs == nil {
            let current = self.rect(for: geometry, track: target)
            qyinTabs = QyinTabsMotion(rect: current,
                                      trackLeft: target.trackLeft,
                                      trackRight: target.trackRight,
                                      configuration: configuration,
                                      reduceMotion: reduceMotion)
        }
        qyinTabs?.configure(configuration, reduceMotion: reduceMotion)
        qyinTabs?.release(to: destinationRect,
                          accepted: accepted,
                          trackLeft: target.trackLeft,
                          trackRight: target.trackRight)
        qyinTarget = target
        updateQyinVisual()
        if !isAnimating {
            lastTick = Date()
            isAnimating = true
        }
        lastFrameAt = Date()
        isSettleScheduled = false
        armWatchdog(token: epoch)
    }

    private static func rect(for target: LiquidSelectionTarget) -> CGRect {
        CGRect(x: target.left,
               y: target.top,
               width: max(target.right - target.left, 2),
               height: max(target.height, 2))
    }

    private func rect(for geometry: LiquidSelectionGeometry,
                      track: LiquidSelectionTarget) -> CGRect {
        let left = min(max(geometry.left, track.trackLeft), max(track.trackRight, track.trackLeft + 2) - 2)
        let right = min(max(geometry.right, left + 2), max(track.trackRight, left + 2))
        return CGRect(x: left, y: geometry.top,
                      width: max(right - left, 2), height: max(geometry.height, 2))
    }

    private func clearQyinState() {
        qyinTabs = nil
        qyinTarget = nil
        qyinVisualRect = nil
        qyinPressAmount = 0
        qyinStretchAmount = 0
        qyinSheenShiftValue = 0
    }

    private func updateQyinVisual() {
        guard let qyin = qyinTabs else {
            qyinVisualRect = nil
            qyinPressAmount = 0
            qyinStretchAmount = 0
            qyinSheenShiftValue = 0
            return
        }
        qyinVisualRect = qyin.visualRect
        qyinPressAmount = qyin.pressAmount
        qyinStretchAmount = qyin.stretchAmount
        qyinSheenShiftValue = qyin.sheenShift
    }

    /// 守候时间线：只要帧在推进就一直续命；连续 `watchdogStall` 没有帧才认定停摆，
    /// 直接把透镜落到目标并放行一帧。宁可少一段缓动，也不能让它永远卡在两个页签中间。
    private func armWatchdog(token: Int) {
        watchdog?.cancel()
        watchdog = Task { @MainActor [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.watchdogTick)
                guard !Task.isCancelled else { return }
                // 世代变了说明用户又换了目标，交给新的守候，不在旧目标上落位
                let movingHere: Bool = self.qyinTabs != nil
                    ? (self.qyinTabs?.isAnimating ?? false)
                    : self.motion.isAnimating
                guard self.epoch == token, movingHere else { return }
                if Date().timeIntervalSince(self.lastFrameAt) < Self.watchdogStall { continue }
                let fallback = self.qyinTabs != nil
                    ? (self.qyinTarget ?? self.motion.target)
                    : self.motion.target
                self.snap(to: fallback)
                return
            }
        }
    }

    /// 在当前显示帧推进一次，返回本帧几何。
    /// `parameters` 只影响形变的弹性与幅度，不参与位置积分。
    @discardableResult
    func advance(now: Date = Date(),
                 parameters: OpticalGlassParameters = .dark) -> LiquidSelectionGeometry {
        if qyinTabs != nil {
            if let last = lastTick {
                let raw = max(now.timeIntervalSince(last), 0)
                qyinTabs?.step(dt: min(raw, 1.0 / 30))
                updateQyinVisual()
                if qyinTabs?.isAnimating == true { lastFrameAt = now }
#if DEBUG
                if Self.statsPath != nil, qyinTabs?.isAnimating == true || isAnimating {
                    frameDeltas.append(raw)
                }
#endif
            }
            lastTick = now
            if qyinTabs?.isAnimating != true, isAnimating, !isSettleScheduled {
                isSettleScheduled = true
                let token = epoch
#if DEBUG
                if Self.statsPath != nil {
                    printStats()
                }
#endif
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.isSettleScheduled = false
                    guard self.epoch == token, self.qyinTabs?.isAnimating != true else { return }
                    self.watchdog?.cancel()
                    self.watchdog = nil
                    self.isAnimating = false
                }
            }
            return geometry
        }
        if let last = lastTick {
            let raw = max(now.timeIntervalSince(last), 0)
            motion.step(dt: CGFloat(min(raw, 1.0 / 30)))
            deformer.update(anchor: motion.geometry.midX,
                            at: now.timeIntervalSinceReferenceDate,
                            parameters: parameters)
            // 位置停下之后形变还在收口：这段时间仍要出帧，否则玻璃会停在拉长状态
            if motion.isAnimating || !deformer.isSettled { lastFrameAt = now }
#if DEBUG
            if Self.statsPath != nil, motion.isAnimating || isAnimating {
                frameDeltas.append(raw)
            }
#endif
        }
        lastTick = now
        if !motion.isAnimating, deformer.isSettled, isAnimating, !isSettleScheduled {
            // 不在视图更新期间修改 @Published：下一轮主队列再关闭时间线
            isSettleScheduled = true
            let token = epoch
#if DEBUG
            if Self.statsPath != nil {
                printStats()
            }
#endif
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isSettleScheduled = false
                // 这一跳之间可能已经开始了新的动画：只认自己那一代的状态
                guard self.epoch == token, !self.motion.isAnimating else { return }
                self.watchdog?.cancel()
                self.watchdog = nil
                self.isAnimating = false
            }
        }
        return motion.geometry
    }

#if DEBUG
    private func printStats() {
        guard frameDeltas.count > 2 else { frameDeltas.removeAll(); return }
        let sorted = frameDeltas.sorted()
        let median = sorted[sorted.count / 2]
        let p95 = sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.95))]
        let fps = median > 0 ? 1 / median : 0
        let line = String(format: "[glass-stats] frames=%d median=%.2fms (%.1ffps) p95=%.2fms max=%.2fms",
                          frameDeltas.count, median * 1000, fps, p95 * 1000, (sorted.last ?? 0) * 1000)
        frameDeltas.removeAll()
        guard let path = Self.statsPath else {
            print(line)
            return
        }
        let data = (line + "\n").data(using: .utf8) ?? Data()
        if let handle = FileHandle(forWritingAtPath: path) {
            handle.seekToEndOfFile()
            handle.write(data)
            try? handle.close()
        } else {
            try? data.write(to: URL(fileURLWithPath: path))
        }
    }
#endif
}
