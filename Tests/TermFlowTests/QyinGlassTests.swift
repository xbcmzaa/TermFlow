import Testing
import Foundation
import SwiftUI
@testable import TermFlowOpticalGlass
@testable import TermFlow

/// 青音液态玻璃 2.0（Qyin Liquid Glass 2.0）原生移植的配置、光学映射与手感测试。
/// 系统玻璃材质与 Metal 着色器仍需要真机截图验证；这里覆盖可确定性验证的数值与运动路径。

@Suite("青音配置分层")
struct QyinGlassConfigurationTests {

    @Test("版本与项目默认：2.0.0、自然融合（soft + persistent）、倍率全为 1")
    func projectDefaults() {
        #expect(QyinGlassVersion.current == "2.0.0")
        #expect(QyinGlassProject.version == QyinGlassVersion.current)
        #expect(QyinGlassProject.builtinDefaultsAreSoftAndPersistent)
        for component in QyinGlassComponent.allCases {
            let resolved = QyinGlassProject.resolve(component: component, isDark: false)
            #expect(resolved.reflection == .soft)
            #expect(resolved.thickness == 1)
            #expect(resolved.refraction == 1)
            #expect(resolved.frost == 1)
            #expect(resolved.opacity == 1)
            #expect(resolved.elasticity == 1)
            #expect(resolved.follow == 1)
            #expect(resolved.stretch == 1)
            #expect(resolved.release == 1)
            #expect(resolved.appearance == (component == .compactButton ? .interaction : .persistent))
        }
        #expect(QyinGlassProject.resolve(component: .tabs, isDark: true)
                == QyinGlassProject.resolve(component: .tabs, isDark: false))
    }

    @Test("合并顺序：实例覆盖组件组，主题例外覆盖同层常规值")
    func layeringOrder() {
        let options = QyinGlassOptions(
            base: QyinGlassStyleValues(reflection: .crystal,
                                       appearance: .interaction,
                                       thickness: 3,
                                       follow: 0.1,
                                       release: 9),
            light: QyinGlassStyleValues(refraction: 0, opacity: 0.4),
            dark: QyinGlassStyleValues(opacity: 0.7, follow: 1.5, release: 0.5)
        )

        let light = QyinGlassProject.resolve(component: .slider, isDark: false, options: options)
        #expect(light.reflection == .crystal)
        #expect(light.appearance == .interaction)
        #expect(light.thickness == 2)
        #expect(light.opacity == 0.4)
        #expect(light.refraction == 0)
        #expect(light.follow == 0.35)
        #expect(light.release == 2)

        let dark = QyinGlassProject.resolve(component: .slider, isDark: true, options: options)
        #expect(dark.reflection == .crystal)
        #expect(dark.appearance == .interaction)
        #expect(dark.thickness == 2)
        #expect(dark.opacity == 0.7)
        #expect(dark.refraction == 1)
        #expect(dark.follow == 1.5)
        #expect(dark.release == 0.5)
    }

    @Test("数值夹取：常规项 0…2，跟随/松手 0.35…2，非有限数回落到 1")
    func clamping() {
        let options = QyinGlassOptions(
            base: QyinGlassStyleValues(thickness: -4,
                                       refraction: 5,
                                       frost: .infinity,
                                       opacity: -1,
                                       elasticity: .nan,
                                       follow: 10,
                                       stretch: -2,
                                       release: 0)
        )
        let resolved = QyinGlassProject.resolve(component: .button, isDark: false, options: options)
        #expect(resolved.thickness == 0)
        #expect(resolved.refraction == 2)
        #expect(resolved.frost == 1)
        #expect(resolved.opacity == 0)
        #expect(resolved.elasticity == 1)
        #expect(resolved.follow == 2)
        #expect(resolved.stretch == 0)
        #expect(resolved.release == 0.35)
    }
}

@Suite("青音反光档位与光学映射")
struct QyinGlassReflectionTests {

    @Test("三档反光语义：soft 克制、subtle 更低调、crystal 高光更明显")
    func reflectionProfiles() {
        let soft = QyinGlassReflection.soft.profile
        let subtle = QyinGlassReflection.subtle.profile
        let crystal = QyinGlassReflection.crystal.profile

        #expect(soft.rimHighlightScale < 1)
        #expect(soft.sheenScale < 1)
        #expect(soft.ambientTintOpacity > 0)
        #expect(soft.contactHighlight > 0)
        #expect(soft.glintOpacity == 0)

        #expect(subtle.rimHighlightScale < soft.rimHighlightScale)
        #expect(subtle.sheenScale < soft.sheenScale)
        #expect(subtle.ambientTintOpacity < soft.ambientTintOpacity)
        #expect(subtle.rimShadeScale < soft.rimShadeScale)
        #expect(subtle.contactHighlight > 0)

        #expect(crystal.rimHighlightScale > 1)
        #expect(crystal.sheenScale > soft.sheenScale)
        #expect(crystal.glintOpacity > 0)
        #expect(crystal.glintWidth > 0)
        #expect(crystal.ambientTintOpacity == 0)
        #expect(crystal.contactHighlight > soft.contactHighlight)
    }

    @Test("映射到既有光学参数：不改写基准 preset，且反光/折射/透明度/形变逐项生效")
    func applyingToOpticalParameters() {
        let dark = OpticalGlassParameters.dark
        let light = OpticalGlassParameters.light

        let softDark = dark.applying(qyin: .builtin, isDark: true)
        #expect(abs(softDark.rimHighlight - min(1, dark.rimHighlight * 0.72)) < 0.0001)
        #expect(abs(softDark.rimShade - min(1, dark.rimShade * 0.86)) < 0.0001)
        #expect(abs(softDark.sheenOpacity - min(0.28, dark.sheenOpacity * 0.56)) < 0.0001)
        #expect(abs(softDark.ambientTintOpacity - 0.022) < 0.0001)
        #expect(abs(softDark.contactHighlight - 0.26) < 0.0001)
        #expect(softDark.glintOpacity == 0)
        #expect(softDark.surfaceOpacity == 1)
        // 基准 preset 不被改写（旧测试与实验台依赖）
        #expect(dark.ambientTintOpacity == 0)
        #expect(dark.contactHighlight == 0)
        #expect(dark.surfaceOpacity == 1)

        let subtle = dark.applying(qyin: QyinGlassConfiguration(reflection: .subtle), isDark: true)
        #expect(subtle.rimHighlight < softDark.rimHighlight)
        #expect(subtle.sheenOpacity < softDark.sheenOpacity)
        #expect(subtle.ambientTintOpacity < softDark.ambientTintOpacity)

        let crystal = dark.applying(qyin: QyinGlassConfiguration(reflection: .crystal), isDark: true)
        #expect(crystal.rimHighlight > softDark.rimHighlight)
        #expect(crystal.sheenOpacity > softDark.sheenOpacity)
        #expect(crystal.sheenOpacity <= 0.28)
        #expect(crystal.glintOpacity > 0)
        #expect(crystal.ambientTintOpacity == 0)

        let noRefraction = light.applying(
            qyin: QyinGlassConfiguration(thickness: 2, refraction: 0, opacity: 0.4, stretch: 2),
            isDark: false
        )
        #expect(!noRefraction.refractionEnabled)
        #expect(noRefraction.refractionBend == 0)
        #expect(noRefraction.refractionMagnification == 1)
        #expect(noRefraction.rimBand > light.rimBand)
        #expect(noRefraction.refractionEdgeBand > light.refractionEdgeBand)
        #expect(noRefraction.surfaceOpacity == 0.4)
        #expect(abs(noRefraction.stretchPerVelocity - light.stretchPerVelocity * 2) < 0.0001)
        #expect(abs(noRefraction.maxStretch - light.maxStretch * 2) < 0.0001)
    }
}

@Suite("青音弹簧与按压手感")
struct QyinSpringAndPressTests {

    @Test("共用弹簧：默认 28/0.78，任意步长收敛且数值稳定")
    func springConvergence() {
        var spring = QyinSpring()
        #expect(spring.frequency == 28)
        #expect(spring.damping == 0.78)
        #expect(spring.isSettled)

        spring.target = 1
        #expect(!spring.isSettled)
        for _ in 0..<240 { spring.step(dt: 1.0 / 120) }
        #expect(spring.isSettled)
        #expect(abs(spring.value - 1) < 0.001)

        // 大 dt 被细分到 1/240s，不会发散
        var big = QyinSpring(value: 0, target: 1)
        for _ in 0..<60 { big.step(dt: 0.25) }
        #expect(big.value.isFinite)
        #expect(big.isSettled)
        #expect(abs(big.value - 1) < 0.001)

        // 0 / 负步长不推进
        var frozen = QyinSpring(value: 0.3, target: 1)
        frozen.step(dt: 0)
        frozen.step(dt: -0.1)
        #expect(frozen.value == 0.3)
    }

    @Test("按压：鼓起、拖动带阻力、松手回落，轻点等按够深再回弹")
    func pressFlow() {
        var motion = QyinPressMotion()
        motion.touch()
        #expect(motion.wave.velocity >= 23 && motion.wave.velocity <= 48)
        #expect(motion.press.target == 1)
        for _ in 0..<20 { motion.step(dt: 1.0 / 120) }
        let pressed = motion.geometry()
        #expect(pressed.press > 0.5)
        #expect(pressed.scaleX > 1)
        #expect(pressed.scaleY > 1)
        #expect(pressed.markScale > 1)

        motion.move(dx: 80, dy: 0, width: 100)
        #expect(abs(motion.offsetX.target - 0.19 * tanh(2.4 * 0.8)) < 0.0001)
        #expect(motion.offsetY.target == 0)
        for _ in 0..<20 { motion.step(dt: 1.0 / 120) }
        let dragged = motion.geometry()
        #expect(dragged.offsetX > 0)
        #expect(dragged.scaleX > dragged.scaleY)

        motion.lift(tap: false)
        #expect(!motion.isWaitingForTapRelease)
        #expect(motion.press.target == 0)
        for _ in 0..<240 { motion.step(dt: 1.0 / 120) }
        #expect(motion.isSettled)
        let settled = motion.geometry()
        #expect(settled.press < 0.002)
        #expect(abs(settled.offsetX) < 0.002)
        #expect(abs(settled.scaleX - 1) < 0.002)
        #expect(abs(settled.scaleY - 1) < 0.002)
    }

    @Test("轻点回弹：等按压达到 0.71 后用 20/0.59 回落；回弹中可再次接手")
    func tapReleaseAndRegrab() {
        var motion = QyinPressMotion()
        motion.touch()
        motion.lift(tap: true)
        #expect(motion.isWaitingForTapRelease)
        #expect(motion.press.target == 1)

        var released = false
        for _ in 0..<120 {
            motion.step(dt: 1.0 / 120)
            if !motion.isWaitingForTapRelease {
                released = true
                #expect(motion.press.value >= 0.71)
                #expect(motion.press.target == 0)
                #expect(motion.press.frequency == 20)
                #expect(motion.press.damping == 0.59)
                break
            }
        }
        #expect(released)

        // 回弹途中重新按下：保留当前弹簧值，不清零跳变
        for _ in 0..<4 { motion.step(dt: 1.0 / 120) }
        let before = motion.press.value
        motion.touch()
        #expect(motion.press.value == before)
        #expect(motion.press.target == 1)
        #expect(!motion.isWaitingForTapRelease)

        for _ in 0..<240 { motion.step(dt: 1.0 / 120) }
        #expect(motion.isSettled)
        #expect(motion.press.value > 0.99)
    }

    @Test("减少动态效果：所有按压缩放/偏移/脉冲归零")
    func reduceMotionPress() {
        var motion = QyinPressMotion()
        motion.configure(.builtin, reduceMotion: true)
        motion.touch()
        motion.move(dx: 60, dy: 30, width: 80)
        motion.lift(tap: true)
        for _ in 0..<20 { motion.step(dt: 1.0 / 120) }
        let geometry = motion.geometry()
        #expect(geometry.press == 0)
        #expect(geometry.offsetX == 0)
        #expect(geometry.offsetY == 0)
        #expect(geometry.pulse == 0)
        #expect(geometry.scaleX == 1)
        #expect(geometry.scaleY == 1)
        #expect(geometry.markScale == 1)
        #expect(motion.wave.velocity == 0)
        #expect(!motion.isWaitingForTapRelease)
    }
}

@Suite("青音连续切换栏运动")
struct QyinTabsMotionTests {

    private let first = CGRect(x: 10, y: 2, width: 80, height: 26)
    private let second = CGRect(x: 130, y: 2, width: 90, height: 26)
    private let third = CGRect(x: 260, y: 2, width: 84, height: 26)

    @Test("按下与拖动：跟随目标、按压鼓起、视觉矩形放大但不越出轨道")
    func pressAndDragPreview() {
        var motion = QyinTabsMotion(rect: first,
                                    trackLeft: 0,
                                    trackRight: 420,
                                    configuration: .builtin)
        #expect(motion.rect == first)
        #expect(!motion.isAnimating)
        #expect(motion.isSettled)

        motion.press(to: second, trackLeft: 0, trackRight: 420)
        #expect(motion.isDragging)
        #expect(motion.targetRect.midX == second.midX)
        #expect(motion.isAnimating)
        for _ in 0..<60 { motion.step(dt: 1.0 / 120) }

        let restingLike = motion.rect
        #expect(abs(restingLike.midX - second.midX) < 0.5)
        #expect(abs(restingLike.width - second.width) < 0.5)
        #expect(motion.pressAmount > 0.5)
        #expect(!motion.isSettled, "按住未松手不能收口落位")

        let visual = motion.visualRect
        #expect(visual.width > restingLike.width)
        #expect(visual.height > restingLike.height)
        #expect(visual.minX >= 0 - 0.001)
        #expect(visual.maxX <= 420 + 0.001)

        // 按住静止后时间线可以暂停出帧，但仍不落位
        for _ in 0..<120 { motion.step(dt: 1.0 / 120) }
        #expect(!motion.isAnimating)
        #expect(!motion.isSettled)

        // 拖动到第三项
        motion.move(to: third, trackLeft: 0, trackRight: 420)
        #expect(motion.targetRect.midX == third.midX)
        for _ in 0..<60 { motion.step(dt: 1.0 / 120) }
        #expect(abs(motion.rect.midX - third.midX) < 0.5)
        #expect(motion.isDragging)
    }

    @Test("速度形变：拖动时拉伸有限，静止后回落")
    func velocityStretch() {
        var motion = QyinTabsMotion(rect: first,
                                    trackLeft: 0,
                                    trackRight: 420,
                                    configuration: .builtin)
        motion.press(to: first, trackLeft: 0, trackRight: 420)
        for _ in 0..<30 { motion.step(dt: 1.0 / 120) }
        motion.move(to: third, trackLeft: 0, trackRight: 420)
        for _ in 0..<3 { motion.step(dt: 1.0 / 120) }
        #expect(abs(motion.stretchAmount) <= 2.5)
        #expect(abs(motion.sheenShift) <= 1)
        #expect(motion.velocityRatio > 0)
        #expect(motion.stretchAmount > 0)

        for _ in 0..<120 { motion.step(dt: 1.0 / 120) }
        #expect(abs(motion.velocityRatio) < 0.5)
    }

    @Test("松手与取消：有效/无效都回到给定目标并收起按压")
    func releaseAndCancel() {
        for accepted in [true, false] {
            var motion = QyinTabsMotion(rect: first,
                                        trackLeft: 0,
                                        trackRight: 420,
                                        configuration: .builtin)
            motion.press(to: second, trackLeft: 0, trackRight: 420)
            for _ in 0..<30 { motion.step(dt: 1.0 / 120) }
            motion.release(to: third, accepted: accepted, trackLeft: 0, trackRight: 420)
            #expect(!motion.isDragging)
            for _ in 0..<300 { motion.step(dt: 1.0 / 120) }
            #expect(motion.isSettled)
            #expect(!motion.isAnimating)
            #expect(abs(motion.rect.midX - third.midX) < 0.01)
            #expect(abs(motion.rect.width - third.width) < 0.01)
            #expect(motion.pressAmount < 0.005)
            #expect(motion.press.value < 0.005)
        }
    }

    @Test("程序切换：同目标不打断按压，新目标滑入并收起按压")
    func glideBehavior() {
        var motion = QyinTabsMotion(rect: first,
                                    trackLeft: 0,
                                    trackRight: 420,
                                    configuration: .builtin)
        motion.press(to: second, trackLeft: 0, trackRight: 420)
        for _ in 0..<40 { motion.step(dt: 1.0 / 120) }
        let pressBefore = motion.press.value
        motion.glide(to: second, trackLeft: 0, trackRight: 420)
        #expect(motion.isDragging)
        #expect(motion.press.value == pressBefore)

        motion.glide(to: third, trackLeft: 0, trackRight: 420)
        #expect(!motion.isDragging)
        for _ in 0..<300 { motion.step(dt: 1.0 / 120) }
        #expect(motion.isSettled)
        #expect(abs(motion.rect.midX - third.midX) < 0.01)
        #expect(motion.press.value < 0.005)
    }

    @Test("轨道约束与边缘阻力：目标夹在轨道内，阻力函数单调有界")
    func edgeResistance() {
        var motion = QyinTabsMotion(rect: first,
                                    trackLeft: 0,
                                    trackRight: 300,
                                    configuration: .builtin)
        let far = CGRect(x: 380, y: 2, width: 120, height: 26)
        motion.press(to: far, trackLeft: 0, trackRight: 300)
        for _ in 0..<120 { motion.step(dt: 1.0 / 120) }
        #expect(motion.rect.minX >= -0.01)
        #expect(motion.rect.maxX <= 300.01)
        #expect(motion.visualRect.minX >= -0.01)
        #expect(motion.visualRect.maxX <= 300.01)

        let raw: [CGFloat] = [-200, -40, 0, 40, 110, 200, 300, 500]
        let resisted = raw.map {
            QyinTabsMotion.resistedCenter(rawCenter: $0,
                                          width: 80,
                                          trackLeft: 0,
                                          trackRight: 300)
        }
        for (index, value) in resisted.enumerated() {
            #expect(value >= 40 - 0.001)
            #expect(value <= 260 + 0.001)
            if index > 0 {
                #expect(value >= resisted[index - 1] - 0.001)
            }
        }
    }

    @Test("减少动态效果：按下与松手立即落位，无形变")
    func reduceMotionTabs() {
        var motion = QyinTabsMotion(rect: first,
                                    trackLeft: 0,
                                    trackRight: 420,
                                    configuration: .builtin,
                                    reduceMotion: true)
        motion.press(to: second, trackLeft: 0, trackRight: 420)
        #expect(motion.rect == second)
        #expect(motion.pressAmount == 0)
        #expect(motion.visualRect == motion.rect)
        #expect(!motion.isDragging)
        #expect(!motion.isAnimating)
        #expect(motion.isSettled)

        motion.move(to: first, trackLeft: 0, trackRight: 420)
        #expect(motion.rect == first)
        motion.release(to: second, accepted: true, trackLeft: 0, trackRight: 420)
        #expect(motion.rect == second)
        #expect(!motion.isAnimating)
        #expect(motion.isSettled)
    }
}

@Suite("青音滑块圆钮运动")
struct QyinSliderMotionTests {

    @Test("按压与拖动：圆钮鼓起、速度驱动拉伸、松手回落并收敛")
    func sliderFlow() {
        var motion = QyinSliderMotion()
        motion.configure(.builtin)
        motion.sync(fraction: 0.2)
        #expect(abs(motion.fraction - 0.2) < 0.0001)
        #expect(motion.geometry().press == 0)
        #expect(motion.geometry().scaleX == 1)
        #expect(motion.geometry().scaleY == 1)

        motion.beginDrag()
        #expect(motion.isDragging)
        motion.drag(fraction: 0.8)
        for _ in 0..<4 { motion.step(dt: 1.0 / 120) }
        let moving = motion.geometry()
        #expect(moving.press > 0)
        #expect(moving.scaleX > 1)
        #expect(moving.scaleY > 1)
        #expect(moving.stretch > 0)
        #expect(moving.scaleX > moving.scaleY)

        for _ in 0..<60 { motion.step(dt: 1.0 / 120) }
        #expect(abs(motion.fraction - 0.8) < 0.01)

        motion.endDrag(fraction: 0.8)
        #expect(!motion.isDragging)
        for _ in 0..<300 { motion.step(dt: 1.0 / 120) }
        #expect(motion.isSettled)
        #expect(abs(motion.fraction - 0.8) < 0.001)
        let settled = motion.geometry()
        #expect(settled.press < 0.005)
        #expect(abs(settled.scaleX - 1) < 0.01)
        #expect(abs(settled.scaleY - 1) < 0.01)
    }

    @Test("程序同步与 snap：拖动中不被外部值抢目标，snap 立即落位")
    func sliderSyncAndSnap() {
        var motion = QyinSliderMotion()
        motion.configure(.builtin)
        motion.sync(fraction: 0.1)
        motion.beginDrag()
        motion.drag(fraction: 0.6)
        for _ in 0..<10 { motion.step(dt: 1.0 / 120) }
        // 拖动中外部同步不应改动目标
        motion.sync(fraction: 0.2)
        for _ in 0..<120 { motion.step(dt: 1.0 / 120) }
        #expect(abs(motion.fraction - 0.6) < 0.01)

        motion.snap()
        #expect(!motion.isDragging)
        #expect(abs(motion.fraction - 0.6) < 0.001)
        #expect(motion.geometry().press == 0)
        #expect(motion.isSettled)

        // 非拖动时程序改值走位置弹簧
        motion.sync(fraction: 0.9)
        for _ in 0..<120 { motion.step(dt: 1.0 / 120) }
        #expect(abs(motion.fraction - 0.9) < 0.002)
    }

    @Test("减少动态效果：位置直接写入，几何归零")
    func reduceMotionSlider() {
        var motion = QyinSliderMotion()
        motion.configure(.builtin, reduceMotion: true)
        motion.sync(fraction: 0.35)
        #expect(abs(motion.fraction - 0.35) < 0.0001)
        motion.sync(fraction: 0.75)
        #expect(abs(motion.fraction - 0.75) < 0.0001, "关闭动态效果时程序改值应直接落位")

        motion.beginDrag()
        motion.drag(fraction: 0.4)
        motion.step(dt: 1.0 / 120)
        let geometry = motion.geometry()
        #expect(geometry.press == 0)
        #expect(geometry.scaleX == 1)
        #expect(geometry.scaleY == 1)
        #expect(geometry.stretch == 0)
    }
}

@Suite("青音页签驱动器")
@MainActor
struct QyinSelectionAnimatorTests {

    private func target(left: CGFloat, right: CGFloat) -> LiquidSelectionTarget {
        LiquidSelectionTarget(left: left, right: right, top: 2, height: 26,
                              trackLeft: 0, trackRight: 420)
    }

    private func midX(_ target: LiquidSelectionTarget) -> CGFloat {
        (target.left + target.right) / 2
    }

    @Test("按下只预览、拖动可折返、松手确认一次并落位")
    func previewDragRelease() {
        let first = target(left: 10, right: 90)
        let second = target(left: 130, right: 220)
        let animator = LiquidSelectionAnimator(target: first)

        animator.qyinPress(from: animator.geometry,
                           to: second,
                           configuration: .builtin,
                           reduceMotion: false)
        var now = Date()
        for _ in 0..<30 {
            now = now.addingTimeInterval(1.0 / 120)
            animator.advance(now: now)
        }
        #expect(animator.qyinPressAmount > 0.5)
        #expect(animator.qyinVisualRect != nil)
        #expect(abs(animator.geometry.midX - midX(second)) < 1)

        // 拖动折返到第一项（只预览，不提交）
        animator.qyinDrag(to: first,
                          configuration: .builtin,
                          reduceMotion: false)
        for _ in 0..<30 {
            now = now.addingTimeInterval(1.0 / 120)
            animator.advance(now: now)
        }
        #expect(abs(animator.geometry.midX - midX(first)) < 1)

        // 松手确认回到第二项
        animator.qyinRelease(to: second,
                             accepted: true,
                             configuration: .builtin,
                             reduceMotion: false)
        for _ in 0..<300 {
            now = now.addingTimeInterval(1.0 / 120)
            animator.advance(now: now)
        }
        #expect(abs(animator.geometry.midX - midX(second)) < 0.5)
        #expect(abs(animator.geometry.width - (second.right - second.left)) < 0.5)
        #expect(animator.qyinPressAmount < 0.01)
    }

    @Test("程序切换与 Reduce Motion：滑入或立即落位，并清理视觉形变")
    func programmaticAndReducedMotion() {
        let first = target(left: 10, right: 90)
        let second = target(left: 130, right: 220)
        let animator = LiquidSelectionAnimator(target: first)
        animator.qyinSnap(to: first, configuration: .builtin, reduceMotion: false)
        #expect(abs(animator.geometry.midX - midX(first)) < 0.001)
        #expect(animator.qyinVisualRect != nil)

        animator.qyinGlide(to: second,
                           configuration: .builtin,
                           reduceMotion: false)
        var now = Date()
        for _ in 0..<300 {
            now = now.addingTimeInterval(1.0 / 120)
            animator.advance(now: now)
        }
        #expect(abs(animator.geometry.midX - midX(second)) < 0.5)
        #expect(animator.qyinPressAmount < 0.005)

        animator.qyinSnap(to: first, configuration: .builtin, reduceMotion: true)
        #expect(abs(animator.geometry.midX - midX(first)) < 0.001)
        #expect(animator.qyinPressAmount == 0)
        #expect(animator.qyinStretchAmount == 0)
    }
}

private extension QyinGlassProject {
    static var builtinDefaultsAreSoftAndPersistent: Bool {
        defaults.reflection == .soft && defaults.appearance == .persistent
    }
}
