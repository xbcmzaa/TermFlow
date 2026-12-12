import SwiftUI
import AppKit
import TermFlowOpticalGlass

// MARK: - TF-LIQUID-GLASS-02：渲染成本测量
//
// 两种场景：
//   · idle  —— 静止画面（玻璃与折射都在，但没有任何动画）
//   · anim  —— 连续逐帧运动（透镜每帧换位置 + 形变 + 折射 + 边缘着色器）
//
// 用 TimelineView 的真实出帧数 + getrusage 的 CPU 时间作为证据：
// 静止时应当几乎不出帧；运动时帧率应贴近屏幕刷新上限，CPU 增量克制。

final class FrameCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var frames = 0

    func tick() {
        lock.lock()
        frames += 1
        lock.unlock()
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return frames
    }
}

struct BenchBar: View {
    var date: Date
    var scheme: ColorScheme
    var counter: FrameCounter
    var animated: Bool
    /// 关闭自定义光学（折射 / 边缘 / 反射），只留系统玻璃：用于拆分渲染成本
    var opticsEnabled: Bool = true
    var lensCount: Int = 1

    private var parameters: OpticalGlassParameters {
        var value = scheme == .dark ? OpticalGlassParameters.dark : .light
        if !opticsEnabled {
            value.refractionEnabled = false
            value.rimHighlight = 0
            value.rimShade = 0
            value.sheenOpacity = 0
        }
        return value
    }

    var body: some View {
        let time = date.timeIntervalSinceReferenceDate
        let barWidth: CGFloat = 640
        let barHeight: CGFloat = 34
        let itemWidth = (barWidth - 4) / 4
        let phase: OpticalGlassPhase = animated ? .dragging : .resting
        let position: CGFloat = animated
            ? (sin(time * 2.4) * 0.5 + 0.5) * (barWidth - itemWidth - 8)
            : itemWidth + 2
        let stretch = OpticalGlassStretch(amount: animated ? 3.2 * abs(sin(time * 3.1)) : 0,
                                          sheenShift: animated ? sin(time * 3.1) : 0,
                                          squashRatio: parameters.squashRatio)
        let rect = stretch.applied(to: CGRect(x: position, y: 2.5, width: itemWidth - 5,
                                              height: barHeight - 5))
        let lens = OpticalGlassGeometry(rect: rect, cornerRadius: 14)
        let refracting = animated

        return ZStack(alignment: .topLeading) {
            counterView
            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: barHeight / 2, style: .continuous)
                    .fill(LinearGradient(colors: scheme == .dark
                                         ? [Color.white.opacity(0.10), Color.white.opacity(0.045)]
                                         : [Color(white: 0.972), Color.white],
                                         startPoint: .top, endPoint: .bottom))
                    .opticalGlassRefraction(geometry: lens,
                                            parameters: parameters,
                                            isEnabled: refracting)
                OpticalGlassContainer(spacing: 0) {
                    OpticalGlassLens(geometry: lens,
                                     parameters: parameters,
                                     phase: phase,
                                     sheenShift: stretch.sheenShift)
                }
                HStack(spacing: 2) {
                    ForEach(0..<4, id: \.self) { index in
                        Text(["会话", "文件", "监控", "日志"][index])
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(scheme == .dark ? Color.white : Color.black)
                            .frame(width: itemWidth, height: barHeight - 4)
                    }
                }
                .padding(2)
                .opticalGlassRefraction(geometry: lens,
                                        parameters: parameters,
                                        isEnabled: refracting)
            }
            .frame(width: barWidth, height: barHeight)
            .offset(x: 40, y: 120)
        }
        .frame(width: 720, height: 200)
    }

    private var counterView: some View {
        Color.clear
            .frame(width: 1, height: 1)
            .onAppear { counter.tick() }
            .onChange(of: date) { _, _ in counter.tick() }
    }
}

struct BenchScene: View {
    var scheme: ColorScheme
    var animated: Bool
    var counter: FrameCounter
    var opticsEnabled: Bool = true

    var body: some View {
        ZStack {
            LinearGradient(colors: scheme == .dark
                           ? [Color(red: 0.07, green: 0.08, blue: 0.10), Color(red: 0.04, green: 0.05, blue: 0.07)]
                           : [Color(white: 0.95), Color.white],
                           startPoint: .top, endPoint: .bottom)
            if animated {
                TimelineView(.animation(minimumInterval: 1.0 / 120)) { timeline in
                    BenchBar(date: timeline.date, scheme: scheme, counter: counter,
                             animated: true, opticsEnabled: opticsEnabled)
                }
            } else {
                BenchBar(date: Date(), scheme: scheme, counter: counter,
                         animated: false, opticsEnabled: opticsEnabled)
            }
        }
        .frame(width: 720, height: 200)
        .environment(\.colorScheme, scheme)
    }
}
