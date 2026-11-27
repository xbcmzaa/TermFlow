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
    /// 广播此文件夹（由宿主打开广播向导；nil = 未接线）
    var onBroadcastFolder: ((RemoteEntry) -> Void)?

    @ObservedObject private var settings = TerminalSettings.shared

    /// 选中条目（RemoteEntry.id = absolutePath）
    @State private var selection = Set<String>()
    @State private var newFolderText = ""
    @State private var newFolderPresented = false
    @State private var newFileText = ""
    @State private var newFilePresented = false
    /// 右键目录上的「新建」：在该目录内创建；nil = 当前目录
    @State private var newItemParent: String?
    @State private var renameText = ""
    @State private var hint: String?
    /// 多选模式：行首出现复选框，单击即勾选（便于批量下载）
    @State private var isMultiSelect = false
    /// 显示点文件（. 开头）；默认隐藏
    @State private var showsHiddenFiles = true
    /// 属性面板
    @State private var propertiesEntry: RemoteEntry?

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
            Button("创建") { session.makeDirectory(named: newFolderText, in: newItemParent) }
            Button("取消", role: .cancel) {}
        }
        // 新建文件
        .alert("新建文件", isPresented: $newFilePresented) {
            TextField("文件名", text: $newFileText)
            Button("创建") { session.createFile(named: newFileText, in: newItemParent) }
            Button("取消", role: .cancel) {}
        }
        // 属性
        .sheet(item: $propertiesEntry) { entry in
            FilePropertiesSheet(entry: entry,
                                currentPath: session.currentPath,
                                onClose: { propertiesEntry = nil })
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

    // MARK: 路径栏（面包屑：层级可点，右侧一键复制）

    /// 当前路径拆成可点击层级：[(显示名, 绝对路径)]
    private var breadcrumbSegments: [(label: String, path: String)] {
        let path = session.currentPath
        guard path != "/", !path.isEmpty else { return [("/", "/")] }
        var result: [(String, String)] = []
        var accumulated = ""
        for component in path.split(separator: "/") {
            accumulated += "/\(component)"
            result.append((String(component), accumulated))
        }
        return result
    }

    private var pathBar: some View {
        HStack(spacing: 6) {
            HStack(spacing: 3) {
                Button {
                    selection.removeAll()
                    session.list(".")
                } label: {
                    Image(systemName: "house")
                        .font(.system(size: 11))
                        .foregroundStyle(TermFlowPalette.accent)
                        .frame(width: 18, height: 18)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .clickableCursor()
                .help("回到主目录")

                ForEach(Array(breadcrumbSegments.enumerated()), id: \.offset) { _, segment in
                    Text("/")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(TermFlowPalette.textTertiary.opacity(0.7))
                    Button {
                        selection.removeAll()
                        session.list(segment.path)
                    } label: {
                        Text(segment.label)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(TermFlowPalette.textPrimary)
                            .lineLimit(1)
                            .padding(.horizontal, 3)
                            .frame(height: 18)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .clickableCursor()
                    .help("进入 \(segment.path)")
                }

                Spacer(minLength: 4)

                if session.listing { ProgressView().controlSize(.small) }
                if session.isShowingStaleDirectory {
                    Text("缓存")
                        .font(.system(size: 9))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                        .help("当前先显示缓存内容，正在后台刷新远端目录")
                }

                Button {
                    let pb = NSPasteboard.general
                    pb.clearContents()
                    pb.setString(session.currentPath, forType: .string)
                    showHint("已复制路径 \(session.currentPath)")
                } label: {
                    Image(systemName: "doc.on.doc")
                        .font(.system(size: 11))
                        .foregroundStyle(TermFlowPalette.textSecondary)
                        .frame(width: 18, height: 18)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .clickableCursor()
                .help("复制当前路径")
            }
            .padding(.horizontal, 8)
            .frame(height: 26)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(TermFlowPalette.accent.opacity(0.06))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(TermFlowPalette.divider, lineWidth: 0.5)
            )
            .help(session.currentPath)
        }
        .padding(.horizontal, 8)
        .frame(height: 38)
        .background(TermFlowPalette.panelSubBackground)
        .overlay(alignment: .bottom) { Rectangle().fill(TermFlowPalette.divider).frame(height: 1) }
    }

    // MARK: 操作栏（新建文件夹 / 上传 / 多选 / 下载 / 重命名 / 隐藏点文件）

    private var actionBar: some View {
        HStack(spacing: 2) {
            iconButton("folder.badge.plus", help: "新建文件夹") {
                newItemParent = nil
                newFolderText = ""
                newFolderPresented = true
            }
            iconButton("arrow.up.doc", help: "上传文件（目录递归）") { pickAndUpload() }
            TermFlowIconButton(systemImage: "checklist",
                               size: .toolbar,
                               isActive: isMultiSelect,
                               help: isMultiSelect ? "退出多选" : "多选（勾选后可批量下载）") {
                isMultiSelect.toggle()
                if !isMultiSelect { selection.removeAll() }
            }
            iconButton("arrow.down.doc", help: selection.isEmpty ? "先勾选要下载的条目" : "下载选中条目（目录递归）") {
                pickAndDownload()
            }
            .disabled(selection.isEmpty)
            iconButton("pencil", help: selection.count == 1 ? "重命名选中条目" : "选中 1 个条目后可重命名") {
                renameSelected()
            }
            .disabled(selection.count != 1)

            Spacer(minLength: 4)

            Text("\(visibleEntries.count) 项")
                .font(.system(size: 9, design: .monospaced))
                .foregroundStyle(TermFlowPalette.textTertiary)
                .padding(.trailing, 2)

            TermFlowIconButton(systemImage: showsHiddenFiles ? "eye" : "eye.slash",
                               size: .toolbar,
                               help: showsHiddenFiles ? "隐藏点文件" : "显示点文件（. 开头）") {
                showsHiddenFiles.toggle()
            }
        }
        .padding(.horizontal, 8)
        .frame(height: 32)
        .background(TermFlowPalette.panelBackground)
        .overlay(alignment: .bottom) { Rectangle().fill(TermFlowPalette.divider).frame(height: 1) }
    }

    // MARK: 目录列表

    /// 展示条目：默认隐藏 . 开头的点文件
    private var visibleEntries: [RemoteEntry] {
        guard !showsHiddenFiles else { return session.entries }
        return session.entries.filter { !$0.name.hasPrefix(".") }
    }

    private var entryList: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                if visibleEntries.isEmpty && !session.listing {
                    emptyListHint
                }
                ForEach(visibleEntries) { entry in
                    entryRow(entry)
                }
            }
            .padding(.vertical, 4)
        }
        .contextMenu {
            // 空白区右键：当前目录操作
            Button { session.refresh() } label: {
                Label("刷新此处", systemImage: "arrow.clockwise")
            }
            if let onFollowTerminalCWD {
                Button {
                    if let path = onFollowTerminalCWD() {
                        selection.removeAll()
                        session.list(path)
                    } else {
                        showHint("暂无可跟随的终端目录（先连接一台同配置服务器）")
                    }
                } label: {
                    Label("跟随终端目录", systemImage: "location")
                }
            }
            Menu {
                Button("新建文件夹") {
                    newItemParent = nil
                    newFolderText = ""
                    newFolderPresented = true
                }
                Button("新建文件") {
                    newItemParent = nil
                    newFileText = ""
                    newFilePresented = true
                }
            } label: {
                Label("新建", systemImage: "plus")
            }
            Divider()
            Button {
                copyToPasteboard(session.currentPath, what: "路径")
            } label: {
                Label("复制路径", systemImage: "arrow.triangle.2.circlepath")
            }
        }
    }

    private var emptyListHint: some View {
        HStack(spacing: 6) {
            Image(systemName: "folder")
                .font(.system(size: 12))
            Text(session.entries.isEmpty ? "目录为空" : "目录中只有点文件（点右下眼睛显示）")
                .font(.system(size: 11))
        }
        .foregroundStyle(TermFlowPalette.textTertiary)
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private func entryRow(_ entry: RemoteEntry) -> some View {
        let isSelected = selection.contains(entry.id)
        return HStack(spacing: 6) {
            if isMultiSelect {
                Image(systemName: isSelected ? "checkmark.square.fill" : "square")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(isSelected ? TermFlowPalette.accent : TermFlowPalette.textTertiary)
                    .frame(width: 14)
            }
            // 层级箭头：单击即展开进入该文件夹（文件行留空对齐）
            Button {
                guard entry.isDirectory else { return }
                selection.removeAll()
                session.enter(entry)
            } label: {
                Image(systemName: "chevron.right")
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(TermFlowPalette.textTertiary.opacity(0.65))
                    .frame(width: 12, height: 16)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .clickableCursor()
            .opacity(entry.isDirectory ? 1 : 0)
            .disabled(!entry.isDirectory)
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
            if isMultiSelect {
                toggleSelection(entry.id)
                return
            }
            // 单击展开模式下，目录单击即进入；其余情况为选中切换
            if entry.isDirectory && settings.sftpFolderExpandMode == "single" {
                openDirectory(entry, syncTerminal: settings.sftpDoubleClickSyncCD)
            } else {
                toggleSelection(entry.id)
            }
        }
        .onTapGesture(count: 2) {
            guard !isMultiSelect else { return }
            if entry.isDirectory {
                openDirectory(entry, syncTerminal: settings.sftpDoubleClickSyncCD)
            } else {
                selection.insert(entry.id)
                showHint("已选中 \(entry.name)——用工具栏「下载」保存到本地")
            }
        }
        .clickableCursor()
        .contextMenu { entryMenu(entry) }
        .onHover { hovering in
            // 悬停意图预加载（调度器内做防抖，快速掠过不会产生请求风暴）
            if hovering, entry.isDirectory { session.prefetchIntent(entry) }
        }
        .help(entry.longname.isEmpty ? entry.absolutePath : entry.longname)
    }

    @ViewBuilder
    private func entryMenu(_ entry: RemoteEntry) -> some View {
        Button { session.refresh() } label: {
            Label("刷新此处", systemImage: "arrow.clockwise")
        }
        if entry.isDirectory {
            Button {
                openDirectory(entry, syncTerminal: settings.sftpDoubleClickSyncCD)
            } label: {
                Label("进入目录", systemImage: "folder")
            }
            Button {
                revealInTerminal(entry)
            } label: {
                Label("在终端中打开（cd）", systemImage: "terminal")
            }
        }
        Button {
            selection = [entry.id]
            pickAndDownload()
        } label: {
            Label("下载到本地", systemImage: "arrow.down.circle")
        }
        if entry.isDirectory, onBroadcastFolder != nil {
            Button {
                onBroadcastFolder?(entry)
            } label: {
                Label("广播此文件夹", systemImage: "dot.radiowaves.left.and.right")
            }
        }
        Divider()
        Menu {
            Button("新建文件夹") {
                newItemParent = entry.isDirectory ? entry.absolutePath : nil
                newFolderText = ""
                newFolderPresented = true
            }
            Button("新建文件") {
                newItemParent = entry.isDirectory ? entry.absolutePath : nil
                newFileText = ""
                newFilePresented = true
            }
        } label: {
            Label("新建", systemImage: "plus")
        }
        Button {
            renameText = entry.name
            session.renamePrompt(entry)
        } label: {
            Label("重命名", systemImage: "pencil")
        }
        Button(role: .destructive) {
            selection = [entry.id]
            session.requestDeleteConfirmation([entry])
        } label: {
            Label("删除", systemImage: "trash")
        }
        Divider()
        Button {
            copyToPasteboard(entry.absolutePath, what: "路径")
        } label: {
            Label("复制路径", systemImage: "arrow.triangle.2.circlepath")
        }
        Button {
            copyToPasteboard(entry.name, what: "名称")
        } label: {
            Label("复制名称", systemImage: "doc.on.doc")
        }
        Divider()
        Button {
            propertiesEntry = entry
        } label: {
            Label("属性", systemImage: "info.circle")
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

    private func toggleSelection(_ id: String) {
        if selection.contains(id) {
            selection.remove(id)
        } else {
            selection.insert(id)
        }
    }

    private func renameSelected() {
        guard selection.count == 1,
              let entry = session.entries.first(where: { selection.contains($0.id) }) else { return }
        renameText = entry.name
        session.renamePrompt(entry)
    }

    private func revealInTerminal(_ entry: RemoteEntry) {
        guard let onRevealInTerminal else {
            showHint("没有可同步的 SSH 终端（先连接一台同配置服务器）")
            return
        }
        if onRevealInTerminal(entry.absolutePath) {
            showHint("已在终端执行 cd \(entry.absolutePath)")
        } else {
            showHint("没有可同步的 SSH 终端（先连接一台同配置服务器）")
        }
    }

    private func copyToPasteboard(_ text: String, what: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
        showHint("已复制\(what) \(text)")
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
        TermFlowIconButton(systemImage: system, size: .toolbar, help: help, action: action)
    }
}

// MARK: - 条目属性（右键「属性」）

struct FilePropertiesSheet: View {
    let entry: RemoteEntry
    let currentPath: String
    var onClose: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: entry.isDirectory ? "folder.fill" : "doc.fill")
                    .font(.system(size: 13))
                    .foregroundStyle(entry.isDirectory ? TermFlowPalette.accent : TermFlowPalette.textSecondary)
                Text("属性")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(TermFlowPalette.textPrimary)
                Spacer()
                TermFlowIconButton(systemImage: "xmark", help: "关闭", action: onClose)
            }
            .padding(.horizontal, 14)
            .frame(height: 44)
            .background(TermFlowPalette.panelSubBackground)
            .overlay(alignment: .bottom) { Rectangle().fill(TermFlowPalette.divider).frame(height: 1) }

            VStack(alignment: .leading, spacing: 10) {
                row("名称", entry.name)
                row("路径", entry.absolutePath)
                row("所在目录", currentPath)
                row("类型", entry.isSymlink ? "符号链接" : (entry.isDirectory ? "文件夹" : "文件"))
                row("大小", entry.isDirectory ? "—" : (entry.sizeLabel))
                row("权限", entry.permissionLabel)
                row("修改时间", entry.modificationDate.map {
                    $0.formatted(.dateTime.year().month(.twoDigits).day(.twoDigits)
                        .hour().minute().second())
                } ?? "—")
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)

            Spacer(minLength: 0)

            HStack {
                Spacer()
                TermFlowSecondaryButton("关闭", action: onClose)
            }
            .padding(12)
            .background(TermFlowPalette.panelBackground)
            .overlay(alignment: .top) { Rectangle().fill(TermFlowPalette.divider).frame(height: 1) }
        }
        .frame(width: 460, height: 330)
        .background(TermFlowPalette.windowBackground)
    }

    private func row(_ title: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(title)
                .font(.system(size: 10))
                .foregroundStyle(TermFlowPalette.textTertiary)
                .frame(width: 56, alignment: .leading)
            Text(value)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(TermFlowPalette.textPrimary)
                .textSelection(.enabled)
                .lineLimit(2)
                .truncationMode(.middle)
            Spacer(minLength: 0)
        }
    }
}

