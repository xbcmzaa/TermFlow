import SwiftUI

// MARK: - 左侧 File Workspace（V2.0 §3：常驻远程文件导航）
// v0.12.0：彻底清除演示文件树——面板内容全部来自真实数据。
// v0.14.3（用户反馈「必须点刷新才显示，点目录也要刷新才变」）：
//   根因是 FileWorkspaceView 只观察 AppState，没有观察当前 SFTPSession——
//   entries/currentPath/listing 的 @Published 更新不会触发本视图重绘。
//   现将「路径栏 + 目录树」抽为 @ObservedObject 子视图，会话数据变化即时刷新。

struct FileWorkspaceView: View {
    @ObservedObject var context: WorkspaceContextModel
    @ObservedObject var appState: AppState
    /// 打开 SFTP 浏览器（活跃终端配置）；返回 false = 无可用会话
    var onOpenSFTP: () -> Bool

    @State private var hint: String?

    /// 活跃终端会话（OSC 7 路径来源）
    private var activeTerminal: TerminalSession? {
        appState.openTabs.compactMap { if case .terminal(let s) = $0 { return s } else { return nil } }
            .first { $0.id == context.activeServerID }
    }

    /// 活跃 SFTP 文件会话：标签会话优先，其次当前服务器的侧栏会话（默认跟随当前连接）
    private var activeFilesSession: SFTPSession? {
        let files = appState.openTabs.compactMap { if case .files(let s) = $0 { return s } else { return nil } }
        if let selected = files.first(where: { $0.id == context.activeServerID }) { return selected }
        if let connected = files.first(where: { $0.phase == .connected }) { return connected }
        return activeTerminal.flatMap { appState.sidebarFiles(for: $0.config.id) }
    }

    var body: some View {
        VStack(spacing: 0) {
            header

            if let files = activeFilesSession {
                FileSessionContent(
                    session: files,
                    terminalPath: activeTerminal?.currentDirectory,
                    hint: $hint,
                    onOpenSFTP: onOpenSFTP,
                    onRetry: retrySidebarConnection,
                    dismissHint: dismissHintSoon
                )
            } else {
                emptyContent
            }
        }
        // 文件栏默认展示当前连接服务器的文件——跟随活跃终端懒建侧栏 SFTP 会话
        .task(id: activeTerminal?.config.id) {
            if let terminal = activeTerminal {
                await appState.ensureSidebarFiles(for: terminal)
            }
        }
    }

    private func retrySidebarConnection() {
        guard let terminal = activeTerminal else { return }
        Task { await appState.ensureSidebarFiles(for: terminal) }
    }

    // MARK: 头部

    private var header: some View {
        HStack(spacing: 4) {
            VStack(alignment: .leading, spacing: 1) {
                Text("文件")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(TermFlowPalette.textPrimary)
                if let files = activeFilesSession {
                    Text("\(files.config.username)@\(files.config.host) · SFTP")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(TermFlowPalette.textSecondary)
                } else if let term = activeTerminal {
                    Text("\(term.config.username)@\(term.config.host) · OSC 7")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(TermFlowPalette.textSecondary)
                } else {
                    Text("未连接")
                        .font(.system(size: 10))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                }
            }
            Spacer(minLength: 4)

            Button {
                if let files = activeFilesSession {
                    files.refresh()
                    hint = "已刷新 \(files.currentPath)"
                } else {
                    hint = "先连接一台服务器，文件栏会自动跟随"
                }
                dismissHintSoon()
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 12))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("刷新当前目录")

            Button {
                if !onOpenSFTP() {
                    hint = "先连接一台服务器，才能打开 SFTP 浏览器"
                    dismissHintSoon()
                }
            } label: {
                Image(systemName: "arrow.left.arrow.right.square")
                    .font(.system(size: 12))
                    .foregroundStyle(TermFlowPalette.accent)
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("打开 SFTP 浏览器窗口（左本地 / 右远程）")

            Menu {
                Button("折叠面板") { context.toggleLeftPanel() }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 12))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .menuIndicator(.hidden)
            .help("更多")
        }
        .padding(.horizontal, 10)
        .frame(height: 44)
        .background(TermFlowPalette.panelSubBackground)
        .overlay(alignment: .bottom) { Rectangle().fill(TermFlowPalette.divider).frame(height: 1) }
    }

    // MARK: 无会话空态

    private var emptyContent: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "chevron.up")
                    .font(.system(size: 10, weight: .semibold))
                    .frame(width: 20, height: 20)
                    .opacity(0.3)
                Image(systemName: "folder")
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                Text(activeTerminal?.currentDirectory ?? "—")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 4)
            }
            .foregroundStyle(TermFlowPalette.textSecondary)
            .padding(.horizontal, 8)
            .frame(height: 30)
            .background(TermFlowPalette.panelSubBackground)

            if let hint { hintBar(hint) }

            VStack(spacing: 8) {
                if activeTerminal != nil {
                    ProgressView().controlSize(.small)
                    Text("正在连接文件服务…")
                        .font(.system(size: 11))
                        .foregroundStyle(TermFlowPalette.textSecondary)
                } else {
                    Image(systemName: "folder")
                        .font(.system(size: 22, weight: .light))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                    Text("暂无会话")
                        .font(.system(size: 11))
                        .foregroundStyle(TermFlowPalette.textSecondary)
                    Text("连接服务器后，这里显示远程目录")
                        .font(.system(size: 10))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // MARK: 提示条

    private func hintBar(_ text: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "info.circle")
                .font(.system(size: 10))
            Text(text)
                .font(.system(size: 10))
                .lineLimit(2)
            Spacer(minLength: 0)
        }
        .foregroundStyle(TermFlowPalette.textSecondary)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(TermFlowPalette.rowHover)
        .transition(.opacity)
    }

    private func dismissHintSoon() {
        Task {
            try? await Task.sleep(for: .seconds(4))
            withAnimation(.easeOut(duration: 0.3)) { hint = nil }
        }
    }
}

// MARK: - 已连接/连接中的文件会话内容
// 关键：观察 session 自身的 @Published（entries/currentPath/listing/phase），
// 目录加载与进入目录后无需刷新按钮即可更新。

private struct FileSessionContent: View {
    @ObservedObject var session: SFTPSession
    let terminalPath: String?
    @Binding var hint: String?
    var onOpenSFTP: () -> Bool
    var onRetry: () -> Void
    var dismissHint: () -> Void

    private var displayPath: String? {
        if session.phase == .connected { return session.currentPath }
        if let terminalPath, !terminalPath.isEmpty { return terminalPath }
        return nil
    }

    var body: some View {
        VStack(spacing: 0) {
            pathBar
            if let hint { hintBar(hint) }
            tree
        }
    }

    // MARK: 路径栏（单行；过长中间截断）

    private var pathBar: some View {
        HStack(spacing: 6) {
            Button {
                session.goUp()
            } label: {
                Image(systemName: "chevron.up")
                    .font(.system(size: 10, weight: .semibold))
                    .frame(width: 20, height: 20)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(session.phase != .connected)
            .help("上一级")

            Image(systemName: "folder")
                .font(.system(size: 10))
                .foregroundStyle(session.phase == .connected
                                 ? TermFlowPalette.accent : TermFlowPalette.textTertiary)

            Text(displayPath ?? "—")
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(displayPath == nil ? TermFlowPalette.textTertiary : TermFlowPalette.textPrimary)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(displayPath ?? "终端 cd 后自动跟随（OSC 7）")

            Spacer(minLength: 4)

            if session.listing {
                ProgressView().controlSize(.small)
            }
        }
        .foregroundStyle(TermFlowPalette.textSecondary)
        .padding(.horizontal, 8)
        .frame(height: 30)
        .background(TermFlowPalette.panelSubBackground)
        .contextMenu {
            if let path = displayPath {
                Button("复制路径") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(path, forType: .string)
                    hint = "已复制路径"
                    dismissHint()
                }
            }
            Button("在 SFTP 浏览器中打开") {
                if !onOpenSFTP() {
                    hint = "先连接一台服务器"
                    dismissHint()
                }
            }
        }
    }

    // MARK: 目录内容

    @ViewBuilder
    private var tree: some View {
        switch session.phase {
        case .connected:
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if session.entries.isEmpty && !session.listing {
                        Text("目录为空")
                            .font(.system(size: 10))
                            .foregroundStyle(TermFlowPalette.textTertiary)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                    } else {
                        ForEach(session.entries) { entry in
                            entryRow(entry)
                        }
                    }
                }
                .padding(.vertical, 4)
            }
        case .connecting:
            statusView(spinner: true, title: "正在连接 SFTP…", detail: nil)
        case .failed(let message):
            statusView(spinner: false, title: "文件连接失败", detail: message, retry: true)
        default:
            statusView(spinner: false, title: "文件会话未连接", detail: nil)
        }
    }

    private func entryRow(_ entry: RemoteEntry) -> some View {
        HStack(spacing: 6) {
            Image(systemName: entry.isDirectory ? "folder.fill" : (entry.isSymlink ? "arrow.turn.up.right" : "doc"))
                .font(.system(size: 11))
                .foregroundStyle(entry.isDirectory ? TermFlowPalette.accent : TermFlowPalette.textSecondary)
                .frame(width: 16)
            Text(entry.name)
                .font(.system(size: 11))
                .foregroundStyle(TermFlowPalette.textPrimary)
                .lineLimit(1)
            Spacer(minLength: 0)
            if !entry.isDirectory {
                Text(entry.sizeLabel)
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundStyle(TermFlowPalette.textTertiary)
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 24)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .onTapGesture {
            if entry.isDirectory {
                session.enter(entry)
            } else {
                hint = "选中 \(entry.name)——用右上角双向箭头打开 SFTP 浏览器预览/下载"
                dismissHint()
            }
        }
        .contextMenu {
            if entry.isDirectory {
                Button("进入目录") { session.enter(entry) }
            }
            Button("复制路径") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(entry.absolutePath, forType: .string)
                hint = "已复制 \(entry.absolutePath)"
                dismissHint()
            }
            Button("在 SFTP 浏览器中打开") {
                if !onOpenSFTP() {
                    hint = "先连接一台服务器"
                    dismissHint()
                }
            }
        }
        .help(entry.absolutePath)
    }

    private func statusView(spinner: Bool, title: String, detail: String?, retry: Bool = false) -> some View {
        VStack(spacing: 8) {
            if spinner {
                ProgressView().controlSize(.small)
            } else {
                Image(systemName: "exclamationmark.triangle")
                    .font(.system(size: 20, weight: .light))
                    .foregroundStyle(TermFlowPalette.statusWarn)
            }
            Text(title)
                .font(.system(size: 11))
                .foregroundStyle(TermFlowPalette.textSecondary)
            if let detail {
                Text(detail)
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 12)
            }
            if retry {
                Button("重试", action: onRetry)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func hintBar(_ text: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "info.circle")
                .font(.system(size: 10))
            Text(text)
                .font(.system(size: 10))
                .lineLimit(2)
            Spacer(minLength: 0)
        }
        .foregroundStyle(TermFlowPalette.textSecondary)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(TermFlowPalette.rowHover)
        .transition(.opacity)
    }
}