import SwiftUI
import AppKit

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
    /// 在活跃 SSH 终端执行 cd；返回 false = 无可用终端
    var onRevealInTerminal: ((String) -> Bool)? = nil
    /// 广播此文件夹（打开广播向导；nil = 未接线）
    var onBroadcastFolder: ((SFTPSession, RemoteEntry) -> Void)? = nil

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
                    dismissHint: dismissHintSoon,
                    onRevealInTerminal: onRevealInTerminal,
                    onBroadcastFolder: onBroadcastFolder.flatMap { callback in
                        { entry in callback(files, entry) }
                    }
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

    /// 头部（截图版）：主机名 + 远端徽标 + 两个紧凑刷新/打开按钮
    private var header: some View {
        HStack(spacing: 8) {
            if activeFilesSession != nil || activeTerminal != nil {
                FilePaneTitleLabel(title: paneTitle, badge: "远端", badgeLeading: true)
            } else {
                Text("文件")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(TermFlowPalette.textPrimary)
            }

            Spacer(minLength: 4)

            TermFlowIconButton(systemImage: "arrow.clockwise", size: .compact, help: "刷新当前目录") {
                if let files = activeFilesSession {
                    files.refresh()
                    hint = "已刷新 \(files.currentPath)"
                } else {
                    hint = "先连接一台服务器，文件栏会自动跟随"
                }
                dismissHintSoon()
            }

            TermFlowIconButton(
                systemImage: "arrow.left.arrow.right.square",
                size: .compact,
                help: "打开文件传输窗口（左本地 / 右远程）"
            ) {
                if !onOpenSFTP() {
                    hint = "先连接一台服务器，才能打开文件传输窗口"
                    dismissHintSoon()
                }
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 46)
        .overlay(alignment: .bottom) { Rectangle().fill(TermFlowPalette.divider).frame(height: 1) }
    }

    /// 标题文案：当前文件会话的服务器展示名（未连接时为「未连接」）
    private var paneTitle: String {
        if let files = activeFilesSession { return files.config.displayName }
        if let term = activeTerminal { return term.config.displayName }
        return "未连接"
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

/// 文件面板宽度偏好：只用于决定次要列可见性
private struct FilePaneWidthPreferenceKey: PreferenceKey {
    static let defaultValue: CGFloat = .infinity

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = min(value, nextValue())
    }
}

private struct FileSessionContent: View {
    @ObservedObject var session: SFTPSession
    let terminalPath: String?
    @Binding var hint: String?
    var onOpenSFTP: () -> Bool
    var onRetry: () -> Void
    var dismissHint: () -> Void
    var onRevealInTerminal: ((String) -> Bool)?
    var onBroadcastFolder: ((RemoteEntry) -> Void)?

    @ObservedObject private var settings = TerminalSettings.shared

    @State private var selection = Set<String>()
    /// 药丸路径是否处于输入态
    @State private var pathEditing = false
    /// 本面板的导航历史（返回/前进；只在成功列举后推进）
    @State private var history = FileNavigationHistory()
    @State private var showsHiddenFiles = true
    @State private var newFolderText = ""
    @State private var newFolderPresented = false
    @State private var newFileText = ""
    @State private var newFilePresented = false
    @State private var newItemParent: String?
    @State private var renameText = ""
    @State private var propertiesEntry: RemoteEntry?

    /// 面板实测宽度：决定次要列是否显示（统一走 FilePaneMetrics 断点）
    @State private var paneWidth: CGFloat = .infinity

    private var showsDateColumn: Bool { paneWidth >= FilePaneMetrics.dateColumnMinWidth }
    private var showsKindColumn: Bool { paneWidth >= FilePaneMetrics.kindColumnMinWidth }
    private var showsSizeColumn: Bool { paneWidth >= FilePaneMetrics.sizeColumnMinWidth }

    private var displayPath: String? {
        if session.phase == .connected { return session.currentPath }
        if let terminalPath, !terminalPath.isEmpty { return terminalPath }
        return nil
    }

    /// 展示条目：默认隐藏 . 开头的点文件
    private var visibleEntries: [RemoteEntry] {
        guard !showsHiddenFiles else { return session.entries }
        return session.entries.filter { !$0.name.hasPrefix(".") }
    }

    /// 当前路径拆成可点击层级（窄面板只展示最后 3 级）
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

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            if let hint { hintBar(hint) }
            if session.phase == .connected {
                columnHeader
            }
            tree
        }
        .alert("新建文件夹", isPresented: $newFolderPresented) {
            TextField("文件夹名称", text: $newFolderText)
            Button("创建") { session.makeDirectory(named: newFolderText, in: newItemParent) }
            Button("取消", role: .cancel) {}
        }
        .alert("新建文件", isPresented: $newFilePresented) {
            TextField("文件名", text: $newFileText)
            Button("创建") { session.createFile(named: newFileText, in: newItemParent) }
            Button("取消", role: .cancel) {}
        }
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
        .alert("删除", isPresented: deletePresented) {
            Button("删除", role: .destructive) { session.confirmDelete() }
            Button("取消", role: .cancel) { session.pendingDelete = [] }
        } message: {
            Text("确定删除 \(session.pendingDelete.map(\.name).joined(separator: "、"))？目录会连同内容一并删除。")
        }
        .sheet(item: $propertiesEntry) { entry in
            FilePropertiesSheet(entry: entry,
                                currentPath: session.currentPath,
                                onClose: { propertiesEntry = nil })
        }
        .onAppear { history.visit(session.currentPath) }
        // 历史只在「成功列举后路径变化」时推进（SFTPSession.list 失败不改 currentPath）
        .onChange(of: session.currentPath) { _, new in
            history.visit(new)
            selection.removeAll()
        }
        // 只测宽、不参与布局：用于窄面板自动收起次要列
        .background(
            GeometryReader { proxy in
                Color.clear
                    .preference(key: FilePaneWidthPreferenceKey.self, value: proxy.size.width)
            }
        )
        .onPreferenceChange(FilePaneWidthPreferenceKey.self) { width in
            if abs(width - paneWidth) > 0.5 { paneWidth = width }
        }
    }

    // MARK: 工具栏（截图版：圆形导航 + 药丸路径 + 蓝色跳转）

    private var toolbar: some View {
        FilePaneToolbar(
            path: displayPath ?? session.currentPath,
            pathEditing: $pathEditing,
            validate: { input in input.hasPrefix("/") ? nil : "远程路径须以 / 开头" },
            onSubmit: { input in
                selection.removeAll()
                session.list(input)
            },
            ancestors: parentPaths,
            quickLocations: FileQuickLocations.remote(),
            canGoBack: history.canGoBack,
            canGoForward: history.canGoForward,
            isBusy: session.listing,
            onBack: {
                if let target = history.backTarget() {
                    selection.removeAll()
                    session.list(target)
                }
            },
            onForward: {
                if let target = history.forwardTarget() {
                    selection.removeAll()
                    session.list(target)
                }
            },
            onRefresh: { session.refresh() },
            onNewFolder: {
                newItemParent = nil
                newFolderText = ""
                newFolderPresented = true
            }
        ) {
            overflowMenu
        }
        .overlay(alignment: .bottom) { Rectangle().fill(TermFlowPalette.divider).frame(height: 0.5) }
    }

    /// 截图之外的入口收在这里（上传 / 下载选中 / 重命名 / 显示点文件 / 打开文件传输窗口）
    private var overflowMenu: some View {
        Menu {
            // 窄面板下导航圆钮会收起，这里始终保留同等能力
            Section("导航") {
                Button("上一级") {
                    selection.removeAll()
                    session.list((session.currentPath as NSString).deletingLastPathComponent)
                }
                .disabled(session.currentPath == "/" || session.currentPath.isEmpty)
                Button("前进") {
                    if let target = history.forwardTarget() {
                        selection.removeAll()
                        session.list(target)
                    }
                }
                .disabled(!history.canGoForward)
                Button("刷新") { session.refresh() }
                Button("新建文件夹…") {
                    newItemParent = nil
                    newFolderText = ""
                    newFolderPresented = true
                }
            }
            Section("操作") {
                Button("上传文件/目录…") { pickAndUpload() }
                Button("下载选中条目…") { pickAndDownload() }
                    .disabled(selection.isEmpty)
                Button("重命名选中条目…") { renameSelected() }
                    .disabled(selection.count != 1)
            }
            Section("显示") {
                Text("\(visibleEntries.count) 个条目")
                Button(showsHiddenFiles ? "隐藏点文件" : "显示点文件") { showsHiddenFiles.toggle() }
            }
            Section {
                if let path = displayPath {
                    Button("复制当前路径") { copyToPasteboard(path, what: "路径") }
                }
                Button("在文件传输窗口中打开") {
                    if !onOpenSFTP() { showHint("先连接一台服务器") }
                }
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: TermFlowControlTokens.iconInline))
                .frame(width: TermFlowControlTokens.hitCompact, height: TermFlowControlTokens.hitCompact)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .menuIndicator(.hidden)
        .clickableCursor()
        .help("更多操作")
    }

    /// 药丸路径右键可直达的上级路径（由浅到深，含根目录）
    private var parentPaths: [String] {
        FileBreadcrumb
            .components(of: session.currentPath)
            .dropLast()
            .map(\.path)
    }

    /// 表头全选框状态：当前可见条目是否都已选中
    private var allSelected: Bool {
        !visibleEntries.isEmpty && visibleEntries.allSatisfy { selection.contains($0.id) }
    }

    private func toggleSelectAll() {
        if allSelected {
            selection.removeAll()
        } else {
            selection = Set(visibleEntries.map(\.id))
        }
    }

    // MARK: 列头（截图版：名称 | 修改日期 | 类型 | 大小）

    private static let modifiedWidth: CGFloat = 96
    private static let kindWidth: CGFloat = 72
    private static let sizeWidth: CGFloat = 60
    private static let selectionWidth: CGFloat = 16

    private var columnHeader: some View {
        HStack(spacing: 6) {
            Button {
                toggleSelectAll()
            } label: {
                Image(systemName: allSelected ? "checkmark.square.fill" : "square")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(allSelected ? TermFlowPalette.accent : TermFlowPalette.textTertiary)
                    .frame(width: Self.selectionWidth)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .clickableCursor()
            .help(allSelected ? "取消全选" : "全选当前列表")
            // 与文件行图标同宽的空位：保证表头与行的「名称」列起点一致
            Color.clear.frame(width: 16, height: 1)
            // 名称
            Text("名称")
                .frame(maxWidth: .infinity, alignment: .leading)
            if showsDateColumn {
                Text("修改日期")
                    .frame(width: Self.modifiedWidth, alignment: .leading)
            }
            if showsKindColumn {
                Text("类型")
                    .frame(width: Self.kindWidth, alignment: .leading)
            }
            if showsSizeColumn {
                Text("大小")
                    .frame(width: Self.sizeWidth, alignment: .trailing)
            }
        }
        .font(.system(size: 10.5))
        .foregroundStyle(TermFlowPalette.textSecondary)
        .padding(.horizontal, 10)
        .frame(height: 26)
        .background(TermFlowPalette.panelSubBackground)
        .overlay(alignment: .bottom) {
            Rectangle().fill(TermFlowPalette.divider).frame(height: 0.5)
        }
    }


    // MARK: 目录内容

    @ViewBuilder
    private var tree: some View {
        switch session.phase {
        case .connected:
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if visibleEntries.isEmpty && !session.listing {
                        Text(session.entries.isEmpty ? "目录为空" : "目录中只有点文件（点右下眼睛显示）")
                            .font(.system(size: 10))
                            .foregroundStyle(TermFlowPalette.textTertiary)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                    } else {
                        ForEach(visibleEntries) { entry in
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
        let isSelected = selection.contains(entry.id)
        return HStack(spacing: 6) {
            // 选择框（截图版）：与列头方框对齐，点击只切换这一条
            Button {
                toggleSelection(entry.id)
            } label: {
                Image(systemName: isSelected ? "checkmark.square.fill" : "square")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(isSelected ? TermFlowPalette.accent : TermFlowPalette.textTertiary)
                    .frame(width: Self.selectionWidth)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .clickableCursor()

            FileGlyph(name: entry.name,
                      isDirectory: entry.isDirectory,
                      isSymlink: entry.isSymlink,
                      size: 11)
                .frame(width: 16)
            Text(entry.name)
                .font(.system(size: 11))
                .foregroundStyle(TermFlowPalette.textPrimary)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
            if showsDateColumn {
                Text(FilePaneFormatting.modifiedDateLabel(entry.modificationDate))
                    .font(.system(size: 9.5))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                    .lineLimit(1)
                    .frame(width: Self.modifiedWidth, alignment: .leading)
            }
            if showsKindColumn {
                Text(FilePaneFormatting.kindLabel(name: entry.name,
                                                  isDirectory: entry.isDirectory,
                                                  isSymlink: entry.isSymlink))
                    .font(.system(size: 9.5))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(width: Self.kindWidth, alignment: .leading)
            }
            if showsSizeColumn {
                Text(entry.sizeLabel)
                    .font(.system(size: 9.5, design: .monospaced))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                    .lineLimit(1)
                    .frame(width: Self.sizeWidth, alignment: .trailing)
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 24)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(isSelected ? TermFlowPalette.rowSelected : Color.clear)
        .contentShape(Rectangle())
        // 双击在前、单击在后：单击只选中，双击才进入目录
        .onTapGesture(count: 2) {
            guard entry.isDirectory else { return }
            selection.removeAll()
            session.enter(entry)
        }
        .onTapGesture {
            selection = [entry.id]
        }
        .clickableCursor()
        .contextMenu { entryMenu(entry) }
        .help(entry.absolutePath)
    }

    @ViewBuilder
    private func entryMenu(_ entry: RemoteEntry) -> some View {
        Button { session.refresh() } label: {
            Label("刷新此处", systemImage: "arrow.clockwise")
        }
        if entry.isDirectory {
            Button {
                selection.removeAll()
                session.enter(entry)
            } label: {
                Label("进入目录", systemImage: "folder")
            }
            if let onRevealInTerminal {
                Button {
                    if !onRevealInTerminal(entry.absolutePath) {
                        showHint("没有可同步的 SSH 终端（先连接一台同配置服务器）")
                    }
                } label: {
                    Label("在终端中打开（cd）", systemImage: "terminal")
                }
            }
        }
        Button {
            selection = [entry.id]
            pickAndDownload()
        } label: {
            Label("下载到本地", systemImage: "arrow.down.circle")
        }
        if entry.isDirectory, let onBroadcastFolder {
            Button {
                onBroadcastFolder(entry)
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

    // MARK: 上传 / 下载 / 重命名

    private func pickAndUpload() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.message = "选择要上传的本地文件/目录（目录递归上传到当前路径）"
        panel.prompt = "上传"
        guard panel.runModal() == .OK else { return }
        panel.urls.forEach { session.upload(local: $0) }
    }

    private func pickAndDownload() {
        let entries = selectedEntries()
        guard !entries.isEmpty else {
            showHint("先勾选要下载的条目")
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
        session.download(entries, to: dir)
    }

    private func renameSelected() {
        guard selection.count == 1,
              let entry = session.entries.first(where: { selection.contains($0.id) }) else { return }
        renameText = entry.name
        session.renamePrompt(entry)
    }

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

    private func copyToPasteboard(_ text: String, what: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        showHint("已复制\(what) \(text)")
    }

    private func showHint(_ text: String) {
        hint = text
        dismissHint()
    }

    private var renamePresented: Binding<Bool> {
        Binding(get: { session.pendingRename != nil },
                set: { if !$0 { session.pendingRename = nil } })
    }

    private var deletePresented: Binding<Bool> {
        Binding(get: { !session.pendingDelete.isEmpty },
                set: { if !$0 { session.pendingDelete = [] } })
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
                    .buttonStyle(TermFlowPageButtonStyle(kind: .standard)).clickableCursor()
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

// MARK: - 功能栏入口已并入截图版工具栏（见 FileSessionContent.toolbar / overflowMenu）