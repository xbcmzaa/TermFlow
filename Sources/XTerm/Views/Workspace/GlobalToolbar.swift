import SwiftUI

// MARK: - 顶部全局工具条（v0.14.0：单行 unified toolbar）
// v0.14.0（设计重构，依据 Apple HIG）：
//  - 取消“工作台/Workspace”选择器（原下拉只有“默认工作台”+ 两个未实现的 Phase 2 占位项）；
//  - 顶部由“红绿灯占位 + 40 工具条 + 34 重复留白 + 各列二次 padding”压成单行 44pt；
//  - HIG 三区：leading（红绿灯让位 + 品牌 + 当前会话）/ trailing（搜索 + 外观 + 设置）；
//  - 图标按钮命中区 28×28（HIG macOS 默认控制尺寸），文字 11–12pt（macOS 默认 13pt 的紧凑层级）。

struct GlobalToolbar: View {
    /// 当前活动会话名（窗口上下文标题，HIG：短标题、不用应用名代替）
    var contextTitle: String = "未连接"
    /// 当前会话地址（user@host）
    var contextSubtitle: String?
    var onOpenPalette: () -> Void

    @Environment(\.openSettings) private var openSettings
    @ObservedObject private var settings = TerminalSettings.shared
    @State private var showThemeMenu = false

    var body: some View {
        HStack(spacing: 10) {
            // 红绿灯让位区（系统按钮浮于其上，宽度容纳三键 + 边距）
            Color.clear.frame(width: 84)

            brand

            Rectangle()
                .fill(TermFlowPalette.divider)
                .frame(width: 1, height: 14)
                .padding(.horizontal, 1)

            context

            Spacer(minLength: 16)

            searchButton
                .frame(width: 200)

            Spacer(minLength: 16)

            HStack(spacing: 2) {
                toolbarIcon(system: themeIcon, active: false, help: "外观") {
                    showThemeMenu.toggle()
                }
                .popover(isPresented: $showThemeMenu, arrowEdge: .bottom) {
                    ThemeMenuPopover()
                }
                toolbarIcon(system: "gearshape", active: false, help: "设置（⌘,）") {
                    openSettings()
                }
            }
        }
        .padding(.trailing, 12)
        .frame(height: TermFlowPalette.toolbarHeight)
        .background(alignment: .top) {
            TermFlowPalette.toolbarBackground
                .overlay(alignment: .bottom) {
                    Rectangle().fill(TermFlowPalette.divider).frame(height: 1)
                }
        }
    }

    // MARK: 品牌

    private var brand: some View {
        HStack(spacing: 7) {
            RoundedRectangle(cornerRadius: 5)
                .fill(TermFlowPalette.accent)
                .frame(width: 20, height: 20)
                .overlay(
                    Text("T")
                        .font(.system(size: 12, weight: .bold, design: .rounded))
                        .foregroundStyle(.white)
                )
            Text("TermFlow")
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(TermFlowPalette.textPrimary)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("TermFlow")
    }

    // MARK: 当前会话（把原来的空白区变成有用上下文）

    private var context: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(contextTitle)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(TermFlowPalette.textPrimary)
            if let contextSubtitle, !contextSubtitle.isEmpty {
                Text(contextSubtitle)
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundStyle(TermFlowPalette.textTertiary)
            }
        }
        .lineLimit(1)
        .frame(maxWidth: 240, alignment: .leading)
        .help(contextSubtitle.map { "\(contextTitle) · \($0)" } ?? contextTitle)
    }

    // MARK: 搜索 / 命令面板

    private var searchButton: some View {
        Button(action: onOpenPalette) {
            HStack(spacing: 5) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11, weight: .medium))
                Text("搜索")
                    .font(.system(size: 11))
                Text("⌘K")
                    .font(.system(size: 9, weight: .semibold))
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(
                        RoundedRectangle(cornerRadius: 3)
                            .fill(TermFlowPalette.windowBackground.opacity(0.7))
                    )
                    .foregroundStyle(TermFlowPalette.textTertiary)
            }
            .foregroundStyle(TermFlowPalette.textSecondary)
            .padding(.horizontal, 9)
            .frame(height: 24)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(TermFlowPalette.panelSubBackground)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(TermFlowPalette.divider.opacity(0.9))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("命令面板（⌘K）")
    }

    // MARK: 工具栏图标按钮

    private var themeIcon: String {
        if settings.appearance == "dark" { return "moon.fill" }
        if settings.appearance == "light" { return "sun.max.fill" }
        return "circle.lefthalf.filled"
    }

    private func toolbarIcon(system: String, active: Bool, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: system)
                .font(.system(size: 12))
                .foregroundStyle(active ? TermFlowPalette.accent : TermFlowPalette.textSecondary)
                .frame(width: 28, height: 28)
                .background(
                    RoundedRectangle(cornerRadius: 6)
                        .fill(active ? TermFlowPalette.rowSelected : Color.clear)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
    }
}

// MARK: - 外观菜单（跟随系统 / 浅色 / 深色；写入 TerminalSettings.appearance 持久化）

struct ThemeMenuPopover: View {
    @ObservedObject private var settings = TerminalSettings.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("外观")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(TermFlowPalette.textSecondary)
                .padding(.horizontal, 10)
                .padding(.top, 8)
                .padding(.bottom, 4)

            ForEach([("跟随系统", "system"), ("浅色", "light"), ("深色", "dark")], id: \.0) { pair in
                ThemeRow(title: pair.0, value: pair.1, isCurrent: settings.appearance == pair.1) {
                    settings.appearance = pair.1
                }
            }
            .padding(.horizontal, 6)
            .padding(.bottom, 8)
        }
        .frame(width: 160)
        .background(TermFlowPalette.controlBackground)
    }
}

private struct ThemeRow: View {
    let title: String
    let value: String
    let isCurrent: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack {
                Text(title)
                    .font(.system(size: 12))
                    .foregroundStyle(TermFlowPalette.textPrimary)
                Spacer()
                if isCurrent {
                    Image(systemName: "checkmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(TermFlowPalette.accent)
                }
            }
            .padding(.horizontal, 8)
            .frame(height: 26)
            .background(RoundedRectangle(cornerRadius: 6).fill(hovering ? TermFlowPalette.rowHover : Color.clear))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}