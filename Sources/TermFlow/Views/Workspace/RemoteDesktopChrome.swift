import SwiftUI

// MARK: - 远程桌面通用外观（TF-VNC-UI-01）
//
// RDP 与 VNC 共用同一套工具栏 / 浮层视觉：尺寸、颜色、悬停与按压反馈只在这里定义一次。
// 本文件只放纯视觉组件与宽度分档，不包含任何会话、协议或业务状态。

// MARK: 尺寸与分档

/// 远程桌面工具栏尺寸基准（RDP 与 VNC 同值）。
enum RemoteDesktopToolbarMetrics {
    /// 工具栏高度：与 RDP 会话工具栏一致，不额外增加
    static let height: CGFloat = 30
    static let horizontalPadding: CGFloat = 8
    static let groupSpacing: CGFloat = 6
    static let dividerHeight: CGFloat = 14
    /// 图标按钮命中区（视觉可更小，命中区不小于 26）
    static let iconHitSize: CGFloat = 26
    static let iconFont: CGFloat = 13
    /// 辅助文字（状态、短提示）
    static let auxiliaryFont: CGFloat = 10
    /// 主机 / 分辨率等数字信息
    static let metricsFont: CGFloat = 11
    /// 窄屏上限：小于该宽度进入 narrow
    static let narrowMaxWidth: CGFloat = 620
    /// 宽屏下限：达到该宽度进入 wide
    static let wideMinWidth: CGFloat = 900
}

/// 工具栏三级密度：宽屏平铺 / 紧凑收起文字入口 / 窄屏只留核心。
enum RemoteDesktopToolbarDensity: Equatable {
    case wide
    case compact
    case narrow

    static func resolve(for width: CGFloat) -> RemoteDesktopToolbarDensity {
        if width < RemoteDesktopToolbarMetrics.narrowMaxWidth { return .narrow }
        if width < RemoteDesktopToolbarMetrics.wideMinWidth { return .compact }
        return .wide
    }
}

// MARK: 工具栏按钮

/// 工具栏图标按钮：26×26 命中区、圆角 8；悬停提亮前景，激活用强调色，禁用降透明度。
struct RemoteDesktopToolbarButtonStyle: ButtonStyle {
    var isActive: Bool = false
    @State private var hovering = false
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(foreground)
            .frame(minWidth: RemoteDesktopToolbarMetrics.iconHitSize,
                   minHeight: RemoteDesktopToolbarMetrics.iconHitSize)
            .background(
                RoundedRectangle(cornerRadius: TermFlowControlTokens.radiusMD, style: .continuous)
                    .fill(fill(pressed: configuration.isPressed))
            )
            .contentShape(RoundedRectangle(cornerRadius: TermFlowControlTokens.radiusMD,
                                          style: .continuous))
            .opacity(isEnabled ? 1 : 0.45)
            .onHover { hovering = $0 }
            .animation(.easeOut(duration: 0.12), value: hovering)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }

    private var foreground: Color {
        if isActive { return TermFlowPalette.accent }
        return hovering ? TermFlowPalette.textPrimary : TermFlowPalette.textSecondary
    }

    private func fill(pressed: Bool) -> Color {
        if pressed { return TermFlowPalette.textPrimary.opacity(0.14) }
        if isActive { return TermFlowPalette.accent.opacity(0.14) }
        return hovering ? TermFlowPalette.textPrimary.opacity(0.06) : .clear
    }
}

/// 工具栏图标：默认继承按钮样式的前景（悬停/激活自动变色），状态色显式传入。
struct RemoteDesktopToolbarIcon: View {
    let systemName: String
    var color: Color? = nil

    var body: some View {
        if let color {
            image.foregroundStyle(color)
        } else {
            image
        }
    }

    private var image: some View {
        Image(systemName: systemName)
            .font(.system(size: RemoteDesktopToolbarMetrics.iconFont, weight: .regular))
            .symbolRenderingMode(.monochrome)
    }
}

/// 工具栏分组竖线：14pt 高，不参与文字基线。
struct RemoteDesktopToolbarDivider: View {
    var body: some View {
        Rectangle()
            .fill(TermFlowPalette.divider)
            .frame(width: 1, height: RemoteDesktopToolbarMetrics.dividerHeight)
            .padding(.horizontal, 2)
    }
}

// MARK: 浮层（Popover）组件

/// 浮层标题：14pt 强调色图标 + 13pt 半粗标题，可带右侧状态。
struct RemoteDesktopPopoverHeader<Trailing: View>: View {
    let title: String
    let systemImage: String
    var tint: Color
    let trailing: Trailing

    init(_ title: String, systemImage: String,
         tint: Color = TermFlowPalette.accent,
         @ViewBuilder trailing: () -> Trailing) {
        self.title = title
        self.systemImage = systemImage
        self.tint = tint
        self.trailing = trailing()
    }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: systemImage)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(tint)
                .frame(width: 18, alignment: .leading)
            Text(title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(TermFlowPalette.textPrimary)
            Spacer(minLength: 8)
            trailing
        }
    }
}

extension RemoteDesktopPopoverHeader where Trailing == EmptyView {
    init(_ title: String, systemImage: String,
         tint: Color = TermFlowPalette.accent) {
        self.init(title, systemImage: systemImage, tint: tint) { EmptyView() }
    }
}

/// 浮层统一容器：16pt 内边距 + 固定宽度。
struct RemoteDesktopPopoverSurface: ViewModifier {
    var width: CGFloat = 340

    func body(content: Content) -> some View {
        content
            .padding(16)
            .frame(width: width)
            .background(TermFlowPalette.windowBackground)
    }
}

/// 浮层分组：统一 8pt 圆角、半透明底色与内边距。
struct RemoteDesktopPopoverGroup<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            content
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(TermFlowPalette.panelBackground.opacity(0.55))
        )
    }
}

/// 浮层分组标题：11pt 半粗 + 可选右侧说明。
struct RemoteDesktopPopoverSectionTitle<Trailing: View>: View {
    let title: String
    let trailing: Trailing

    init(_ title: String, @ViewBuilder trailing: () -> Trailing) {
        self.title = title
        self.trailing = trailing()
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(TermFlowPalette.textPrimary)
            Spacer(minLength: 8)
            trailing
        }
    }
}

extension RemoteDesktopPopoverSectionTitle where Trailing == EmptyView {
    init(_ title: String) { self.init(title) { EmptyView() } }
}

/// 浮层标签 + 右侧控件行：开关 / 下拉统一对齐方式与最小间距。
struct RemoteDesktopPopoverControlRow<Control: View>: View {
    let title: String
    var systemImage: String?
    let control: Control

    init(_ title: String, systemImage: String? = nil,
         @ViewBuilder control: () -> Control) {
        self.title = title
        self.systemImage = systemImage
        self.control = control()
    }

    var body: some View {
        HStack(spacing: 8) {
            if let systemImage {
                Label(title, systemImage: systemImage)
                    .font(.system(size: 11))
            } else {
                Text(title).font(.system(size: 11))
            }
            Spacer(minLength: 8)
            control
        }
    }
}

/// 浮层空态：统一图标/标题/说明与虚线容器。
struct RemoteDesktopPopoverEmptyState: View {
    let title: String
    var systemImage: String = "tray"
    let message: String

    var body: some View {
        VStack(spacing: 6) {
            Image(systemName: systemImage)
                .font(.system(size: 18, weight: .light))
                .foregroundStyle(TermFlowPalette.textTertiary)
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(TermFlowPalette.textSecondary)
            Text(message)
                .font(.system(size: 10))
                .foregroundStyle(TermFlowPalette.textTertiary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 20)
        .padding(.horizontal, 14)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(TermFlowPalette.panelBackground.opacity(0.5))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(TermFlowPalette.divider,
                                      style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
                )
        )
    }
}

/// 浮层说明文字：10pt 次级色，统一行距。
struct RemoteDesktopPopoverFooter: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 10))
            .foregroundStyle(TermFlowPalette.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
            .lineSpacing(2)
    }
}
