import SwiftUI
import AppKit

// MARK: - 中央 SFTP 浏览器（Phase 4 / v0.11.0）
// V2.0 §3/§6：文件标签（OpenTab.files）在中央区打开完整 SFTP 浏览器。
// 服务层 v0.7 原样复用（SFTPSession：列表/上传/下载/新建/重命名/删除 + 分块传输实时进度）。
// 起始目录 = installFileBrowser 自动取同配置活跃终端的 OSC 7 目录（跨面板联动）。
// 无数据/失败如实呈现（§11.3 不伪造）；恢复态标签待用户点击连接。

struct SFTPBrowserView: View {
    @ObservedObject var session: SFTPSession
    /// 恢复态点击"连接"（startRestoredFileBrowser 原位重连）
    var onConnectRestored: (() -> Void)?
    /// 跳到活跃终端目录（OSC 7）；返回 nil = 无可用终端目录
    var onFollowTerminalCWD: (() -> String?)?
    /// 在活跃 SSH 终端执行 cd（双击目录同步；返回 false = 无可用终端）
    var onRevealInTerminal: ((String) -> Bool)?

    @ObservedObject private var settings = TerminalSettings.shared

    /// 选中条目（RemoteEntry.id = absolutePath）
    @State private var selection = Set<String>()
    @State private var newFolderText = ""
    @State private var newFolderPresented = false
    @State private var renameText = ""
    @State private var hint: String?

    // 覆盖确认（v0.28.66）：待执行的传输 + 冲突名称
    @State private var pendingUploads: [URL] = []
    @State private var pendingDownloads: (entries: [RemoteEntry], dir: URL)?
    @State private var overwriteConflicts: [String] = []
    @State private var showingOverwriteAlert = false

    var body: some View {
        VStack(spacing: 0) {
            if session.phase == .connected {
                pathBar
                actionBar
                entryList
                if !session.transfers.isEmpty { transferQueue }
            } else {
                stateOverlay
            }
            if let message = session.statusMessage { statusBanner(message, isError: true) }
            if let hint { statusBanner(hint, isError: false) }
        }
        .background(TermFlowPalette.terminalBackground)
        // 重命名确认（pendingRename 由服务层驱动）
        .alert("重命名", isPresented: renamePresented) {
            TextField("新名称", text: $renameText)
            Button("重命名") {
                if let entry = session.pendingRename {
                    session.rename(entry, to: renameText)
                }
            }
            Button("取消", role: .cancel) { session.pendingRename = nil }
        } message: {
            Text("重命名 \(session.pendingRename?.name ?? "")")
        }
        // 删除二次确认（pendingDelete 由服务层驱动）
        .alert("删除", isPresented: deletePresented) {
            Button("删除", role: .destructive) { session.confirmDelete() }
            Button("取消", role: .cancel) { session.pendingDelete = [] }
        } message: {
            Text("确定删除 \(session.pendingDelete.map(\.name).joined(separator: "、"))？目录会连同内容一并删除。")
        }
        // 新建文件夹
        .alert("新建文件夹", isPresented: $newFolderPresented) {
            TextField("文件夹名称", text: $newFolderText)
            Button("创建") { session.makeDirectory(named: newFolderText) }
            Button("取消", role: .cancel) {}
        }
        // 覆盖同名文件前确认（设置 › SFTP › 覆盖前确认）
        .alert("覆盖确认", isPresented: $showingOverwriteAlert) {
            Button("覆盖") { performPendingTransfer(overwrite: true) }
            Button("跳过同名") { performPendingTransfer(overwrite: false) }
            Button("取消", role: .cancel) { clearPendingTransfer() }
        } message: {
            Text("已有 \(overwriteConflicts.count) 个同名项目：\(overwriteConflicts.prefix(4).joined(separator: "、"))\(overwriteConflicts.count > 4 ? " 等" : "")。继续将覆盖这些内容。")
        }
    }

    // MARK: 路径栏（当前目录 + 导航）

    private var pathBar: some View {
        HStack(spacing: 6) {
            iconButton("chevron.up", help: "上一级") { session.goUp(); selection.removeAll() }
            iconButton("house", help: "回到主目录") { selection.removeAll(); session.list(".") }
            iconButton("arrow.clockwise", help: "刷新") { session.refresh() }

            HStack(spacing: 4) {
                if session.listing { ProgressView().controlSize(.small).padding(.leading, 2) }
                Text(session.currentPath)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(TermFlowPalette.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.head)
            }
            .padding(.horizontal, 8)
            .frame(height: 24)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(TermFlowPalette.panelBackground)
            .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(TermFlowPalette.divider))
        }
        .padding(.horizontal, 8)
        .frame(height: 36)
        .background(TermFlowPalette.panelSubBackground)
        .overlay(alignment: .bottom) { Rectangle().fill(TermFlowPalette.divider).frame(height: 1) }
    }

    // MARK: 操作栏（上传/下载/新建/跟随终端）

    private var actionBar: some View {
        HStack(spacing: 4) {
            actionButton("arrow.up.doc", "上传") { pickAndUpload() }
            actionButton("arrow.down.doc", "下载") { pickAndDownload() }
                .disabled(selectedEntries().isEmpty)
                .help(selectedEntries().isEmpty ? "先选中要下载的条目" : "下载选中条目（目录递归）到本地")
            actionButton("folder.badge.plus", "新建文件夹") {
                newFolderText = ""
                newFolderPresented = true
            }
            actionButton("location", "跟随终端") {
                if let path = onFollowTerminalCWD?() {
                    selection.removeAll()
                    session.list(path)
                } else {
                    showHint("暂无可跟随的终端目录（先连接一台同配置服务器）")
                }
            }
            Spacer(minLength: 0)
            Text("\(session.entries.count) 项")
                .font(.system(size: 9, design: .monospaced))
                .foregroundStyle(TermFlowPalette.textTertiary)
                .padding(.trailing, 4)
        }
        .padding(.horizontal, 8)
        .frame(height: 32)
        .background(TermFlowPalette.panelBackground)
        .overlay(alignment: .bottom) { Rectangle().fill(TermFlowPalette.divider).frame(height: 1) }
    }

    // MARK: 目录列表

    private var entryList: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                if session.entries.isEmpty && !session.listing {
                    emptyListHint
                }
                ForEach(session.entries) { entry in
                    entryRow(entry)
                }
            }
            .padding(.vertical, 4)
        }
    }

    private var emptyListHint: some View {
        HStack(spacing: 6) {
            Image(systemName: "folder")
                .font(.system(size: 12))
            Text("目录为空")
                .font(.system(size: 11))
        }
        .foregroundStyle(TermFlowPalette.textTertiary)
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private func entryRow(_ entry: RemoteEntry) -> some View {
        let isSelected = selection.contains(entry.id)
        return HStack(spacing: 6) {
            Image(systemName: entryIcon(entry))
                .font(.system(size: 11))
                .foregroundStyle(entry.isDirectory ? TermFlowPalette.accent : TermFlowPalette.textSecondary)
                .frame(width: 16)
            Text(entry.name)
                .font(.system(size: 11))
                .foregroundStyle(TermFlowPalette.textPrimary)
                .lineLimit(1)
            if entry.isSymlink {
                Image(systemName: "arrow.turn.up.right")
                    .font(.system(size: 8))
                    .foregroundStyle(TermFlowPalette.textTertiary)
            }
            Spacer(minLength: 8)
            Text(entry.permissionLabel)
                .font(.system(size: 9, design: .monospaced))
                .foregroundStyle(TermFlowPalette.textTertiary)
            Text(entry.sizeLabel)
                .font(.system(size: 9, design: .monospaced))
                .foregroundStyle(TermFlowPalette.textTertiary)
                .frame(width: 62, alignment: .trailing)
            Text(mtimeText(entry))
                .font(.system(size: 9, design: .monospaced))
                .foregroundStyle(TermFlowPalette.textTertiary)
                .frame(width: 92, alignment: .trailing)
        }
        .padding(.horizontal, 12)
        .frame(height: 25)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(isSelected ? TermFlowPalette.rowSelected : Color.clear)
        .contentShape(Rectangle())
        .onTapGesture {
            // 单击展开模式下，目录单击即进入；其余情况为选中切换
            if entry.isDirectory && settings.sftpFolderExpandMode == "single" {
                openDirectory(entry, syncTerminal: settings.sftpDoubleClickSyncCD)
            } else if selection.contains(entry.id) {
                selection.remove(entry.id)
            } else {
                selection.insert(entry.id)
            }
        }
        .onTapGesture(count: 2) {
            if entry.isDirectory {
                openDirectory(entry, syncTerminal: settings.sftpDoubleClickSyncCD)
            } else {
                selection.insert(entry.id)
                showHint("已选中 \(entry.name)——用工具栏「下载」保存到本地")
            }
        }
        .clickableCursor()
        .contextMenu { entryMenu(entry) }
        .help(entry.longname.isEmpty ? entry.absolutePath : entry.longname)
    }

    @ViewBuilder
    private func entryMenu(_ entry: RemoteEntry) -> some View {
        if entry.isDirectory {
            Button("打开") {
                openDirectory(entry, syncTerminal: settings.sftpDoubleClickSyncCD)
            }
        }
        Button("下载…") {
            selection = [entry.id]
            pickAndDownload()
        }
        Button("重命名…") {
            renameText = entry.name
            session.renamePrompt(entry)
        }
        Button("复制路径") {
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.setString(entry.absolutePath, forType: .string)
            showHint("已复制 \(entry.absolutePath)")
        }
        Divider()
        Button("删除…", role: .destructive) {
            selection = [entry.id]
            session.requestDeleteConfirmation([entry])
        }
    }

    // MARK: 传输队列（实时进度）

    private var transferQueue: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Label("传输队列", systemImage: "arrow.left.arrow.right.circle")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                Text("\(session.transfers.count) 个任务")
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                Spacer()
                Text("完成后自动从队列移除")
                    .font(.system(size: 9))
                    .foregroundStyle(TermFlowPalette.textTertiary)
            }
            .padding(.horizontal, 12)
            .frame(height: 24)
            .background(TermFlowPalette.panelSubBackground)

            ForEach(session.transfers) { job in
                transferRow(job)
            }
        }
        .overlay(alignment: .top) { Rectangle().fill(TermFlowPalette.divider).frame(height: 1) }
        .frame(maxHeight: 132, alignment: .top)
        .background(TermFlowPalette.panelBackground)
    }

    private func transferRow(_ job: TransferJob) -> some View {
        HStack(spacing: 8) {
            Image(systemName: job.kind == .upload ? "arrow.up.circle.fill" : "arrow.down.circle.fill")
                .font(.system(size: 11))
                .foregroundStyle(job.kind == .upload ? TermFlowPalette.chartYellow : TermFlowPalette.statusInfo)
                .frame(width: 16)

            VStack(alignment: .leading, spacing: 2) {
                Text("\(job.sourceName) → \(job.destination)")
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                ProgressView(value: job.progress)
                    .controlSize(.small)
                    .tint(job.state.isFailed ? TermFlowPalette.statusError : TermFlowPalette.accent)
            }
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 1) {
                Text("\(MonitorFormatting.bytesText(job.transferredBytes))\(job.totalBytes.map { " / \(MonitorFormatting.bytesText($0))" } ?? "")")
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                Text(job.state.label)
                    .font(.system(size: 9, weight: .medium))
                    .foregroundStyle(job.state.isFailed ? TermFlowPalette.statusError : TermFlowPalette.textSecondary)
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 44)
        .overlay(alignment: .bottom) { Rectangle().fill(TermFlowPalette.divider).frame(height: 1) }
    }

    // MARK: 非连接态浮层

    @ViewBuilder
    private var stateOverlay: some View {
        switch session.phase {
        case .connected:
            EmptyView()
        case .idle:
            VStack(spacing: 10) {
                TermFlowStateCard(icon: "clock.arrow.circlepath",
                                  title: "文件会话已恢复（未连接）",
                                  detail: "点击连接建立 SFTP 通道（起始目录跟随同服务器终端）")
                if let onConnectRestored {
                    TermFlowPrimaryButton("连接", controlSize: .small, action: onConnectRestored)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .connecting:
            TermFlowStateCard(icon: "hourglass",
                      title: "连接中",
                      detail: "\(session.config.host):\(String(session.config.port))")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .failed(let message):
            TermFlowStateCard(icon: "exclamationmark.triangle",
                      title: "连接失败",
                      detail: message)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .closed:
            TermFlowStateCard(icon: "checkmark.circle",
                      title: "会话已结束",
                      detail: "SFTP 通道已关闭（点标签 x 移除）")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // MARK: 状态/提示条

    private func statusBanner(_ text: String, isError: Bool) -> some View {
        HStack(spacing: 6) {
            Image(systemName: isError ? "exclamationmark.triangle.fill" : "info.circle")
                .font(.system(size: 10))
                .foregroundStyle(isError ? TermFlowPalette.statusError : TermFlowPalette.statusInfo)
            Text(text)
                .font(.system(size: 10))
                .foregroundStyle(TermFlowPalette.textSecondary)
                .lineLimit(2)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .background(isError ? TermFlowPalette.statusError.opacity(0.08) : TermFlowPalette.rowHover)
        .overlay(alignment: .top) { Rectangle().fill(TermFlowPalette.divider).frame(height: 1) }
    }

    // MARK: 工具方法

    private func selectedEntries() -> [RemoteEntry] {
        session.entries.filter { selection.contains($0.id) }
    }

    private func openDirectory(_ entry: RemoteEntry, syncTerminal: Bool) {
        // 双击会先触发一次单击手势；目录已在加载中时忽略重复进入（也避免重复 cd）
        guard !session.listing else { return }
        selection.removeAll()
        session.enter(entry)
        guard syncTerminal else { return }
        if onRevealInTerminal?(entry.absolutePath) == true {
            showHint("已在终端执行 cd \(entry.absolutePath)")
        } else {
            showHint("没有可同步的 SSH 终端（先连接一台同配置服务器）")
        }
    }

    private func pickAndUpload() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.message = "选择要上传的本地文件/目录（目录递归上传到当前路径）"
        panel.prompt = "上传"
        guard panel.runModal() == .OK else { return }
        let urls = panel.urls
        let existing = Set(session.entries.map(\.name))
        let conflicts = urls.map(\.lastPathComponent).filter { existing.contains($0) }
        guard settings.sftpConfirmOverwrite, !conflicts.isEmpty else {
            urls.forEach { session.upload(local: $0) }
            return
        }
        pendingUploads = urls
        pendingDownloads = nil
        overwriteConflicts = conflicts
        showingOverwriteAlert = true
    }

    private func pickAndDownload() {
        let entries = selectedEntries()
        guard !entries.isEmpty else {
            showHint("先选中要下载的条目（双击目录是进入，不是下载）")
            return
        }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.message = "选择下载保存位置（目录条目将递归下载）"
        panel.prompt = "下载到这里"
        let preferred = URL(fileURLWithPath: settings.sftpDownloadDirectory, isDirectory: true)
        if FileManager.default.fileExists(atPath: preferred.path) {
            panel.directoryURL = preferred
        }
        guard panel.runModal() == .OK, let dir = panel.url else { return }
        let conflicts = entries.filter {
            FileManager.default.fileExists(atPath: dir.appendingPathComponent($0.name).path)
        }.map(\.name)
        guard settings.sftpConfirmOverwrite, !conflicts.isEmpty else {
            session.download(entries, to: dir)
            return
        }
        pendingDownloads = (entries, dir)
        pendingUploads = []
        overwriteConflicts = conflicts
        showingOverwriteAlert = true
    }

    /// 覆盖确认结果落地：overwrite=true 全部执行；false 跳过同名项
    private func performPendingTransfer(overwrite: Bool) {
        defer { clearPendingTransfer() }
        if !pendingUploads.isEmpty {
            let conflicts = Set(overwriteConflicts)
            for url in pendingUploads where overwrite || !conflicts.contains(url.lastPathComponent) {
                session.upload(local: url)
            }
        }
        if let pending = pendingDownloads {
            let conflicts = Set(overwriteConflicts)
            let entries = overwrite
                ? pending.entries
                : pending.entries.filter { !conflicts.contains($0.name) }
            session.download(entries, to: pending.dir)
        }
    }

    private func clearPendingTransfer() {
        pendingUploads = []
        pendingDownloads = nil
        overwriteConflicts = []
    }

    private func entryIcon(_ entry: RemoteEntry) -> String {
        if entry.isDirectory { return "folder.fill" }
        if entry.isSymlink { return "arrow.turn.up.right" }
        return "doc"
    }

    private func mtimeText(_ entry: RemoteEntry) -> String {
        guard let date = entry.modificationDate else { return "—" }
        return date.formatted(.dateTime.month(.twoDigits).day(.twoDigits).hour().minute())
    }

    private func showHint(_ text: String) {
        withAnimation(.easeOut(duration: 0.2)) { hint = text }
        Task {
            try? await Task.sleep(for: .seconds(4))
            withAnimation(.easeOut(duration: 0.3)) { hint = nil }
        }
    }

    private var renamePresented: Binding<Bool> {
        Binding(get: { session.pendingRename != nil },
                set: { if !$0 { session.pendingRename = nil } })
    }

    private var deletePresented: Binding<Bool> {
        Binding(get: { !session.pendingDelete.isEmpty },
                set: { if !$0 { session.pendingDelete = [] } })
    }

    private func iconButton(_ system: String, help: String, action: @escaping () -> Void) -> some View {
        TermFlowIconButton(systemImage: system, help: help, action: action)
    }

    private func actionButton(_ system: String, _ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(label, systemImage: system)
        }
        .buttonStyle(TermFlowPageButtonStyle(kind: .standard))
        .controlSize(.regular)
        .clickableCursor()
        .help(label)
    }
}

