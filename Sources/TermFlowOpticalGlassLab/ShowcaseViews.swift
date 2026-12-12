import SwiftUI
import AppKit
import TermFlowOpticalGlass

// MARK: - TF-LIQUID-GLASS-02：Liquid Glass 实验台场景
//
// 只用于开发期视觉验收：7 类背景 × 静止 / 悬停 / 按住 / 拖动 / 形变中 × 暗色 / 浅色，
// 并保留一份「当前版本」对照（旧实现：实心灰块 + 系统玻璃，无折射、无边缘、无反射）。
// 不进入正式用户界面。

// MARK: 背景

enum ShowcaseBackground: String, CaseIterable {
    case darkSolid
    case darkGradient
    case lightSolid
    case lightGradient
    case textured
    case colorful
    case termFlowWindow

    var title: String {
        switch self {
        case .darkSolid: return "深色纯色"
        case .darkGradient: return "深色渐变"
        case .lightSolid: return "浅色纯色"
        case .lightGradient: return "浅色渐变"
        case .textured: return "有纹理背景"
        case .colorful: return "彩色背景"
        case .termFlowWindow: return "TermFlow 窗口背景"
        }
    }

    /// 该背景需要的配色方案
    var scheme: ColorScheme {
        switch self {
        case .darkSolid, .darkGradient: return .dark
        case .lightSolid, .lightGradient: return .light
        case .textured, .colorful, .termFlowWindow: return .dark
        }
    }
}

// MARK: 实现对照

enum ShowcaseImplementation: String {
    /// 当前版本（改造前）：实心灰块 / 系统玻璃，无折射、无边缘、无反射、无形变
    case legacy
    /// 新原型：系统玻璃 + 折射 + 边缘厚度 + 表面反射 + 形变
    case optical

    var title: String {
        switch self {
        case .legacy: return "当前版本"
        case .optical: return "新原型"
        }
    }
}

// MARK: 状态

enum ShowcaseState: String, CaseIterable {
    case resting
    case hovering
    case pressed
    case dragging
    case stretched

    var title: String {
        switch self {
        case .resting: return "静止"
        case .hovering: return "悬停"
        case .pressed: return "按住"
        case .dragging: return "拖动"
        case .stretched: return "连续切换（形变中）"
        }
    }

    var phase: OpticalGlassPhase {
        switch self {
        case .resting: return .resting
        case .hovering: return .hovering
        case .pressed: return .pressed
        case .dragging: return .dragging
        case .stretched: return .dragging
        }
    }

    /// 形变量（模拟高速移动中途）
    var stretchAmount: CGFloat {
        self == .stretched ? 3.4 : 0
    }

    var sheenShift: CGFloat {
        self == .stretched ? 0.7 : 0
    }
}

// MARK: - 场景视图

struct ShowcaseScene: View {
    var background: ShowcaseBackground
    var implementation: ShowcaseImplementation
    var state: ShowcaseState
    /// 选中项下标（0…3）
    var selected: Int = 1
    /// 展示尺寸（宽 × 高，pt）
    var size = CGSize(width: 760, height: 420)
    /// 调参模式：临时覆盖参数（正常场景为 nil）
    var parameterOverride: OpticalGlassParameters? = nil

    @Environment(\.colorScheme) private var colorScheme

    private var scheme: ColorScheme { background.scheme }

    private var parameters: OpticalGlassParameters {
        parameterOverride ?? (scheme == .dark ? .dark : .light)
    }

    var body: some View {
        ZStack {
            backgroundLayer
            VStack(spacing: 18) {
                floatingLens
                Spacer(minLength: 0)
                bar
                caption
            }
            .padding(.horizontal, 48)
            .padding(.vertical, 28)
        }
        .frame(width: size.width, height: size.height)
        .environment(\.colorScheme, scheme)
        .preferredColorScheme(scheme)
    }

    // MARK: 浮在背景上的透镜（放大/折射最直观的一处）

    private var floatingLens: some View {
        let geometry = floatingGeometry
        return ZStack(alignment: .topLeading) {
            Color.clear
            if implementation == .optical {
                OpticalGlassLens(geometry: geometry,
                                 parameters: parameters,
                                 phase: state.phase,
                                 sheenShift: state.sheenShift)
            } else {
                legacyLens(geometry: geometry)
            }
        }
        .frame(width: size.width - 96, height: 96, alignment: .topLeading)
    }

    private var floatingGeometry: OpticalGlassGeometry {
        let rect = CGRect(x: 12, y: 18, width: 210, height: 62)
        return OpticalGlassGeometry(rect: stretchedRect(rect), cornerRadius: 20)
    }

    private func stretchedRect(_ rect: CGRect) -> CGRect {
        OpticalGlassStretch(amount: state.stretchAmount,
                            sheenShift: state.sheenShift,
                            squashRatio: parameters.squashRatio)
            .applied(to: rect)
    }

    // MARK: 页签栏（真实集成形态）

    private var barWidth: CGFloat { size.width - 96 }
    private let itemCount = 4
    private let labels = ["会话", "文件", "监控", "日志"]

    private var itemWidth: CGFloat { (barWidth - 4) / CGFloat(itemCount) }

    private var barHeight: CGFloat { 34 }

    private func itemRect(_ index: Int) -> CGRect {
        let left = 2 + (itemWidth + 2) * CGFloat(index)
        return CGRect(x: left, y: 0, width: itemWidth, height: barHeight)
    }

    private var lensGeometry: OpticalGlassGeometry {
        let base = itemRect(selected).insetBy(dx: 2.5, dy: 2.5)
        let inflate: CGFloat = state.phase.isEngaged ? 5.5 : 3.5
        let rect = base.insetBy(dx: -inflate, dy: -inflate / 1.6)
        return OpticalGlassGeometry(rect: stretchedRect(rect), cornerRadius: 15)
    }

    private var bar: some View {
        let geometry = lensGeometry
        let refracting = implementation == .optical && state.phase.isEngaged
        return ZStack(alignment: .topLeading) {
            barBackground
                .opticalGlassRefraction(geometry: geometry,
                                        parameters: parameters,
                                        isEnabled: refracting)
            if implementation == .optical {
                OpticalGlassContainer {
                    OpticalGlassLens(geometry: geometry,
                                     parameters: parameters,
                                     phase: state.phase,
                                     sheenShift: state.sheenShift)
                }
            } else {
                legacyLens(geometry: geometry)
            }
            labelsRow
                .opticalGlassRefraction(geometry: geometry,
                                        parameters: parameters,
                                        isEnabled: refracting)
        }
        .frame(width: barWidth, height: barHeight)
    }

    private var barBackground: some View {
        let shape = RoundedRectangle(cornerRadius: barHeight / 2, style: .continuous)
        return ZStack {
            shape.fill(
                LinearGradient(colors: scheme == .dark
                               ? [Color.white.opacity(0.10), Color.white.opacity(0.045)]
                               : [Color(white: 0.972), Color.white],
                               startPoint: .top, endPoint: .bottom)
            )
            shape.strokeBorder(scheme == .dark ? Color.white.opacity(0.12) : Color.black.opacity(0.07),
                               lineWidth: 1)
        }
    }

    private var labelsRow: some View {
        HStack(spacing: 2) {
            ForEach(0..<itemCount, id: \.self) { index in
                Text(labels[index])
                    .font(.system(size: 12, weight: index == selected ? .semibold : .regular))
                    .foregroundStyle(index == selected
                                     ? (scheme == .dark ? Color.white : Color.black)
                                     : (scheme == .dark ? Color.white.opacity(0.55) : Color.black.opacity(0.45)))
                    .frame(width: itemWidth, height: barHeight - 4)
            }
        }
        .padding(2)
    }

    // MARK: 旧实现（对照）

    private func legacyLens(geometry: OpticalGlassGeometry) -> some View {
        let shape = OpticalGlassShape(geometry: geometry)
        let filling: Color = scheme == .dark ? Color.white.opacity(0.18) : Color.black.opacity(0.165)
        return ZStack {
            if state.phase.isEngaged {
                if #available(macOS 26.0, *) {
                    Color.clear
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .glassEffect(.regular.interactive(), in: shape)
                } else {
                    shape.fill(.thinMaterial)
                }
            } else {
                shape.fill(filling)
            }
        }
    }

    var captionText: String {
        "\(background.title) · \(implementation.title) · \(state.title)"
    }

    private var caption: some View {
        HStack(spacing: 8) {
            Text(captionText)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(scheme == .dark ? Color.white.opacity(0.75) : Color.black.opacity(0.55))
            Spacer(minLength: 0)
            Text(scheme == .dark ? "Dark" : "Light")
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .foregroundStyle(scheme == .dark ? Color.white.opacity(0.5) : Color.black.opacity(0.4))
        }
    }

    // MARK: 背景

    @ViewBuilder
    private var backgroundLayer: some View {
        switch background {
        case .darkSolid:
            Color(white: 0.105)
        case .darkGradient:
            LinearGradient(colors: [Color(red: 0.06, green: 0.07, blue: 0.12),
                                    Color(red: 0.16, green: 0.10, blue: 0.24),
                                    Color(red: 0.05, green: 0.13, blue: 0.20)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
        case .lightSolid:
            Color(white: 0.965)
        case .lightGradient:
            LinearGradient(colors: [Color(red: 0.90, green: 0.93, blue: 0.98),
                                    Color.white,
                                    Color(red: 0.95, green: 0.94, blue: 0.90)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
        case .textured:
            texturedBackground
        case .colorful:
            colorfulBackground
        case .termFlowWindow:
            termFlowWindowBackground
        }
    }

    private var texturedBackground: some View {
        ZStack {
            LinearGradient(colors: [Color(red: 0.10, green: 0.11, blue: 0.13),
                                    Color(red: 0.06, green: 0.07, blue: 0.09)],
                           startPoint: .top, endPoint: .bottom)
            Canvas { context, canvasSize in
                // 细网格 + 文字行：给透镜足够的高频内容做放大与弯折
                var grid = Path()
                let step: CGFloat = 22
                var x: CGFloat = 0
                while x < canvasSize.width {
                    grid.move(to: CGPoint(x: x, y: 0))
                    grid.addLine(to: CGPoint(x: x, y: canvasSize.height))
                    x += step
                }
                var y: CGFloat = 0
                while y < canvasSize.height {
                    grid.move(to: CGPoint(x: 0, y: y))
                    grid.addLine(to: CGPoint(x: canvasSize.width, y: y))
                    y += step
                }
                context.stroke(grid, with: .color(.white.opacity(0.10)), lineWidth: 0.8)

                var dots = Path()
                var row = 0
                while row < Int(canvasSize.height / 44) {
                    var column = 0
                    while column < Int(canvasSize.width / 44) {
                        let center = CGPoint(x: CGFloat(column) * 44 + 16,
                                             y: CGFloat(row) * 44 + 16)
                        dots.addEllipse(in: CGRect(x: center.x - 5, y: center.y - 5,
                                                   width: 10, height: 10))
                        column += 1
                    }
                    row += 1
                }
                context.fill(dots, with: .color(Color(red: 0.4, green: 0.75, blue: 0.95).opacity(0.35)))

                for index in 0..<9 {
                    let text = Text("0123456789 abcdefgh TERMFLOW \(index)")
                        .font(.system(size: 13, weight: .medium, design: .monospaced))
                        .foregroundColor(.white.opacity(0.22))
                    context.draw(text, at: CGPoint(x: 30, y: 150 + CGFloat(index) * 26),
                                 anchor: .leading)
                }
            }
        }
    }

    private var colorfulBackground: some View {
        ZStack {
            LinearGradient(colors: [Color(red: 0.98, green: 0.42, blue: 0.35),
                                    Color(red: 0.86, green: 0.24, blue: 0.62),
                                    Color(red: 0.20, green: 0.42, blue: 0.95)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
            Circle().fill(Color(red: 1.0, green: 0.85, blue: 0.25).opacity(0.75))
                .frame(width: 260, height: 260)
                .offset(x: 180, y: -120)
            Circle().fill(Color(red: 0.10, green: 0.85, blue: 0.75).opacity(0.6))
                .frame(width: 220, height: 220)
                .offset(x: -200, y: 90)
        }
    }

    private var termFlowWindowBackground: some View {
        // 复刻正式窗口：面板底色 + 侧栏分块 + 分隔线，玻璃就压在它上面
        ZStack {
            (scheme == .dark ? Color(red: 0.086, green: 0.094, blue: 0.114)
                             : Color.white)
            HStack(spacing: 0) {
                (scheme == .dark ? Color(red: 0.11, green: 0.12, blue: 0.14)
                                 : Color(white: 0.97))
                    .frame(width: 190)
                Rectangle()
                    .fill(scheme == .dark ? Color.white.opacity(0.08) : Color.black.opacity(0.07))
                    .frame(width: 1)
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(0..<6, id: \.self) { index in
                        RoundedRectangle(cornerRadius: 6)
                            .fill(scheme == .dark ? Color.white.opacity(0.055)
                                                  : Color.black.opacity(0.05))
                            .frame(width: CGFloat(180 + (index % 3) * 60), height: 14)
                    }
                    Spacer(minLength: 0)
                }
                .padding(24)
                Spacer(minLength: 0)
            }
        }
    }
}
