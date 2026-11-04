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

    /// 选中条目（RemoteEntry.id = absolutePath）
    @State private var selection = Set<String>()
    @State private var newFolderText = ""
    @State private var newFolderPresented = false
    @State private var renameText = ""
    @State private var hint: String?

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
            if selection.contains(entry.id) { selection.remove(entry.id) } else { selection.insert(entry.id) }
        }
        .onTapGesture(count: 2) {
            if entry.isDirectory {
                selection.removeAll()
                session.enter(entry)
            } else {
                selection.insert(entry.id)
                showHint("已选中 \(entry.name)——用工具栏「下载」保存到本地")
            }
        }
        .contextMenu { entryMenu(entry) }
        .help(entry.longname.isEmpty ? entry.absolutePath : entry.longname)
    }

    @ViewBuilder
    private func entryMenu(_ entry: RemoteEntry) -> some View {
        if entry.isDirectory {
            Button("打开") {
                selection.removeAll()
                session.enter(entry)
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
                stateCard(icon: "clock.arrow.circlepath",
                          title: "文件会话已恢复（未连接）",
                          detail: "点击连接建立 SFTP 通道（起始目录跟随同服务器终端）")
                if let onConnectRestored {
                    Button(action: onConnectRestored) {
                        Text("连接")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 4)
                            .background(TermFlowPalette.accent.clipShape(Capsule()))
                    }
                    .buttonStyle(.plain)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .connecting:
            stateCard(icon: "hourglass",
                      title: "连接中",
                      detail: "\(session.config.host):\(String(session.config.port))")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .failed(let message):
            stateCard(icon: "exclamationmark.triangle",
                      title: "连接失败",
                      detail: message)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .closed:
            stateCard(icon: "checkmark.circle",
                      title: "会话已结束",
                      detail: "SFTP 通道已关闭（点标签 x 移除）")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func stateCard(icon: String, title: String, detail: String) -> some View {
        VStack(spacing: 6) {
            Image(systemName: icon)
                .font(.system(size: 20, weight: .light))
                .foregroundStyle(TermFlowPalette.textTertiary)
            Text(title)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(TermFlowPalette.textPrimary)
            Text(detail)
                .font(.system(size: 10))
                .foregroundStyle(TermFlowPalette.textSecondary)
                .multilineTextAlignment(.center)
        }
        .padding(16)
        .background(TermFlowPalette.panelBackground.opacity(0.92).clipShape(RoundedRectangle(cornerRadius: 10)))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(TermFlowPalette.divider))
        .padding(10)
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

    private func pickAndUpload() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.message = "选择要上传的本地文件/目录（目录递归上传到当前路径）"
        panel.prompt = "上传"
        if panel.runModal() == .OK {
            for url in panel.urls {
                session.upload(local: url)
            }
        }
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
        if panel.runModal() == .OK, let dir = panel.url {
            session.download(entries, to: dir)
        }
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
        Button(action: action) {
            Image(systemName: system)
                .font(.system(size: 11))
                .foregroundStyle(TermFlowPalette.textSecondary)
                .frame(width: 26, height: 26)
        }
        .buttonStyle(.plain)
        .help(help)
    }

    private func actionButton(_ system: String, _ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: system)
                    .font(.system(size: 10))
                Text(label)
                    .font(.system(size: 10, weight: .medium))
            }
            .foregroundStyle(TermFlowPalette.textSecondary)
            .padding(.horizontal, 8)
            .frame(height: 24)
            .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(TermFlowPalette.divider))
        }
        .buttonStyle(.plain)
        .help(label)
    }
}

// MARK: - 传输状态文案

private extension TransferJob.State {
    var label: String {
        switch self {
        case .queued: return "排队中"
        case .running: return "传输中"
        case .done: return "完成"
        case .failed: return "失败"
        }
    }

    var isFailed: Bool {
        if case .failed = self { return true }
        return false
    }
}
