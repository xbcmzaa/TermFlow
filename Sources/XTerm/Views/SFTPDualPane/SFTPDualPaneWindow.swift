import SwiftUI
import AppKit
import UniformTypeIdentifiers

// MARK: - SFTP 浏览器窗口（v0.13.0；v0.19.2 改名/红绿灯融合/外观跟随）
// 左：本地（LocalBrowser）｜右：远程（SFTPSession 真实目录）。
// 双向拖拽：远程条目 → 本地面板（下载到本地当前目录）；本地文件/Finder 原生文件 → 远程面板（上传）。
// 智能上传：目录经 SFTPUploadPlanner 择优（≥15 文件且远端有 tar+gzip → 压缩上传；否则 4 路并发）。
// 底部：可视传输队列（进度条 + 速率 + 状态 + 断点续传重试）。
// 右键：预览 / Chmod 权限 / 重命名 / 复制路径 / 删除（二次确认）。

struct SFTPDualPaneWindow: View {
    @EnvironmentObject var appState: AppState
    /// 外观跟随设置的字体/颜色外观项（与主窗口同源：跟随系统/深色/浅色），
    /// 此前缺失导致系统深色模式下主窗口浅色、本窗口独自变暗
    @ObservedObject private var settings = TerminalSettings.shared
    let configID: UUID?
    @State private var session: SFTPSession?
    @State private var loadError: String?

    var body: some View {
        Group {
            if let session {
                DualPaneContent(session: session)
            } else if let loadError {
                VStack(spacing: 10) {
                    Image(systemName: "externaldrive.badge.exclamationmark")
                        .font(.system(size: 30, weight: .light))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                    Text(loadError)
                        .font(.system(size: 12))
                        .foregroundStyle(TermFlowPalette.textSecondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ProgressView("正在建立文件会话…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(minWidth: 940, minHeight: 560)
        // 裸 ignoresSafeArea（与主窗口同论证）：内容铺满标题栏区，红绿灯浮于应用自身表面；
        // 外观跟随设置的字体/颜色外观项（与主窗口一致，不再独自暗黑）
        .ignoresSafeArea()
        .background(TermFlowPalette.windowBackground)
        .preferredColorScheme(settings.colorScheme)
        .task { await load() }
    }

    private func load() async {
        guard session == nil else { return }
        guard let configID else {
            loadError = "未指定服务器"
            return
        }
        if let existing = appState.sidebarFiles(for: configID), !existing.isEnded {
            session = existing
            return
        }
        if let created = await appState.windowFiles(for: configID) {
            session = created
        } else {
            loadError = "无法建立文件会话：配置不存在或缺少可用凭据"
        }
    }
}

// MARK: - 双栏主体

struct DualPaneContent: View {
    @ObservedObject var session: SFTPSession
    @StateObject private var local = LocalBrowser()

    @State private var newFolderPresented = false
    @State private var newFolderName = ""
    @State private var renameText = ""
    @State private var previewEntry: RemoteEntry?
    @State private var chmodEntry: RemoteEntry?
    @State private var chmodText = "644"

    var body: some View {
        VStack(spacing: 0) {
            header
            HSplitView {
                LocalPane(
                    browser: local,
                    onUploadToRemote: { urls in upload(urls) },
                    onDownloadHere: { payloads in downloadHere(payloads) }
                )
                .frame(minWidth: 300, idealWidth: 470)

                RemotePane(
                    session: session,
                    onDownloadHere: { entries in session.download(entries, to: local.currentURL) },
                    onPreview: { previewEntry = $0 },
                    onChmod: { entry in
                        chmodText = String(entry.permissions.map { $0 & 0o777 } ?? 0o644, radix: 8)
                        chmodEntry = entry
                    },
                    onUploadPanel: { pickFilesForUpload() },
                    onNewFolder: {
                        newFolderName = ""
                        newFolderPresented = true
                    }
                )
                .frame(minWidth: 380, idealWidth: 560)
            }
            TransferQueueBar(session: session)
        }
        // 重命名（服务层 pendingRename 驱动）
        .alert("重命名", isPresented: renamePresented) {
            TextField("新名称", text: $renameText)
            Button("重命名") {
                if let entry = session.pendingRename { session.rename(entry, to: renameText) }
            }
            Button("取消", role: .cancel) { session.pendingRename = nil }
        } message: {
            Text("重命名 \(session.pendingRename?.name ?? "")")
        }
        // 删除二次确认
        .alert("删除", isPresented: deletePresented) {
            Button("删除", role: .destructive) { session.confirmDelete() }
            Button("取消", role: .cancel) { session.pendingDelete = [] }
        } message: {
            Text("确定删除 \(session.pendingDelete.map(\.name).joined(separator: "、"))？目录会连同内容一并删除。")
        }
        // 新建文件夹
        .alert("新建文件夹", isPresented: $newFolderPresented) {
            TextField("文件夹名称", text: $newFolderName)
            Button("创建") {
                let name = newFolderName.trimmingCharacters(in: .whitespacesAndNewlines)
                if !name.isEmpty { session.makeDirectory(named: name) }
            }
            Button("取消", role: .cancel) {}
        }
        // 预览
        .sheet(item: $previewEntry) { entry in
            PreviewSheet(session: session, entry: entry)
        }
        // Chmod
        .sheet(item: $chmodEntry) { entry in
            ChmodSheet(entry: entry, modeText: $chmodText) { mode in
                session.setPermissions(entry, mode: mode)
            }
        }
    }

    // MARK: 顶栏

    private var header: some View {
        HStack(spacing: 8) {
            // 红绿灯让位区（同主窗口工具条：系统按钮浮于其上，宽度容纳三键 + 边距）
            Color.clear.frame(width: 84)
            Image(systemName: "arrow.left.arrow.right.square")
                .font(.system(size: 13))
                .foregroundStyle(TermFlowPalette.accent)
            Text("SFTP 浏览器")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(TermFlowPalette.textPrimary)
            Text("\(session.config.displayName) · \(session.config.username)@\(session.config.host)")
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(TermFlowPalette.textSecondary)
                .lineLimit(1)

            Spacer()

            Text("智能上传：≥15 文件自动压缩 / 并发择优")
                .font(.system(size: 9))
                .foregroundStyle(TermFlowPalette.textTertiary)

            Button {
                session.refresh()
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 11))
                    .foregroundStyle(TermFlowPalette.textSecondary)
            }
            .buttonStyle(.plain)
            .help("刷新远端目录")
        }
        .padding(.horizontal, 12)
        .frame(height: 42)
        .background(TermFlowPalette.panelSubBackground)
        .overlay(alignment: .bottom) { Rectangle().fill(TermFlowPalette.divider).frame(height: 1) }
    }

    // MARK: 传输动作

    /// 上传：目录走智能模式（压缩/并发自动择优），单文件直传（断点续传生效）
    private func upload(_ urls: [URL]) {
        for url in urls {
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
                session.uploadFolderSmart(local: url)
            } else {
                session.upload(local: url)
            }
        }
    }

    /// 远程拖入本地：按路径解析为当前目录条目后下载到本地当前目录
    private func downloadHere(_ payloads: [RemoteDragPayload]) {
        let entries = payloads.compactMap { payload in
            session.entries.first { $0.absolutePath == payload.absolutePath }
        }
        guard !entries.isEmpty else { return }
        session.download(entries, to: local.currentURL)
    }

    private func pickFilesForUpload() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.message = "选择要上传的文件/目录（目录自动选择压缩或并发模式）"
        panel.prompt = "上传到远程"
        if panel.runModal() == .OK {
            upload(panel.urls)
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
}

// MARK: - 本地面板

private struct LocalPane: View {
    @ObservedObject var browser: LocalBrowser
    var onUploadToRemote: ([URL]) -> Void
    var onDownloadHere: ([RemoteDragPayload]) -> Void

    var body: some View {
        VStack(spacing: 0) {
            pathBar
            Divider().overlay(TermFlowPalette.divider)
            entriesList
        }
        .background(TermFlowPalette.panelBackground)
    }

    private var pathBar: some View {
        HStack(spacing: 6) {
            Text("本地")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(TermFlowPalette.textSecondary)
            Button { browser.goUp() } label: {
                Image(systemName: "chevron.up").font(.system(size: 10))
            }
            .buttonStyle(.plain)
            .help("上一级")
            Button { browser.refresh() } label: {
                Image(systemName: "arrow.clockwise").font(.system(size: 10))
            }
            .buttonStyle(.plain)
            .help("刷新")

            Menu {
                ForEach(LocalBrowser.quickLocations, id: \.0) { pair in
                    Button(pair.0) { browser.list(pair.1) }
                }
            } label: {
                Image(systemName: "house").font(.system(size: 10))
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .menuIndicator(.hidden)
            .help("快捷位置")

            Text(browser.currentURL.path)
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(TermFlowPalette.textPrimary)
                .lineLimit(1)
                .truncationMode(.head)
                .frame(maxWidth: .infinity, alignment: .leading)
            if browser.listing {
                ProgressView().controlSize(.small)
            }
        }
        .foregroundStyle(TermFlowPalette.textSecondary)
        .padding(.horizontal, 10)
        .frame(height: 36)
        .background(TermFlowPalette.panelSubBackground)
    }

    private var entriesList: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                if browser.entries.isEmpty {
                    Text("目录为空")
                        .font(.system(size: 10))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                        .padding(12)
                }
                ForEach(browser.entries) { entry in
                    row(entry)
                }
            }
            .padding(.vertical, 4)
        }
        .onDrop(of: [UTType.termFlowRemoteEntry], isTargeted: nil) { providers in
            handleRemoteDrop(providers)
        }
        .overlay(alignment: .bottom) {
            if let status = browser.statusMessage {
                Text(status)
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.statusError)
                    .padding(8)
            }
        }
    }

    private func row(_ entry: LocalEntry) -> some View {
        HStack(spacing: 6) {
            Image(systemName: entry.isDirectory ? "folder.fill" : "doc")
                .font(.system(size: 11))
                .foregroundStyle(entry.isDirectory ? TermFlowPalette.chartBlue : TermFlowPalette.textSecondary)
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
        .onTapGesture(count: 2) { browser.enter(entry) }
        .onDrag {
            let provider = NSItemProvider(contentsOf: entry.url) ?? NSItemProvider()
            provider.suggestedName = entry.name
            return provider
        }
        .contextMenu {
            Button("上传到远程当前目录") { onUploadToRemote([entry.url]) }
            Divider()
            Button("在 Finder 中显示") {
                NSWorkspace.shared.activateFileViewerSelecting([entry.url])
            }
        }
        .help(entry.url.path)
    }

    /// 远程条目拖入 → 下载到本地当前目录（逐条派发，避免跨并发域共享可变数组）
    private func handleRemoteDrop(_ providers: [NSItemProvider]) -> Bool {
        var accepted = false
        let typeID = UTType.termFlowRemoteEntry.identifier
        for provider in providers where provider.hasItemConformingToTypeIdentifier(typeID) {
            accepted = true
            _ = provider.loadDataRepresentation(forTypeIdentifier: typeID) { data, _ in
                guard let data, let payload = try? JSONDecoder().decode(RemoteDragPayload.self, from: data) else { return }
                DispatchQueue.main.async {
                    onDownloadHere([payload])
                }
            }
        }
        return accepted
    }
}

// MARK: - 远程面板

private struct RemotePane: View {
    @ObservedObject var session: SFTPSession
    var onDownloadHere: ([RemoteEntry]) -> Void
    var onPreview: (RemoteEntry) -> Void
    var onChmod: (RemoteEntry) -> Void
    var onUploadPanel: () -> Void
    var onNewFolder: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            pathBar
            Divider().overlay(TermFlowPalette.divider)
            entriesList
        }
        .background(TermFlowPalette.panelBackground)
    }

    private var pathBar: some View {
        HStack(spacing: 6) {
            Text("远程")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(TermFlowPalette.textSecondary)
            Button { session.goUp() } label: {
                Image(systemName: "chevron.up").font(.system(size: 10))
            }
            .buttonStyle(.plain)
            .help("上一级")
            Button { session.list(".") } label: {
                Image(systemName: "house").font(.system(size: 10))
            }
            .buttonStyle(.plain)
            .help("主目录")
            Button { session.refresh() } label: {
                Image(systemName: "arrow.clockwise").font(.system(size: 10))
            }
            .buttonStyle(.plain)
            .help("刷新")
            Button { onUploadPanel() } label: {
                Image(systemName: "arrow.up.doc").font(.system(size: 10))
            }
            .buttonStyle(.plain)
            .help("上传文件/目录（目录自动压缩或并发择优）")
            Button { onNewFolder() } label: {
                Image(systemName: "folder.badge.plus").font(.system(size: 10))
            }
            .buttonStyle(.plain)
            .help("新建文件夹")

            Text(session.currentPath)
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(TermFlowPalette.textPrimary)
                .lineLimit(1)
                .truncationMode(.head)
                .frame(maxWidth: .infinity, alignment: .leading)
            if session.listing {
                ProgressView().controlSize(.small)
            }
        }
        .foregroundStyle(TermFlowPalette.textSecondary)
        .padding(.horizontal, 10)
        .frame(height: 36)
        .background(TermFlowPalette.panelSubBackground)
    }

    private var entriesList: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                if session.phase != .connected {
                    Text(phaseText)
                        .font(.system(size: 10))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                        .padding(12)
                } else if session.entries.isEmpty && !session.listing {
                    Text("目录为空")
                        .font(.system(size: 10))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                        .padding(12)
                }
                ForEach(session.entries) { entry in
                    row(entry)
                }
            }
            .padding(.vertical, 4)
        }
        .onDrop(of: [.fileURL], isTargeted: nil) { providers in
            handleLocalDrop(providers)
        }
        .overlay(alignment: .bottom) {
            if let status = session.statusMessage {
                Text(status)
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.statusError)
                    .padding(8)
            }
        }
    }

    private var phaseText: String {
        switch session.phase {
        case .connecting: return "连接中…"
        case .failed(let message): return "连接失败：\(message)"
        case .closed: return "会话已关闭"
        case .idle: return "未连接"
        case .connected: return ""
        }
    }

    private func row(_ entry: RemoteEntry) -> some View {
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
            Text(entry.permissionLabel)
                .font(.system(size: 9, design: .monospaced))
                .foregroundStyle(TermFlowPalette.textTertiary)
            if !entry.isDirectory {
                Text(entry.sizeLabel)
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                    .frame(width: 62, alignment: .trailing)
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 24)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .onTapGesture(count: 2) {
            if entry.isDirectory { session.enter(entry) } else { onPreview(entry) }
        }
        .onDrag {
            RemoteDragPayload(name: entry.name, absolutePath: entry.absolutePath, isDirectory: entry.isDirectory).itemProvider
        }
        .contextMenu {
            Button("下载到本地当前目录") { onDownloadHere([entry]) }
            if !entry.isDirectory {
                Button("预览") { onPreview(entry) }
            }
            Divider()
            Button("重命名…") {
                session.pendingRename = entry
            }
            Button("权限…（Chmod）") { onChmod(entry) }
            Button("复制路径") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(entry.absolutePath, forType: .string)
            }
            Divider()
            Button("删除…", role: .destructive) {
                session.requestDeleteConfirmation([entry])
            }
        }
        .help("\(entry.absolutePath)\(entry.isDirectory ? "" : " · \(entry.sizeLabel)")")
    }

    /// 本地文件/Finder 文件拖入 → 上传（目录走智能模式）
    private func handleLocalDrop(_ providers: [NSItemProvider]) -> Bool {
        var accepted = false
        for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            accepted = true
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                guard let url else { return }
                DispatchQueue.main.async {
                    var isDir: ObjCBool = false
                    if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
                        session.uploadFolderSmart(local: url)
                    } else {
                        session.upload(local: url)
                    }
                }
            }
        }
        return accepted
    }
}

// MARK: - 可视传输队列（进度 + 速率 + 状态 + 断点续传重试）

private struct TransferQueueBar: View {
    @ObservedObject var session: SFTPSession

    var body: some View {
        if !session.transfers.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 6) {
                    Label("传输队列", systemImage: "arrow.left.arrow.right.circle")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(TermFlowPalette.textSecondary)
                    Text("\(session.transfers.filter { $0.state != .done }.count) 进行中 / \(session.transfers.count) 总任务")
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                    Spacer()
                }
                .padding(.horizontal, 12)
                .frame(height: 24)

                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(session.transfers) { job in
                            row(job)
                        }
                    }
                }
                .frame(maxHeight: 132)
            }
            .background(TermFlowPalette.panelBackground)
            .overlay(alignment: .top) { Rectangle().fill(TermFlowPalette.divider).frame(height: 1) }
        }
    }

    private func row(_ job: TransferJob) -> some View {
        HStack(spacing: 8) {
            Image(systemName: job.kind == .upload ? "arrow.up.circle.fill" : "arrow.down.circle.fill")
                .font(.system(size: 11))
                .foregroundStyle(job.kind == .upload ? TermFlowPalette.chartYellow : TermFlowPalette.statusInfo)
                .frame(width: 16)

            VStack(alignment: .leading, spacing: 2) {
                Text(job.sourceName)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                    .lineLimit(1)
                ProgressView(value: job.progress)
                    .controlSize(.small)
                    .tint(job.state.isFailed ? TermFlowPalette.statusError : TermFlowPalette.accent)
            }

            Spacer(minLength: 8)

            Text(speedText(job))
                .font(.system(size: 9, design: .monospaced))
                .foregroundStyle(TermFlowPalette.textTertiary)
                .frame(width: 84, alignment: .trailing)

            Text("\(MonitorFormatting.bytesText(job.transferredBytes))\(job.totalBytes.map { " / \(MonitorFormatting.bytesText($0))" } ?? "")")
                .font(.system(size: 9, design: .monospaced))
                .foregroundStyle(TermFlowPalette.textTertiary)
                .frame(width: 130, alignment: .trailing)

            Text(job.state.label)
                .font(.system(size: 9, weight: .medium))
                .foregroundStyle(job.state.isFailed ? TermFlowPalette.statusError : TermFlowPalette.textSecondary)
                .frame(width: 42, alignment: .trailing)

            if job.state.isFailed, job.localPath != nil {
                Button("续传") { session.resumeTransfer(job.id) }
                    .buttonStyle(.plain)
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(TermFlowPalette.accent)
                    .help("断点续传：从已传输位置继续")
            } else {
                Color.clear.frame(width: 28)
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 40)
        .overlay(alignment: .bottom) { Rectangle().fill(TermFlowPalette.divider.opacity(0.5)).frame(height: 0.5) }
    }

    private func speedText(_ job: TransferJob) -> String {
        guard job.state == .running, job.bytesPerSecond > 0 else { return "—" }
        return "\(MonitorFormatting.bytesText(UInt64(job.bytesPerSecond)))/s"
    }
}

// MARK: - 预览 Sheet（文本/图片；二进制如实提示）

private struct PreviewSheet: View {
    let session: SFTPSession
    let entry: RemoteEntry
    @Environment(\.dismiss) private var dismiss

    @State private var text: String?
    @State private var image: NSImage?
    @State private var info: String?
    @State private var isLoading = true

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: image != nil ? "photo" : "doc.text")
                    .foregroundStyle(TermFlowPalette.accent)
                Text(entry.name)
                    .font(.system(size: 12, weight: .semibold))
                Text(entry.sizeLabel)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                Spacer()
                Button("关闭") { dismiss() }
                    .keyboardShortcut(.escape, modifiers: [])
            }
            .padding(.horizontal, 14)
            .frame(height: 40)
            .background(TermFlowPalette.panelSubBackground)

            if isLoading {
                ProgressView("读取中…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let image {
                ScrollView([.horizontal, .vertical]) {
                    Image(nsImage: image)
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: 1200)
                        .padding(10)
                }
            } else if let text {
                ScrollView {
                    Text(text)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(TermFlowPalette.textPrimary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                }
            } else {
                Text(info ?? "无法预览")
                    .font(.system(size: 11))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(width: 680, height: 500)
        .background(TermFlowPalette.panelBackground)
        .task { await load() }
    }

    private func load() async {
        guard let data = await session.readFilePreview(entry) else {
            info = "无法读取该文件"
            isLoading = false
            return
        }
        let ext = entry.name.lowercased().split(separator: ".").last.map(String.init) ?? ""
        if ["png", "jpg", "jpeg", "gif", "webp", "bmp"].contains(ext), let img = NSImage(data: data) {
            image = img
        } else if let string = String(data: data, encoding: .utf8) {
            text = String(string.prefix(20000))
        } else {
            info = "二进制文件（\(entry.sizeLabel)），暂不支持预览"
        }
        isLoading = false
    }
}

// MARK: - Chmod Sheet

private struct ChmodSheet: View {
    let entry: RemoteEntry
    @Binding var modeText: String
    var onApply: (UInt32) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("修改权限 · \(entry.name)")
                .font(.system(size: 12, weight: .semibold))
            Text("当前：\(entry.permissionLabel)（\(String(entry.permissions.map { $0 & 0o777 } ?? 0o644, radix: 8))）")
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(TermFlowPalette.textTertiary)
            HStack(spacing: 8) {
                TextField("八进制，如 644", text: $modeText)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 130)
                ForEach(["644", "755", "600", "700"], id: \.self) { preset in
                    Button(preset) { modeText = preset }
                        .buttonStyle(.plain)
                        .font(.system(size: 10, design: .monospaced))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(RoundedRectangle(cornerRadius: 4).fill(TermFlowPalette.panelSubBackground))
                }
            }
            HStack {
                Spacer()
                Button("取消") { dismiss() }
                Button("应用") {
                    if let mode = UInt32(modeText, radix: 8) {
                        onApply(mode & 0o7777)
                        dismiss()
                    }
                }
                .keyboardShortcut(.return, modifiers: [])
            }
        }
        .padding(20)
        .frame(width: 360)
        .background(TermFlowPalette.panelBackground)
    }
}

// MARK: - 拖拽载荷 → NSItemProvider（自定义 UTType）

extension RemoteDragPayload {
    /// 注册为 com.xterm.remote-entry 自定义类型（拖入本地面板可识别）
    var itemProvider: NSItemProvider {
        let provider = NSItemProvider()
        let data = jsonString.data(using: .utf8) ?? Data()
        provider.registerDataRepresentation(
            forTypeIdentifier: UTType.termFlowRemoteEntry.identifier,
            visibility: .all
        ) { completion in
            completion(data, nil)
            return nil
        }
        return provider
    }
}