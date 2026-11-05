import SwiftUI

// MARK: - 左侧 File Workspace（V2.0 §3：常驻远程文件导航）
// v0.12.0：彻底清除演示文件树——面板内容全部来自真实数据：
//   ① 有 SFTP 文件标签 → 显示该会话的真实目录（点击目录 = 会话内进入，中央区浏览器同步跟随）；
//   ② 仅有终端会话 → 显示 OSC 7 跟随路径 + 打开浏览器引导；
//   ③ 无会话 → 空态。搜索/显示隐藏文件等 Mock 交互一并移除。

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

    /// 面包屑路径：实目录 > 终端 OSC 7 > 无
    private var displayPath: String? {
        if let files = activeFilesSession, files.phase == .connected { return files.currentPath }
        if let term = activeTerminal, let cwd = term.currentDirectory, !cwd.isEmpty { return cwd }
        return nil
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            breadcrumb
            sftpEntry
            if let hint {
                hintBar(hint)
            }
            treeArea
        }
        // v0.13.0：文件栏默认展示当前连接服务器的文件——跟随活跃终端懒建侧栏 SFTP 会话
        .task(id: activeTerminal?.config.id) {
            if let terminal = activeTerminal {
                await appState.ensureSidebarFiles(for: terminal)
            }
        }
    }

    // MARK: 头部

    private var header: some View {
        HStack(spacing: 4) {
            VStack(alignment: .leading, spacing: 1) {
                Text("文件")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(TermFlowPalette.textPrimary)
                if let files = activeFilesSession {
                    Text("\(files.config.username)@\(files.config.host)（SFTP 目录）")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(TermFlowPalette.textSecondary)
                } else if let term = activeTerminal {
                    Text("\(term.config.username)@\(term.config.host)（OSC 7 跟随）")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(TermFlowPalette.textSecondary)
                } else {
                    Text("未连接")
                        .font(.system(size: 10))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                }
            }
            Spacer()
            Button {
                if let files = activeFilesSession {
                    files.refresh()
                    hint = "已刷新 \\(files.currentPath)"
                } else {
                    hint = "先在中央区打开该服务器的 SFTP 浏览器"
                }
                dismissHintSoon()
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 12))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                    .frame(width: 26, height: 24)
            }
            .buttonStyle(.plain)
            .help("刷新当前目录")

            Menu {
                Button("折叠面板") { context.toggleLeftPanel() }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 12))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                    .frame(width: 26, height: 24)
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

    // MARK: 面包屑（真实路径，分段展示）

    private var breadcrumb: some View {
        let segments = breadcrumbSegments
        return HStack(spacing: 2) {
            ForEach(Array(segments.enumerated()), id: \.offset) { index, seg in
                if index > 0 {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 8, weight: .semibold))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                }
                Text(seg)
                    .font(.system(size: 11))
                    .foregroundStyle(index == segments.count - 1 ? TermFlowPalette.textPrimary : TermFlowPalette.textSecondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(TermFlowPalette.panelSubBackground)
        .help(displayPath ?? "终端 cd 后自动跟随（OSC 7）")
    }

    private var breadcrumbSegments: [String] {
        guard let path = displayPath else { return ["—"] }
        let parts = path.split(separator: "/").map(String.init)
        return ["/"] + parts
    }

    // MARK: SFTP 入口

    private var sftpEntry: some View {
        Button {
            if !onOpenSFTP() {
                hint = "先连接一台服务器（左侧「连接」面板），才能打开它的 SFTP 浏览器"
                dismissHintSoon()
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "arrow.left.arrow.right.square")
                    .font(.system(size: 12))
                Text("打开 SFTP 浏览器")
                    .font(.system(size: 11, weight: .medium))
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
            }
            .foregroundStyle(TermFlowPalette.accent)
            .padding(.horizontal, 10)
            .frame(height: 30)
            .background(TermFlowPalette.panelSubBackground)
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(TermFlowPalette.divider))
            .padding(.horizontal, 10)
        }
        .buttonStyle(.plain)
        .help("在中央区打开活跃服务器的 SFTP 文件管理（浏览/上传/下载/传输队列）")
        .padding(.vertical, 8)
    }

    // MARK: 目录内容（真实数据）

    @ViewBuilder
    private var treeArea: some View {
        if let files = activeFilesSession, files.phase == .connected {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if files.entries.isEmpty && !files.listing {
                        hintRow("目录为空")
                    } else {
                        ForEach(files.entries) { entry in
                            entryRow(entry, session: files)
                        }
                    }
                }
                .padding(.vertical, 4)
            }
        } else if activeTerminal != nil {
            VStack(spacing: 8) {
                Image(systemName: "folder.badge.questionmark")
                    .font(.system(size: 22, weight: .light))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                Text("终端已连接，目录已跟随（OSC 7）")
                    .font(.system(size: 11))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                Text("用上方「打开 SFTP 浏览器」打开独立双栏窗口查看与传输")
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                    .multilineTextAlignment(.center)
            }
            .padding(12)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            VStack(spacing: 8) {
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
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func hintRow(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 10))
            .foregroundStyle(TermFlowPalette.textTertiary)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
    }

    private func entryRow(_ entry: RemoteEntry, session: SFTPSession) -> some View {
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
                session.enter(entry)   // 同一会话对象 → 中央区浏览器同步进入
            } else {
                hint = "选中 \(entry.name)——用上方「打开 SFTP 浏览器」预览/下载"
                dismissHintSoon()
            }
        }
        .contextMenu {
            if entry.isDirectory {
                Button("进入目录") { session.enter(entry) }
            }
            Button("复制路径") {
                let pb = NSPasteboard.general
                pb.clearContents()
                pb.setString(entry.absolutePath, forType: .string)
                hint = "已复制 \(entry.absolutePath)"
                dismissHintSoon()
            }
            Button("下载…") {
                hint = "下载与传输队列在中央区 SFTP 浏览器中操作"
                dismissHintSoon()
            }
        }
        .help(entry.absolutePath)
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