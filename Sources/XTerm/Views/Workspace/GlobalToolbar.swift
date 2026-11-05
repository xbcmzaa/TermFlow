import SwiftUI

// MARK: - 顶部全局工具条（v0.14.0 单行 unified；v0.20.1 液态玻璃）
// v0.20.1（用户反馈）：
//  - 移除品牌右侧的“当前连接信息”（会话名 + 地址）——顶部不再显示连接上下文；
//  - 图标/搜索按钮在 macOS 26+ 采用系统 Liquid Glass 按钮样式（.glass），
//    悬浮玻璃质感 + 按压交互形变，跟随 Apple 新设计语言；15/25 回退既有手绘样式。
// v0.14.0 设计保留：红绿灯让位 84pt；图标命中区 28×28；文字 11–12pt 紧凑层级。

struct GlobalToolbar: View {
    var onOpenPalette: () -> Void

    @ObservedObject private var settings = TerminalSettings.shared
    @State private var showThemeMenu = false

    var body: some View {
        HStack(spacing: 10) {
            // 红绿灯让位区（系统按钮浮于其上，宽度容纳三键 + 边距）
            Color.clear.frame(width: 84)

            brand

            Spacer(minLength: 16)

            toolbarIcon(system: themeIcon, active: false, help: "外观") {
                showThemeMenu.toggle()
            }
            .popover(isPresented: $showThemeMenu, arrowEdge: .bottom) {
                ThemeMenuPopover()
            }

            searchButton
                .frame(width: 200)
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

    // MARK: 搜索 / 命令面板（macOS 26+ 液态玻璃按钮）

    @ViewBuilder
    private var searchButton: some View {
        if #available(macOS 26.0, *) {
            Button(action: onOpenPalette) {
                searchLabel
            }
            .buttonStyle(.glass)
            .help("命令面板（⌘K）")
        } else {
            Button(action: onOpenPalette) {
                searchLabel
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
    }

    private var searchLabel: some View {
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
        .contentShape(Rectangle())
    }

    // MARK: 工具栏图标按钮

    private var themeIcon: String {
        if settings.appearance == "dark" { return "moon.fill" }
        if settings.appearance == "light" { return "sun.max.fill" }
        return "circle.lefthalf.filled"
    }

    @ViewBuilder
    private func toolbarIcon(system: String, active: Bool, help: String, action: @escaping () -> Void) -> some View {
        if #available(macOS 26.0, *) {
            Button(action: action) {
                iconLabel(system: system, active: active)
            }
            .buttonStyle(.glass)
            .help(help)
        } else {
            Button(action: action) {
                iconLabel(system: system, active: active)
            }
            .buttonStyle(.plain)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(active ? TermFlowPalette.rowSelected : Color.clear)
            )
            .help(help)
        }
    }

    private func iconLabel(system: String, active: Bool) -> some View {
        Image(systemName: system)
            .font(.system(size: 12))
            .foregroundStyle(active ? TermFlowPalette.accent : TermFlowPalette.textSecondary)
            .frame(width: 28, height: 28)
            .contentShape(Rectangle())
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