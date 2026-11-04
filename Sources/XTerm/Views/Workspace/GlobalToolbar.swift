import SwiftUI

// MARK: - 顶部全局工具条（V2.0 §2.1：Logo / Workspace / Search⌘K / Theme / Settings）
// 红绿灯融合：左侧 84pt 让位系统红绿灯区（v0.7.1 方案），背景铺满至窗口顶

struct GlobalToolbar: View {
    @ObservedObject var context: WorkspaceContextModel
    @Binding var railSelection: RailItem
    var onOpenPalette: () -> Void

    @ObservedObject private var settings = TerminalSettings.shared
    @State private var showThemeMenu = false

    var body: some View {
        HStack(spacing: 10) {
            // 红绿灯让位区（系统按钮浮于其上）
            Color.clear.frame(width: 84)

            // Logo + Workspace 选择器
            HStack(spacing: 8) {
                RoundedRectangle(cornerRadius: 6)
                    .fill(TermFlowPalette.accent)
                    .frame(width: 22, height: 22)
                    .overlay(
                        Text("T").font(.system(size: 13, weight: .bold, design: .rounded))
                            .foregroundStyle(.white)
                    )
                Text("TermFlow")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(TermFlowPalette.textPrimary)
            }

            WorkspaceMenuPicker()

            Spacer(minLength: 12)

            // 搜索 / ⌘K 入口（点击打开命令面板；也可直接 ⌘K）
            Button(action: onOpenPalette) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 11))
                    Text("搜索")
                        .font(.system(size: 12))
                    Text("⌘K")
                        .font(.system(size: 10, weight: .semibold))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(TermFlowPalette.panelSubBackground)
                        .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(TermFlowPalette.divider))
                        .foregroundStyle(TermFlowPalette.textSecondary)
                }
                .foregroundStyle(TermFlowPalette.textSecondary)
                .padding(.horizontal, 10)
                .frame(height: 26)
                .background(TermFlowPalette.panelSubBackground)
                .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(TermFlowPalette.divider))
            }
            .buttonStyle(.plain)
            .help("命令面板（⌘K）")

            Spacer(minLength: 12)

            // 面板折叠 / 主题 / 设置
            HStack(spacing: 2) {
                toolbarIcon(system: context.layout.leftPanelVisible ? "sidebar.leading" : "sidebar.leading.slash",
                            active: context.layout.leftPanelVisible,
                            help: "折叠/展开左侧文件面板") {
                    context.toggleLeftPanel()
                }
                toolbarIcon(system: context.layout.rightPanelVisible ? "sidebar.trailing" : "sidebar.trailing.slash",
                            active: context.layout.rightPanelVisible,
                            help: "折叠/展开右侧监控面板") {
                    context.toggleRightPanel()
                }
                toolbarIcon(system: themeIcon, active: false, help: "外观") {
                    showThemeMenu.toggle()
                }
                .popover(isPresented: $showThemeMenu, arrowEdge: .bottom) {
                    ThemeMenuPopover()
                }
                toolbarIcon(system: "gearshape", active: false, help: "设置") {
                    railSelection = .settings
                }
            }
        }
        .padding(.trailing, 12)
        .frame(height: TermFlowPalette.toolbarHeight + TermFlowPalette.titleBarReserve)
        .padding(.top, 0)
        .background(alignment: .top) {
            // 背景从窗口 y=0 铺满（融合红绿灯区）
            TermFlowPalette.toolbarBackground
        }
    }

    private var themeIcon: String {
        if settings.appearance == "dark" { return "moon.fill" }
        if settings.appearance == "light" { return "sun.max.fill" }
        return "circle.lefthalf.filled"
    }

    private func toolbarIcon(system: String, active: Bool, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: system)
                .font(.system(size: 13))
                .foregroundStyle(active ? TermFlowPalette.accent : TermFlowPalette.textSecondary)
                .frame(width: 30, height: 26)
                .background(
                    RoundedRectangle(cornerRadius: 6)
                        .fill(active ? TermFlowPalette.rowSelected : Color.clear)
                )
        }
        .buttonStyle(.plain)
        .help(help)
    }
}

// MARK: - Workspace 选择器（Phase 1：单工作台；Phase 2 支持多 Workspace）

private struct WorkspaceMenuPicker: View {
    @State private var selected = "默认工作台"
    private let workspaces = ["默认工作台", "生产巡检（Phase 2）", "故障排查（Phase 2）"]

    var body: some View {
        Menu {
            ForEach(workspaces, id: \.self) { name in
                Button(name) { selected = name }
                    .disabled(name.contains("Phase"))
            }
        } label: {
            HStack(spacing: 4) {
                Text(selected)
                    .font(.system(size: 12))
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
            }
            .foregroundStyle(TermFlowPalette.textSecondary)
            .padding(.horizontal, 8)
            .frame(height: 24)
            .background(TermFlowPalette.panelSubBackground)
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(TermFlowPalette.divider))
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("切换 Workspace（多工作台在 Phase 2 提供）")
    }
}

// MARK: - 外观菜单（跟随系统 / 浅色 / 深色；写入 TerminalSettings.colorScheme 持久化）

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
