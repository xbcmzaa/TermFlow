import SwiftUI
import TermFlowOpticalGlass

// MARK: - TF-LIQUID-GLASS-02 修复验证：钥匙串面板分段控件复现
//
// 复现钥匙串面板顶部「身份 / SSH 密钥 / 证书 / 凭据」的等宽分段控件：
// · 修复前（legacy）：指示器 = 页签矩形内缩 2.5pt，无内容内边距，文字参与压缩优先级
// · 修复后（fixed） ：内容内边距 5pt + 指示器按实测内容（图标 + 文字 + 内边距）测量
// 与正式组件共用同一套几何计算（OpticalSegmentedLens）与同一份字号。

private struct PickerFramesKey: PreferenceKey {
    static var defaultValue: [Int: CGRect] { [:] }
    static func reduce(value: inout [Int: CGRect], nextValue: () -> [Int: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

struct KeychainPickerScene: View {
    enum Variant: String {
        case legacy
        case fixed
    }

    var width: CGFloat
    var scheme: ColorScheme
    var variant: Variant
    var selected: Int = 1          // 「SSH 密钥」——反馈中溢出的那一项
    var reduceMotion: Bool = false
    /// 自定义文案（验证其他语言）
    var customTitles: [String]? = nil
    /// 是否绘制图标（窄侧栏下改为纯文字，给标签腾空间）
    var showsIcons: Bool = true

    @State private var itemFrames: [Int: CGRect] = [:]
    @State private var contentFrames: [Int: CGRect] = [:]

    private let defaultTitles = ["身份", "SSH 密钥", "证书", "凭据"]

    private var titles: [String] { customTitles ?? defaultTitles }
    private let icons = ["person.crop.circle", "key.horizontal.fill", "checkmark.seal", "lock.shield"]
    private let barHeight: CGFloat = 34
    private let inset: CGFloat = 2.5
    private let spacing: CGFloat = 2

    private var parameters: OpticalGlassParameters {
        scheme == .dark ? .dark : .light
    }

    private var itemWidth: CGFloat {
        (width - 4 - spacing * 3) / 4
    }

    private var lens: OpticalGlassGeometry {
        let frame = itemFrames[selected] ?? .zero
        guard frame.width > 1 else { return .zero }
        let left: CGFloat
        let right: CGFloat
        switch variant {
        case .legacy:
            left = frame.minX + inset
            right = frame.maxX - inset
        case .fixed:
            let bounds = OpticalSegmentedLens.horizontalBounds(itemRect: frame,
                                                               contentRect: contentFrames[selected],
                                                               inset: inset)
            left = bounds.left
            right = bounds.right
        }
        let rect = CGRect(x: left, y: frame.minY + inset, width: max(right - left, 4),
                          height: max(frame.height - inset * 2, 2))
        return OpticalGlassGeometry(rect: rect, cornerRadius: rect.height * 0.46)
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            barBackground
            lensView
            items
        }
        .frame(width: width, height: barHeight)
        .coordinateSpace(name: "picker")
        .background(scheme == .dark
                    ? Color(red: 0.086, green: 0.094, blue: 0.114)
                    : Color.white)
        .onPreferenceChange(PickerFramesKey.self) { frames in
            // 两种测量共用同一个 key，用奇偶区分：item 用正下标，content 用 100+ 下标
            var items: [Int: CGRect] = [:]
            var contents: [Int: CGRect] = [:]
            for (key, value) in frames {
                if key >= 100 { contents[key - 100] = value } else { items[key] = value }
            }
            itemFrames = items
            contentFrames = contents
        }
        .environment(\.colorScheme, scheme)
    }

    @ViewBuilder
    private var lensView: some View {
        if #available(macOS 26.0, *) {
            OpticalGlassContainer(spacing: 0) {
                OpticalGlassLens(geometry: lens,
                                 parameters: parameters,
                                 phase: .resting,
                                 sheenShift: 0)
            }
            .allowsHitTesting(false)
        }
    }

    private var barBackground: some View {
        let shape = Capsule(style: .continuous)
        return ZStack {
            shape.fill(LinearGradient(colors: scheme == .dark
                                      ? [Color.white.opacity(0.09), Color.white.opacity(0.04)]
                                      : [Color(white: 0.976), Color.white],
                                      startPoint: .top, endPoint: .bottom))
            shape.strokeBorder(scheme == .dark ? Color.white.opacity(0.12) : Color.black.opacity(0.07),
                               lineWidth: 1)
        }
        .opticalGlassRefraction(geometry: lens,
                                parameters: parameters,
                                isEnabled: !reduceMotion)
    }

    private var items: some View {
        HStack(spacing: spacing) {
            ForEach(0..<4, id: \.self) { index in
                let isSelected = index == selected
                HStack(spacing: showsIcons ? (variant == .legacy ? 5 : 4) : 0) {
                    if showsIcons {
                        Image(systemName: icons[index])
                            .font(.system(size: 12, weight: .medium))
                    }
                    Text(titles[index])
                        .font(.system(size: 12, weight: isSelected ? .semibold : .regular))
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                        .layoutPriority(variant == .legacy ? 1 : 0)
                }
                .foregroundStyle(isSelected
                                 ? (scheme == .dark ? Color.white : Color.black)
                                 : (scheme == .dark ? Color.white.opacity(0.55) : Color.black.opacity(0.45)))
                .padding(.horizontal, variant == .legacy ? 0 : 5)
                .background {
                    GeometryReader { proxy in
                        Color.clear.preference(
                            key: PickerFramesKey.self,
                            value: [100 + index: proxy.frame(in: .named("picker"))]
                        )
                    }
                }
                .frame(width: itemWidth, height: barHeight)
                .background {
                    GeometryReader { proxy in
                        Color.clear.preference(
                            key: PickerFramesKey.self,
                            value: [index: proxy.frame(in: .named("picker"))]
                        )
                    }
                }
            }
        }
        .padding(2)
        .opticalGlassRefraction(geometry: lens,
                                parameters: parameters,
                                isEnabled: !reduceMotion)
    }
}
