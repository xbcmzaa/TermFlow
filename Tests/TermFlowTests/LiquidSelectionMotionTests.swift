import Testing
import Foundation
import SwiftUI
@testable import TermFlow

/// Phase 9 修正版：液态玻璃选中区（单块固定尺寸玻璃透镜，横向滑动，无弹簧回弹）
/// 覆盖：指数跟随收敛、无过冲、拖动尺寸恒定、轨道约束、Path 有效性。

@Suite("液态玻璃选中区")
struct LiquidSelectionMotionTests {

    private func target(left: CGFloat, right: CGFloat,
                        top: CGFloat = 2, height: CGFloat = 27,
                        trackRight: CGFloat = 2000) -> LiquidSelectionTarget {
        LiquidSelectionTarget(left: left, right: right, top: top, height: height,
                              trackLeft: 0, trackRight: trackRight)
    }

    /// 以 120Hz 推进若干帧
    private func run(_ motion: inout LiquidSelectionMotion, frames: Int, hz: CGFloat = 120) {
        for _ in 0..<frames { motion.step(dt: 1 / hz) }
    }

    // MARK: - 运动

    @Test("snap：几何与目标一致，不进入运动")
    func snapMatchesTarget() {
        var motion = LiquidSelectionMotion()
        motion.snap(to: target(left: 10, right: 120))
        #expect(motion.geometry.left == 10)
        #expect(motion.geometry.right == 120)
        #expect(motion.geometry.height == 27)
        #expect(motion.isAnimating == false)
    }

    @Test("点击滑入：单调收敛，全程不过冲（无弹簧回弹）")
    func glideHasNoOvershoot() {
        var motion = LiquidSelectionMotion(target: target(left: 10, right: 120))
        motion.glide(to: target(left: 900, right: 1010))

        var maxRight: CGFloat = motion.geometry.right
        var maxLeft: CGFloat = motion.geometry.left
        for _ in 0..<360 {
            motion.step(dt: 1 / 120)
            maxRight = max(maxRight, motion.geometry.right)
            maxLeft = max(maxLeft, motion.geometry.left)
        }

        #expect(maxRight <= 1010 + 0.01)
        #expect(maxLeft <= 900 + 0.01)
        #expect(motion.isAnimating == false)
        #expect(abs(motion.geometry.left - 900) < 0.001)
        #expect(abs(motion.geometry.right - 1010) < 0.001)
    }

    @Test("长距离切换：收敛到目标")
    func longDistanceConverges() {
        var motion = LiquidSelectionMotion(target: target(left: 10, right: 120))
        motion.glide(to: target(left: 1400, right: 1510))
        run(&motion, frames: 360)

        #expect(motion.isAnimating == false)
        #expect(abs(motion.geometry.left - 1400) < 0.001)
        #expect(abs(motion.geometry.right - 1510) < 0.001)
    }

    @Test("拖动：紧贴指针横向平移")
    func dragFollowsPointer() {
        var motion = LiquidSelectionMotion(target: target(left: 10, right: 120))
        motion.drag(to: target(left: 410, right: 520))
        run(&motion, frames: 12)   // 0.1s：拖动态时间常数 35ms，应已走过 9 成

        #expect(motion.geometry.midX > 430)

        run(&motion, frames: 48)   // 继续 0.4s
        #expect(abs(motion.geometry.left - 410) < 1)
        #expect(abs(motion.geometry.right - 520) < 1)
    }

    @Test("拖动全程尺寸不变：不做拉伸/挤压")
    func dragKeepsSizeConstant() {
        var motion = LiquidSelectionMotion(target: target(left: 10, right: 120, height: 27))
        let width = motion.geometry.width
        let height = motion.geometry.height

        for step in 1...120 {
            // 模拟指针连续划过整条页签栏
            let left = 10 + CGFloat(step) * 12
            motion.drag(to: target(left: left, right: left + 110))
            motion.step(dt: 1 / 120)
            #expect(abs(motion.geometry.width - width) < 0.01)
            #expect(abs(motion.geometry.height - height) < 0.01)
        }
    }

    @Test("连续快速改目标：不积压，最终仍收敛")
    func rapidRetargetConverges() {
        var motion = LiquidSelectionMotion(target: target(left: 10, right: 120))
        let positions: [(CGFloat, CGFloat)] = [(10, 120), (300, 410), (600, 710), (200, 310), (800, 910)]

        var index = 0
        for _ in 0..<60 {
            let p = positions[index % positions.count]
            motion.glide(to: target(left: p.0, right: p.1))
            index += 1
            run(&motion, frames: 3)
        }

        motion.glide(to: target(left: 300, right: 410))
        run(&motion, frames: 600)

        #expect(motion.isAnimating == false)
        #expect(abs(motion.geometry.left - 300) < 0.001)
        #expect(abs(motion.geometry.right - 410) < 0.001)
    }

    @Test("循环往返：来回切换后收敛")
    func roundTripConverges() {
        var motion = LiquidSelectionMotion(target: target(left: 10, right: 120))
        for _ in 0..<3 {
            motion.glide(to: target(left: 900, right: 1010))
            run(&motion, frames: 300)
            motion.glide(to: target(left: 10, right: 120))
            run(&motion, frames: 300)
        }

        #expect(motion.isAnimating == false)
        #expect(abs(motion.geometry.left - 10) < 0.001)
        #expect(abs(motion.geometry.right - 120) < 0.001)
    }

    @Test("轨道夹取：目标越界时在边界收敛，不无限运动")
    func trackClampingSettles() {
        var motion = LiquidSelectionMotion(target: target(left: 10, right: 120))
        motion.glide(to: target(left: 500, right: 620, trackRight: 300))
        run(&motion, frames: 360)

        #expect(motion.isAnimating == false)
        #expect(motion.geometry.right <= 300 + 0.001)
        #expect(motion.geometry.left >= 0 - 0.001)
    }

    @Test("极小 dt / 大 dt 都不会破坏数值稳定")
    func stepSizeRobustness() {
        var motion = LiquidSelectionMotion(target: target(left: 10, right: 120))
        motion.glide(to: target(left: 700, right: 810))

        motion.step(dt: 0)
        motion.step(dt: 5)         // 卡顿后的大间隔：内部按 1/30 截断
        for _ in 0..<600 { motion.step(dt: 1 / 120) }

        #expect(motion.isAnimating == false)
        #expect(motion.geometry.left.isFinite)
        #expect(motion.geometry.right.isFinite)
        #expect(abs(motion.geometry.left - 700) < 0.001)
    }

    // MARK: - Path 有效性

    private func assertValidPath(_ geometry: LiquidSelectionGeometry, exactStart: Bool = true) {
        let path = LiquidSelectionShape(geometry: geometry).path(in: CGRect(x: 0, y: 0, width: 1000, height: 40))
        #expect(path.isEmpty == false)

        let box = path.boundingRect
        #expect(box.minX.isFinite && box.maxX.isFinite)
        #expect(box.minY.isFinite && box.maxY.isFinite)
        #expect(box.width >= 0 && box.height >= 0)

        var elements: [SwiftUI.Path.Element] = []
        path.forEach { elements.append($0) }
        guard let first = elements.first, case .move(let start) = first else {
            Issue.record("路径没有起点")
            return
        }
        guard let last = elements.last, case .closeSubpath = last else {
            Issue.record("路径没有闭合")
            return
        }
        if exactStart {
            #expect(abs(start.x - geometry.left) < 0.01)
            #expect(abs(start.y - (geometry.top + geometry.height / 2)) < 0.01)
        }
    }

    @Test("标准形态：Path 连续闭合且不越界")
    func pathForRestGeometry() {
        let rowHeight: CGFloat = 27
        let geometry = LiquidSelectionGeometry(left: 40, right: 160, top: 2, height: rowHeight)
        assertValidPath(geometry)

        let box = LiquidSelectionShape(geometry: geometry)
            .path(in: CGRect(x: 0, y: 0, width: 1000, height: 40)).boundingRect
        #expect(box.minX >= 40 - 0.01)
        #expect(box.maxX <= 160 + 0.01)
        #expect(box.minY >= 2 - 0.01)
        #expect(box.maxY <= 2 + rowHeight + 0.01)
    }

    @Test("运动中的位置：任意位置都是同一形状")
    func pathForMovingGeometry() {
        for left in stride(from: CGFloat(20), through: 600, by: 80) {
            assertValidPath(LiquidSelectionGeometry(left: left, right: left + 110, top: 2, height: 27))
        }
    }

    @Test("退化输入：零宽、极矮、左右颠倒仍然是有效闭合 Path")
    func pathForDegenerateGeometry() {
        assertValidPath(LiquidSelectionGeometry(left: 80, right: 80, top: 2, height: 0),
                        exactStart: false)
        assertValidPath(LiquidSelectionGeometry(left: 120, right: 80, top: 2, height: 27),
                        exactStart: false)
        assertValidPath(LiquidSelectionGeometry(left: 80, right: 81, top: 2, height: 3),
                        exactStart: false)
        assertValidPath(LiquidSelectionGeometry(left: 0, right: 1, top: 0, height: 0.5),
                        exactStart: false)
    }
}

@Suite("液态玻璃驱动器")
@MainActor
struct LiquidSelectionAnimatorTests {

    private func target(left: CGFloat, right: CGFloat) -> LiquidSelectionTarget {
        LiquidSelectionTarget(left: left, right: right, top: 2, height: 27,
                              trackLeft: 0, trackRight: 2000)
    }

    @Test("推进足够帧后停止运动，几何精确收敛")
    func animatorSettles() {
        let animator = LiquidSelectionAnimator(target: target(left: 10, right: 120))
        animator.glide(to: target(left: 600, right: 710))
        #expect(animator.isAnimating == true)

        var now = Date()
        for _ in 0..<600 {
            now = now.addingTimeInterval(1.0 / 120)
            _ = animator.advance(now: now)
        }

        #expect(animator.motion.isAnimating == false)
        #expect(abs(animator.geometry.left - 600) < 0.001)
        #expect(abs(animator.geometry.right - 710) < 0.001)
    }

    /// 缺陷回归：透镜"卡在半路"。
    /// 收口是排到下一轮主队列的（不能在视图更新里改 @Published）。如果用户在这一跳之间
    /// 又点了一个页签，上一次排队的收口会把刚开始的动画时间线关掉 —— 帧停、几何停在中途，
    /// 透镜就永久横跨在两个页签之间，直到下次点击才被重新推走。
    @Test("收口回调不会掐掉紧随其后的新动画")
    func settleTaskDoesNotKillNextGlide() async {
        let animator = LiquidSelectionAnimator(target: target(left: 10, right: 120))
        animator.glide(to: target(left: 600, right: 710))

        var now = Date()
        for _ in 0..<600 where animator.motion.isAnimating {
            now = now.addingTimeInterval(1.0 / 120)
            _ = animator.advance(now: now)
        }
        #expect(animator.motion.isAnimating == false, "第一段动画应已收口")

        // 同一轮里接着切下一页（用户连点）
        animator.glide(to: target(left: 200, right: 310))
        #expect(animator.isAnimating == true)

        // 让上一段排队的收口任务执行
        try? await Task.sleep(for: .milliseconds(60))

        #expect(animator.isAnimating == true,
                "新动画还在进行，时间线不能被上一段动画的收口任务关掉")
        #expect(animator.motion.isAnimating == true)
    }

    /// 缺陷回归：时间线停摆（窗口被遮挡 / 系统降频 / 掉帧到没帧）时不能永远停在半路。
    @Test("时间线不再出帧时兜底落位")
    func watchdogSettlesWhenFramesStop() async {
        let animator = LiquidSelectionAnimator(target: target(left: 10, right: 120))
        animator.glide(to: target(left: 900, right: 1010))
        _ = animator.advance(now: Date())      // 只走一帧，之后当作时间线停摆

        try? await Task.sleep(for: .milliseconds(1100))

        #expect(animator.motion.isAnimating == false, "超时后必须强制落位")
        #expect(abs(animator.geometry.left - 900) < 0.001)
        #expect(abs(animator.geometry.right - 1010) < 0.001)
    }

    @Test("snap 立即停止运动")
    func animatorSnapStops() async {
        let animator = LiquidSelectionAnimator(target: target(left: 10, right: 120))
        animator.glide(to: target(left: 600, right: 710))
        animator.snap(to: target(left: 300, right: 410))

        #expect(animator.geometry.left == 300)
        #expect(animator.motion.isAnimating == false)

        // snap 会先放行一帧，保证暂停中的 TimelineView 重绘静止态；下一轮主队列收回
        try? await Task.sleep(for: .milliseconds(50))
        #expect(animator.isAnimating == false)
    }
}
