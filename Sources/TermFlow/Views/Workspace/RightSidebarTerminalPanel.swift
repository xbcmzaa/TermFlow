import SwiftUI

// MARK: - 右侧本地终端（AI 下方）
// 使用 SwiftTerm 的 LocalProcessTerminalView 直接 forkpty + exec 本机 shell，
// 与 SSH 会话完全独立。支持多标签、shell 选择、进程退出后重启；标签切换时
// 各 PTY 与终端画面保持存活。

struct RightSidebarTerminalPanel: View {
    @StateObject private var model = LocalTerminalPanelModel()
    @ObservedObject private var settings = TerminalSettings.shared
    @Environment(\.colorScheme) private var colorScheme

    private var theme: TerminalTheme {
        _ = colorScheme
        return settings.effectiveTheme(serverThemeID: "", sessionOverrideID: nil)
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            tabBar
            Divider().overlay(TermFlowPalette.divider)
            terminalBody
        }
        .background(Color(nsColor: theme.nsBackgroundColor))
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: 6) {
            Image(systemName: "terminal")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(TermFlowPalette.textSecondary)
            Text("终端")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(TermFlowPalette.textPrimary)

            if let tab = model.activeTab {
                Text(shortPath(tab.cwd))
                    .font(.system(size: 9.5, design: .monospaced))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(tab.cwd)
            }

            Spacer(minLength: 4)

            Menu {
                ForEach(model.availableShells) { shell in
                    Button {
                        model.addTab(shell: shell)
                    } label: {
                        if model.activeTab?.shell.path == shell.path {
                            Label(shell.name, systemImage: "checkmark")
                        } else {
                            Text(shell.name)
                        }
                    }
                }
                Divider()
                Button("新建终端标签") {
                    let shell = model.activeTab?.shell
                        ?? LocalShell.defaultShell()
                    model.addTab(shell: shell)
                }
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 10.5, weight: .semibold))
                    .frame(width: 20, height: 20)
                    .termFlowIconHover(cornerRadius: 4)
                    .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .foregroundStyle(TermFlowPalette.textSecondary)
            .help("新建本地终端（选择 shell）")
        }
        .padding(.horizontal, 10)
        .frame(height: 32)
        .background(TermFlowPalette.panelBackground)
    }

    // MARK: - Tabs

    private var tabBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 3) {
                ForEach(model.tabs) { tab in
                    tabChip(tab)
                }
                if model.tabs.isEmpty {
                    Text("未打开终端")
                        .font(.system(size: 9.5))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                        .padding(.horizontal, 8)
                }
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
        }
        .frame(height: 30)
        .background(TermFlowPalette.panelSubBackground.opacity(0.45))
    }

    private func tabChip(_ tab: LocalTerminalTab) -> some View {
        let selected = model.activeTab?.id == tab.id
        return HStack(spacing: 4) {
            Circle()
                .fill(statusColor(tab.phase))
                .frame(width: 5, height: 5)
            Text(tab.displayTitle)
                .font(.system(size: 9.5, weight: selected ? .semibold : .regular))
                .lineLimit(1)
            Button {
                model.close(tab.id)
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 7, weight: .semibold))
                    .frame(width: 12, height: 12)
                    .termFlowIconHover(cornerRadius: 3)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("关闭终端")
        }
        .foregroundStyle(selected ? TermFlowPalette.accent : TermFlowPalette.textSecondary)
        .padding(.horizontal, 7)
        .frame(height: 22)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(selected ? TermFlowPalette.accent.opacity(0.12) : Color.clear)
        )
        .contentShape(Rectangle())
        .onTapGesture { model.select(tab.id) }
        .clickableCursor()
        .help(tab.title)
    }

    // MARK: - Terminal

    @ViewBuilder
    private var terminalBody: some View {
        if model.tabs.isEmpty {
            emptyState
        } else {
            ZStack {
                ForEach(model.tabs) { tab in
                    LocalTerminalPane(tab: tab, settings: settings, theme: theme)
                        .padding(.horizontal, settings.terminalPadding)
                        .id("\(tab.id.uuidString)-\(tab.restartGeneration)")
                        .opacity(model.activeTab?.id == tab.id ? 1 : 0)
                        .allowsHitTesting(model.activeTab?.id == tab.id)
                        .accessibilityHidden(model.activeTab?.id != tab.id)
                }
                if let tab = model.activeTab, let overlay = exitOverlay(for: tab) {
                    overlay
                }
            }
        }
    }

    private func exitOverlay(for tab: LocalTerminalTab) -> AnyView? {
        switch tab.phase {
        case .running:
            return nil
        case .exited(let code):
            return AnyView(
                VStack(spacing: 8) {
                    Image(systemName: "power")
                        .font(.system(size: 20, weight: .light))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                    Text(code.map { "Shell 已退出（\($0)）" } ?? "Shell 已退出")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(TermFlowPalette.textSecondary)
                    Button("重新启动") { model.restart(tab) }
                        .buttonStyle(TermFlowPageButtonStyle(kind: .primary))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(nsColor: theme.nsBackgroundColor).opacity(0.92))
            )
        case .failed(let message):
            return AnyView(
                VStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.system(size: 20, weight: .light))
                        .foregroundStyle(TermFlowPalette.statusError)
                    Text("本地 Shell 启动失败")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(TermFlowPalette.textPrimary)
                    Text(message)
                        .font(.system(size: 9.5))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                        .multilineTextAlignment(.center)
                    Button("重试") { model.restart(tab) }
                        .buttonStyle(TermFlowPageButtonStyle(kind: .primary))
                }
                .padding(16)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(nsColor: theme.nsBackgroundColor).opacity(0.94))
            )
        }
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: "terminal")
                .font(.system(size: 22, weight: .light))
                .foregroundStyle(TermFlowPalette.textTertiary)
            Text("没有打开的本地终端")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(TermFlowPalette.textSecondary)
            Button("新建终端") {
                model.addTab(shell: LocalShell.defaultShell())
            }
            .buttonStyle(TermFlowPageButtonStyle(kind: .primary))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func statusColor(_ phase: LocalTerminalPhase) -> Color {
        switch phase {
        case .running: return TermFlowPalette.statusOK
        case .exited: return TermFlowPalette.textTertiary
        case .failed: return TermFlowPalette.statusError
        }
    }

    private func shortPath(_ path: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if path == home { return "~" }
        if path.hasPrefix(home + "/") { return "~" + path.dropFirst(home.count) }
        return path
    }
}
