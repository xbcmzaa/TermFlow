import SwiftUI
import Foundation
import TermFlowOpticalGlass

// MARK: - 青音液态玻璃：SwiftUI 逐帧驱动
//
// 纯运动逻辑在 `TermFlowOpticalGlass`（QyinSpring / QyinPressMotion / QyinSliderMotion / QyinTabsMotion），
// 这里只负责把动画时间线接到 SwiftUI 视图上，并在收口后自动暂停。

@MainActor
final class QyinSliderAnimator: ObservableObject {
    @Published private(set) var isAnimating = false
    private var motion = QyinSliderMotion()
    private(set) var isReady = false
    private var configuration = QyinGlassConfiguration.builtin
    private var reduceMotion = false
    private var lastTick: Date?
    private var epoch = 0
    private var stopScheduled = false

    var fraction: CGFloat { motion.fraction }
    var thumbGeometry: QyinThumbGeometry { motion.geometry() }

    func sync(fraction: CGFloat,
              configuration: QyinGlassConfiguration,
              reduceMotion: Bool,
              animated: Bool) {
        self.configuration = configuration
        self.reduceMotion = reduceMotion
        if reduceMotion || !animated {
            motion.configure(configuration, reduceMotion: true)
            motion.sync(fraction: fraction)
            motion.snap()
            motion.configure(configuration, reduceMotion: reduceMotion)
            isReady = true
            isAnimating = false
            lastTick = nil
            return
        }
        motion.configure(configuration, reduceMotion: false)
        motion.sync(fraction: fraction)
        if !isReady {
            motion.snap()
        }
        isReady = true
        if !motion.isSettled {
            epoch &+= 1
            if !isAnimating {
                lastTick = Date()
                isAnimating = true
            }
        }
    }

    func beginDrag(fraction: CGFloat,
                   configuration: QyinGlassConfiguration,
                   reduceMotion: Bool) {
        self.configuration = configuration
        self.reduceMotion = reduceMotion
        epoch &+= 1
        if reduceMotion {
            motion.configure(configuration, reduceMotion: true)
            motion.sync(fraction: fraction)
            motion.snap()
            isAnimating = false
            lastTick = nil
            return
        }
        motion.configure(configuration, reduceMotion: false)
        if !isReady {
            motion.sync(fraction: fraction)
        }
        motion.beginDrag()
        motion.drag(fraction: fraction)
        isReady = true
        if !isAnimating {
            lastTick = Date()
            isAnimating = true
        }
    }

    func drag(fraction: CGFloat) {
        guard !reduceMotion else {
            motion.sync(fraction: fraction)
            return
        }
        motion.drag(fraction: fraction)
        if !isAnimating {
            lastTick = Date()
            isAnimating = true
        }
    }

    func endDrag(fraction: CGFloat) {
        guard !reduceMotion else {
            motion.sync(fraction: fraction)
            motion.snap()
            isAnimating = false
            lastTick = nil
            return
        }
        motion.endDrag(fraction: fraction)
        if !isAnimating {
            lastTick = Date()
            isAnimating = true
        }
    }

    @discardableResult
    func advance(now: Date = Date()) -> (fraction: CGFloat, geometry: QyinThumbGeometry) {
        guard !reduceMotion else {
            return (motion.position.target, QyinThumbGeometry(press: 0, scaleX: 1, scaleY: 1, stretch: 0))
        }
        if let last = lastTick {
            let raw = min(max(now.timeIntervalSince(last), 0), 1.0 / 30)
            motion.step(dt: raw)
        }
        lastTick = now
        if motion.isSettled {
            if !motion.isDragging {
                motion.settlePosition()
            }
            if isAnimating, !stopScheduled {
                stopScheduled = true
                let token = epoch
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.stopScheduled = false
                    guard self.epoch == token, self.motion.isSettled else { return }
                    self.isAnimating = false
                    self.lastTick = nil
                }
            }
        }
        return (motion.fraction, motion.geometry())
    }
}

@MainActor
final class QyinPressAnimator: ObservableObject {
    @Published private(set) var isAnimating = false
    private var motion = QyinPressMotion()
    private var configuration = QyinGlassConfiguration.builtin
    private var reduceMotion = false
    private var lastTick: Date?
    private var epoch = 0
    private var stopScheduled = false

    func touch(configuration: QyinGlassConfiguration, reduceMotion: Bool) {
        self.configuration = configuration
        self.reduceMotion = reduceMotion
        epoch &+= 1
        guard !reduceMotion else {
            motion = QyinPressMotion()
            motion.configure(configuration, reduceMotion: true)
            isAnimating = false
            lastTick = nil
            return
        }
        motion.configure(configuration, reduceMotion: false)
        motion.touch()
        if !isAnimating {
            lastTick = Date()
            isAnimating = true
        }
    }

    func move(dx: CGFloat, dy: CGFloat, width: CGFloat) {
        guard !reduceMotion else { return }
        motion.move(dx: dx, dy: dy, width: width)
        if !isAnimating {
            lastTick = Date()
            isAnimating = true
        }
    }

    func lift(tap: Bool) {
        guard !reduceMotion else {
            motion = QyinPressMotion()
            motion.configure(configuration, reduceMotion: true)
            isAnimating = false
            lastTick = nil
            return
        }
        motion.lift(tap: tap)
        if !isAnimating && !motion.isSettled {
            lastTick = Date()
            isAnimating = true
        }
    }

    @discardableResult
    func advance(now: Date = Date()) -> QyinSpring.PressGeometry {
        guard !reduceMotion else {
            return QyinSpring.PressGeometry(press: 0, offsetX: 0, offsetY: 0, pulse: 0,
                                            scaleX: 1, scaleY: 1, markScale: 1)
        }
        if let last = lastTick {
            let raw = min(max(now.timeIntervalSince(last), 0), 1.0 / 30)
            motion.step(dt: raw)
        }
        lastTick = now
        if motion.isSettled, isAnimating, !stopScheduled {
            stopScheduled = true
            let token = epoch
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.stopScheduled = false
                guard self.epoch == token, self.motion.isSettled else { return }
                self.isAnimating = false
                self.lastTick = nil
            }
        }
        return motion.geometry()
    }

    func currentGeometry() -> QyinSpring.PressGeometry {
        guard isAnimating else {
            return QyinSpring.PressGeometry(press: 0, offsetX: 0, offsetY: 0, pulse: 0,
                                            scaleX: 1, scaleY: 1, markScale: 1)
        }
        return advance()
    }
}
