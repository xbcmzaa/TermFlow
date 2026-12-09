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
    /// 服务器下拉候选（跟随连接库变化，避免窗口开着时列表陈旧）
    @State private var availableServers: [SessionConfig] = []

    var body: some View {
        Group {
            if let session {
                DualPaneContent(session: session, servers: availableServers)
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
        .background(TermFlowPalette.windowBackground)
        // 原生标题栏标题：红绿灯右侧显示「SFTP 浏览器」（NSWindow.title，
        // 非内容区自绘）。主窗融合逻辑会把 titleVisibility 置为 hidden，
        // 这里在其后重新应用 visible（与设置窗口同一套原生形态）。
        .background(WindowNativeTitle(title: "SFTP 浏览器"))
        .preferredColorScheme(settings.colorScheme)
        .task { await load() }
        // 连接库变化时同步下拉候选（新增/改名/删除服务器都能即时反映）
        .onReceive(appState.store.$sessions) { list in
            availableServers = list.filter { $0.proto == .ssh }
        }
        // D-5：窗口只持有引用，会话生死由 AppState 统一裁决。
        // 关闭窗口时若仍有未结束的传输任务，会话会被保留（用户要的后台继续）。
        .onAppear {
            if let configID { appState.retainFileWindow(configID) }
        }
        .onDisappear {
            if let configID { appState.releaseFileWindow(configID) }
        }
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

    /// 栏位布局：P8-A 起为四种组合（本地↔远程、远程↔本地、远程 A↔B、本地↔本地）
    /// 定义在 `WorkspacePaneLayout`（Features/Files/FileWorkspaceLayout.swift），与测试共用。
    typealias PaneLayout = WorkspacePaneLayout

    @EnvironmentObject private var appState: AppState
    @ObservedObject var session: SFTPSession
    /// 下拉候选的服务器列表（由窗口注入；离屏渲染不应依赖 AppState 环境）
    var servers: [SessionConfig] = []
    @StateObject private var local = LocalBrowser()
    /// 本地↔本地模式的右栏（独立浏览位置与选择，不与左栏共享）
    @StateObject private var localPeer = LocalBrowser()

    /// 每栏来源（P8-A：两栏各一个下拉，各自决定这一栏展示本机还是某台服务器）
    @State private var leftSource: WorkspacePaneSource?
    @State private var rightSource: WorkspacePaneSource?
    /// 非主会话的远程实例缓存（key = configID）。主会话直接复用 `session`。
    @State private var remoteSessions: [UUID: SFTPSession] = [:]
    /// 每栏当前持有哪些非主会话的引用（切换来源 / 关窗时必须对称释放）
    @State private var leftRemoteRef: UUID?
    @State private var rightRemoteRef: UUID?
    /// 栏级建链错误（按侧显示，不干扰另一栏）
    @State private var leftError: String?
    @State private var rightError: String?
    /// 底部传输区：高度与收起状态（跨栏共用一份，窗口内唯一）
    @State private var transferPanel = TransferPanelLayout()
    /// 属性检查器（P8-C3）：窗口级 Inspector，展示焦点栏的选中项属性
    @State private var inspectorPresented = false
    @State private var focusedSide: PaneSide = .left
    @State private var leftSelectionInfos: [FileInspectorInfo] = []
    @State private var rightSelectionInfos: [FileInspectorInfo] = []
    /// 原生 Quick Look 预览（P8-E）：QLPreviewPanel 由它托管；远程文件先下载进专属缓存
    @StateObject private var quickLook = QuickLookController()

    /// 工作区实例标识（P8-G）：本窗口发起的传输都记这个身份，传输中心据此筛「当前工作区」。
    /// 跨启动不复用——旧任务因此自然落入「未分类」，不会被路径相同的窗口认领。
    @State private var workspaceID = UUID().uuidString
    @ObservedObject private var workspaceRegistry = TransferWorkspaceRegistry.shared

    @State private var newFolderPresented = false
    @State private var newFolderName = ""
    /// 「新建文件夹」实际作用的会话（双远程/远程在左时不能固定打到主会话）
    @State private var newFolderTarget: SFTPSession?
    @State private var renameText = ""
    @State private var previewEntry: RemoteEntry?
    @State private var chmodEntry: RemoteEntry?
    @State private var chmodText = "644"
    /// 跨主机传输：待发送条目 + 目标选择
    @State private var relayEntry: RemoteEntry?
    /// 跨主机批次（右键单项时长度为 1；批量时为用户选中的全部条目）
    @State private var relayCandidates: [RemoteEntry] = []
    @State private var relayError: String?
    /// 目标已存在同名文件时的待决策批次
    @State private var conflictBatch: ConflictBatch?

    var body: some View {
        VStack(spacing: 0) {
            // 上方：双栏（各栏独立导航 / 选择 / 搜索 / 排序）
            HSplitView {
                leftPane
                    .frame(minWidth: 300, idealWidth: derivedLayout == .localLocal ? 470 : 340)
                rightPane
                    .frame(minWidth: 340, idealWidth: 560)
            }
            .frame(maxHeight: .infinity)

            // 下方：统一传输列表（可拖动调高、可收起；数据来自 TransferManager）
            WorkspaceTransferPanel(layout: $transferPanel, workspaceID: workspaceID)
        }
        // Quick Look 加载/失败状态条（P8-E）：真实下载字节与可理解的错误，不覆盖面板
        .overlay(alignment: .bottom) { quickLookHUD }
        // 面板控制 responder（P8-E）：QLPreviewPanel 沿 responder 链找不到接受者会立刻
        // 收起（预览「闪现一下就消失」的根因）；此视图让本窗口接受面板控制
        .background(QuickLookPanelResponder(controller: quickLook))
        // 属性检查器（P8-C3）：侧边收起，不占文件列表空间；⌘I 开关；单选文件可快速查看（P8-E）
        .inspector(isPresented: $inspectorPresented) {
            FileInspectorView(items: focusedSide == .left ? leftSelectionInfos : rightSelectionInfos,
                              onPreview: { quickLookFromFocus() })
                .inspectorColumnWidth(min: 240, ideal: 280)
        }
        .background {
            Button("属性") { inspectorPresented.toggle() }
                .keyboardShortcut("i", modifiers: .command)
                .opacity(0)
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
                if !name.isEmpty { (newFolderTarget ?? session).makeDirectory(named: name) }
                newFolderTarget = nil
            }
            Button("取消", role: .cancel) { newFolderTarget = nil }
        }
        // 预览
        .sheet(item: $previewEntry) { entry in
            PreviewSheet(session: session, entry: entry)
        }
        // 目标同名文件冲突（覆盖 / 跳过 / 重命名 / 取消）
        .alert("目标已存在同名文件", isPresented: Binding(
            get: { conflictBatch != nil },
            set: { if !$0 { conflictBatch = nil } }
        ), presenting: conflictBatch) { batch in
            Button("覆盖") { applyConflict(.overwrite, to: batch) }
            Button("跳过") { applyConflict(.skip, to: batch) }
            Button("重命名") { applyConflict(.rename, to: batch) }
            Button("取消", role: .cancel) { conflictBatch = nil }
        } message: { batch in
            Text(conflictMessage(batch))
        }
        // 跨主机传输（远端 A → 远端 B，本地中继）
        .sheet(item: $relayEntry) { _ in
            RemoteRelaySheet(
                entries: relayCandidates,
                candidates: relayTargets,
                onCancel: {
                    relayEntry = nil
                    relayCandidates = []
                },
                onPick: { config in
                    let batch = relayCandidates
                    relayEntry = nil
                    relayCandidates = []
                    Task { await relay(batch, to: config) }
                }
            )
        }
        .alert("跨主机传输失败", isPresented: Binding(
            get: { relayError != nil },
            set: { if !$0 { relayError = nil } }
        )) {
            Button("好") { relayError = nil }
        } message: {
            Text(relayError ?? "")
        }
        // Chmod
        .sheet(item: $chmodEntry) { entry in
            ChmodSheet(entry: entry, modeText: $chmodText) { mode in
                session.setPermissions(entry, mode: mode)
            }
        }
        // D-5：两栏各自持有的非主会话引用随窗口一起归还（否则关窗后会成为无主会话）
        .onDisappear {
            if let id = leftRemoteRef { appState.releaseFileWindow(id) }
            if let id = rightRemoteRef { appState.releaseFileWindow(id) }
            workspaceRegistry.deactivate(workspaceID: workspaceID)
        }
        // P8-G：登记当前工作区（传输中心据此判断"当前"是哪个窗口）
        .onAppear { syncWorkspaceRegistration() }
        .onChange(of: resolvedLeft) { _, _ in syncWorkspaceRegistration() }
        .onChange(of: resolvedRight) { _, _ in syncWorkspaceRegistration() }
    }

    // MARK: 双栏来源（P8-A：每栏独立选源）

    /// 栏位标识（左/右），用于「这一栏的来源」与「对侧」的推导；
    /// rawValue 同时作为 Quick Look 预览归属键（P8-E）
    enum PaneSide: String {
        case left
        case right

        var opposite: PaneSide { self == .left ? .right : .left }
    }

    /// 来源名称（下拉已选定但会话可能仍在建立）
    private func sourceTitle(_ source: WorkspacePaneSource) -> String {
        guard let id = source.remoteID else { return "本机" }
        if id == session.config.id { return session.config.displayName }
        if let cached = remoteSessions[id] { return cached.config.displayName }
        return servers.first { $0.id == id }?.displayName ?? "未连接"
    }

    // MARK: 传输归属（P8-G）

    /// 工作区展示名：两栏当前指向的端点（窗口标题同款信息）
    private var workspaceLabelText: String {
        "\(sourceTitle(resolvedLeft)) ↔ \(sourceTitle(resolvedRight))"
    }

    private func syncWorkspaceRegistration() {
        workspaceRegistry.updateConnections(workspaceID: workspaceID,
                                            label: workspaceLabelText,
                                            left: resolvedLeft.remoteID,
                                            right: resolvedRight.remoteID)
    }

    /// 归属快照：**只在入队瞬间**取值，之后窗口切目录/换连接都不回写
    private func origin(_ protocolKind: TransferProtocol, pane: PaneSide? = nil) -> TransferOrigin {
        TransferOrigin.workspace(workspaceID,
                                 label: workspaceLabelText,
                                 pane: pane?.rawValue,
                                 protocolKind: protocolKind)
    }

    /// 某会话属于哪一栏（按两栏当前来源判断；两栏同源时无法区分，返回 nil）
    private func pane(forSession target: SFTPSession?) -> PaneSide? {
        guard let id = target?.config.id else { return nil }
        let left = resolvedLeft.remoteID == id
        let right = resolvedRight.remoteID == id
        if left && right { return nil }
        if left { return .left }
        if right { return .right }
        return nil
    }

    /// 某本地目录属于哪一栏（仅用于栏位元数据；两栏同目录时返回 nil）
    private func pane(forLocalDirectory url: URL) -> PaneSide? {
        let target = url.standardizedFileURL
        let left = local.currentURL.standardizedFileURL == target
        let right = localPeer.currentURL.standardizedFileURL == target
        if left && right { return nil }
        if left { return .left }
        if right { return .right }
        return nil
    }

    /// 每栏的默认来源：左本机、右主服务器（首次渲染前的兜底）
    private var resolvedLeft: WorkspacePaneSource { leftSource ?? .local }
    private var resolvedRight: WorkspacePaneSource { rightSource ?? .remote(session.config.id) }

    /// 两栏端点类型反推的组合（布局细节用；不再由顶部切换器手动指定）
    private var derivedLayout: PaneLayout {
        PaneLayout(leftKind: resolvedLeft.kind, rightKind: resolvedRight.kind)
    }

    private func source(on side: PaneSide) -> WorkspacePaneSource {
        side == .left ? resolvedLeft : resolvedRight
    }

    private func peerSource(of side: PaneSide) -> WorkspacePaneSource {
        side == .left ? resolvedRight : resolvedLeft
    }

    /// 取远程会话：主会话直接复用，其余走本窗口缓存
    private func remoteSession(_ source: WorkspacePaneSource) -> SFTPSession? {
        guard case .remote(let id) = source else { return nil }
        if id == session.config.id { return session }
        return remoteSessions[id]
    }

    /// 本窗口可辨识的全部远程会话（拖入解析、对侧判定都基于它）
    private var allRemoteSessions: [SFTPSession] {
        var result = [session]
        for (id, value) in remoteSessions where id != session.config.id {
            result.append(value)
        }
        return result
    }

    /// 栏下拉的候选：本机 + 所有 SSH 配置（当前会话始终在列，即使列表尚未刷新）
    private var sourceCandidates: [(source: WorkspacePaneSource, title: String)] {
        var items: [(WorkspacePaneSource, String)] = [(.local, "本机")]
        var seen: Set<UUID> = []
        for config in servers where config.proto == .ssh {
            guard seen.insert(config.id).inserted else { continue }
            items.append((.remote(config.id), config.displayName))
        }
        if seen.insert(session.config.id).inserted {
            items.append((.remote(session.config.id), session.config.displayName))
        }
        return items
    }

    /// 本地浏览器按侧固定：左栏恒为 `local`，右栏恒为 `localPeer`（切换来源不重置浏览位置）
    private func localBrowser(on side: PaneSide) -> LocalBrowser {
        side == .left ? local : localPeer
    }

    private func errorText(on side: PaneSide) -> String? {
        side == .left ? leftError : rightError
    }

    @ViewBuilder
    private var leftPane: some View { paneView(for: .left) }

    @ViewBuilder
    private var rightPane: some View { paneView(for: .right) }

    /// 单栏渲染：来源决定本机/远程，对侧来源决定上传下载的落点
    @ViewBuilder
    private func paneView(for side: PaneSide) -> some View {
        let current = source(on: side)
        let peer = peerSource(of: side)

        if current.kind == .local {
            LocalPane(
                browser: localBrowser(on: side),
                source: current,
                candidates: sourceCandidates,
                sourceError: errorText(on: side),
                sideKey: side == .left ? "left" : "right",
                workspaceID: workspaceID,
                workspaceLabel: workspaceLabelText,
                uploadTarget: remoteSession(peer),
                onPickSource: { selectSource($0, side: side) },
                onUploadToRemote: { urls in
                    guard let target = remoteSession(peer) else { return }
                    requestUpload(urls, to: target)
                },
                onPickUpload: remoteSession(peer) == nil ? nil : {
                    guard let target = remoteSession(peer) else { return }
                    pickFilesForUpload(to: target)
                },
                onDownloadHere: { payloads in
                    downloadHere(payloads, to: localBrowser(on: side))
                },
                peerIsLocal: peer.kind == .local,
                onCopyToPeer: { urls in
                    requestLocalCopy(urls, to: localBrowser(on: side.opposite).currentURL)
                },
                onCopyHere: { urls in
                    let destination = localBrowser(on: side).currentURL
                    let sources = LocalDropPlan.copySources(urls, into: destination)
                    guard !sources.isEmpty else { return }
                    requestLocalCopy(sources, to: destination)
                },
                onSelectionInfo: { infos in
                    if side == .left { leftSelectionInfos = infos } else { rightSelectionInfos = infos }
                },
                onFocus: { focusedSide = side },
                onInspect: { inspectorPresented = true },
                onQuickLook: { targets, index in
                    handleQuickLook(side.rawValue, targets, index, fetch: nil)
                }
            )
        } else if let target = remoteSession(current) {
            let peerRemote = remoteSession(peer)
            let peerIsLocal = peer.kind == .local
            RemotePane(
                session: target,
                source: current,
                candidates: sourceCandidates,
                sideKey: side == .left ? "left" : "right",
                workspaceID: workspaceID,
                workspaceLabel: workspaceLabelText,
                transferTitle: peerIsLocal
                    ? "下载到本机"
                    : "发送到 \(peerRemote?.config.displayName ?? "对侧")",
                onPickSource: { selectSource($0, side: side) },
                onTransfer: { entries in
                    if peerIsLocal {
                        requestDownload(entries, from: target, to: localBrowser(on: side.opposite).currentURL)
                    } else if let peerRemote {
                        sendToPeer(entries, from: target, to: peerRemote)
                    }
                },
                onPreview: { previewEntry = $0 },
                onChmod: { entry in
                    chmodText = String(entry.permissions.map { $0 & 0o777 } ?? 0o644, radix: 8)
                    chmodEntry = entry
                },
                onRelay: { entries in
                    guard let first = entries.first else { return }
                    relayCandidates = entries
                    relayEntry = first
                },
                onUploadPanel: { pickFilesForUpload(to: target) },
                onNewFolder: {
                    newFolderName = ""
                    newFolderTarget = target
                    newFolderPresented = true
                },
                onSelectionInfo: { infos in
                    if side == .left { leftSelectionInfos = infos } else { rightSelectionInfos = infos }
                },
                onFocus: { focusedSide = side },
                onInspect: { inspectorPresented = true },
                onQuickLook: { targets, index in
                    handleQuickLook(side.rawValue, targets, index, fetch: previewFetch(session: target))
                }
            )
        } else {
            PaneSourcePlaceholder(
                source: current,
                candidates: sourceCandidates,
                error: errorText(on: side),
                onPickSource: { selectSource($0, side: side) },
                onRetry: {
                    if let id = current.remoteID { loadRemote(id, side: side) }
                }
            )
        }
    }

    // MARK: Quick Look 预览（P8-E）

    /// 触发栏请求预览：同一栏再触发（Space）= 关闭/取消下载；不同栏 = 切换预览目标
    private func handleQuickLook(_ owner: String,
                                 _ targets: [QuickLookTarget],
                                 _ initialIndex: Int,
                                 fetch: QuickLookController.RemoteFetch?) {
        if quickLook.activeOwner == owner, quickLook.phase != .idle {
            // 刚打开 0.35s 内到达的第二次触发，视为同一次按键的重复分发：
            // 不关闭（否则面板刚出来就被自己关掉，真机表现为「闪现」）
            guard !quickLook.isInOpenGuardWindow else { return }
            quickLook.close()
            return
        }
        quickLook.open(targets, index: initialIndex, owner: owner, fetch: fetch)
    }

    /// 远程预览下载执行体：走会话的整文件读取（独立于传输中心，不产生任务）
    private func previewFetch(session: SFTPSession) -> QuickLookController.RemoteFetch {
        { target, destination, progress in
            guard case .remote(_, let entry) = target.origin else { return }
            try await session.readFileForPreview(entry, to: destination, progress: progress)
        }
    }

    /// 预览下载/失败状态条（面板打开期间显示真实进度；失败时面板已收起，错误留在底部）
    @ViewBuilder
    private var quickLookHUD: some View {
        if quickLook.phase != .idle {
            QuickLookStatusView(phase: quickLook.phase)
                .padding(.horizontal, 12)
                .padding(.bottom, 4)
        }
    }

    /// Inspector「快速查看」：用焦点栏当前选中文件构造预览（单文件；目录不响应）
    private func quickLookFromFocus() {
        let infos = focusedSide == .left ? leftSelectionInfos : rightSelectionInfos
        guard infos.count == 1, let info = infos.first, !info.isDirectory else { return }
        let current = source(on: focusedSide)
        if current.kind == .local {
            let target = QuickLookTarget(origin: .local(URL(fileURLWithPath: info.path)))
            handleQuickLook(focusedSide.rawValue, [target], 0, fetch: nil)
        } else if let session = remoteSession(current),
                  let entry = session.entries.first(where: { $0.absolutePath == info.path }) {
            let target = QuickLookTarget(origin: .remote(connectionID: session.config.id, entry: entry))
            handleQuickLook(focusedSide.rawValue, [target], 0, fetch: previewFetch(session: session))
        }
    }

    /// 切换某栏来源：引用计数先释放旧的、再持有新的，随后按需建链
    private func selectSource(_ next: WorkspacePaneSource, side: PaneSide) {
        let previous = source(on: side)
        guard previous != next else { return }

        let oldID = previous.remoteID
        let newID = next.remoteID
        if let oldID, oldID != session.config.id, oldID != newID {
            appState.releaseFileWindow(oldID)
        }
        if let newID, newID != session.config.id, newID != oldID {
            appState.retainFileWindow(newID)
        }
        let held = (newID == session.config.id) ? nil : newID

        switch side {
        case .left:
            leftRemoteRef = held
            leftSource = next
            leftError = nil
        case .right:
            rightRemoteRef = held
            rightSource = next
            rightError = nil
        }

        if let newID, newID != session.config.id, remoteSessions[newID] == nil {
            loadRemote(newID, side: side)
        }
    }

    /// 建立（或复用）非主会话；失败只影响本栏，另一栏照常
    private func loadRemote(_ configID: UUID, side: PaneSide) {
        Task {
            guard let created = await appState.windowFiles(for: configID) else {
                let message = "无法建立会话：配置不存在或缺少可用凭据"
                if side == .left { leftError = message } else { rightError = message }
                return
            }
            remoteSessions[configID] = created
        }
    }

    // MARK: 顶栏

    // MARK: 冲突策略

    enum ConflictBatch {
        /// 上传冲突：`session` 为目标的远程会话（双远程模式下可能来自任一栏）
        case upload(urls: [URL], names: [String], existing: Set<String>, session: SFTPSession)
        /// 下载冲突：`session` 为该批条目的来源会话，`destination` 为对侧本地目录
        case download(entries: [RemoteEntry], names: [String], existing: Set<String>,
                      session: SFTPSession, destination: URL)
        /// 跨主机冲突：`peer` 为目标会话，`source` 为来源会话
        case relay(entries: [RemoteEntry], names: [String], existing: Set<String>,
                   source: SFTPSession, peer: SFTPSession)
        /// 本地跨栏复制冲突（P8-C4）：`destination` 为对侧本地目录
        case localCopy(urls: [URL], names: [String], existing: Set<String>, destination: URL)

        var names: [String] {
            switch self {
            case .upload(_, let names, _, _): return names
            case .download(_, let names, _, _, _): return names
            case .relay(_, let names, _, _, _): return names
            case .localCopy(_, let names, _, _): return names
            }
        }

        var existing: Set<String> {
            switch self {
            case .upload(_, _, let existing, _): return existing
            case .download(_, _, let existing, _, _): return existing
            case .relay(_, _, let existing, _, _): return existing
            case .localCopy(_, _, let existing, _): return existing
            }
        }
    }

    private func conflictMessage(_ batch: ConflictBatch) -> String {
        let conflicts = batch.names.filter { batch.existing.contains($0) }
        let list = conflicts.prefix(3).joined(separator: "、")
        let suffix = conflicts.count > 3 ? " 等 \(conflicts.count) 个" : ""
        return "目标目录已存在：\(list)\(suffix)。覆盖会替换目标文件（写入走临时文件 + 原子替换，失败不破坏原文件）。"
    }

    private func applyConflict(_ policy: TransferConflictPolicy, to batch: ConflictBatch) {
        conflictBatch = nil
        guard policy != .cancel else { return }
        let plan = TransferConflictResolver.plan(sourceNames: batch.names,
                                                 existing: batch.existing,
                                                 policy: policy)
        switch batch {
        case .upload(let urls, _, _, let target):
            for (url, action) in zip(urls, plan.actions) {
                guard case .transfer(let name) = action else { continue }
                var isDir: ObjCBool = false
                let isDirectory = FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir)
                    && isDir.boolValue
                if isDirectory, name == url.lastPathComponent {
                    // 未重命名的目录：保留智能上传（tar 压缩 / 并发择优）
                    target.uploadFolderSmart(local: url,
                                              origin: origin(.sftp, pane: pane(forSession: target)))
                } else {
                    // D-7：重命名对目录与文件一致 —— 目标根目录改名，子项按新根递归
                    Task {
                        await TransferManager.shared.enqueueUpload(local: url,
                                                                  to: target.currentPath,
                                                                  remoteName: name == url.lastPathComponent ? nil : name,
                                                                  session: target,
                                                                  origin: origin(.sftp, pane: pane(forSession: target)))
                    }
                }
            }
        case .download(let entries, _, _, let source, let destination):
            for (entry, action) in zip(entries, plan.actions) {
                guard case .transfer(let name) = action else { continue }
                Task {
                    await TransferManager.shared.enqueueDownload(
                        entry: entry,
                        to: destination,
                        localName: name == entry.name ? nil : name,
                        session: source,
                        origin: origin(.sftp, pane: pane(forSession: source))
                    )
                }
            }
        case .relay(let entries, _, _, let source, let peer):
            let targetDir = peer.currentPath.isEmpty ? "/" : peer.currentPath
            // 跳过的条目不会入队：先把 zip 结果按 actions 过滤成「实际入队」的子序列
            let queued = zip(entries, plan.actions).compactMap { entry, action -> (RemoteEntry, String?)? in
                guard case .transfer(let name) = action else { return nil }
                return (entry, name == entry.name ? nil : name)
            }
            guard !queued.isEmpty else { return }
            Task {
                await TransferManager.shared.enqueueRemoteToRemote(
                    entries: queued.map(\.0),
                    from: source,
                    to: peer,
                    targetDir: targetDir,
                    targetNames: queued.map(\.1),
                    origin: origin(.sftp, pane: pane(forSession: source))
                )
            }
        case .localCopy(let urls, _, _, let destination):
            // 与 remoteToRemote 相同的模式：按 plan 过滤后整批入队（目录在 Manager 内递归展开）
            let queued = zip(urls, plan.actions).compactMap { url, action -> (URL, String?)? in
                guard case .transfer(let name) = action else { return nil }
                return (url, name == url.lastPathComponent ? nil : name)
            }
            guard !queued.isEmpty else { return }
            Task {
                await TransferManager.shared.enqueueLocalCopy(
                    urls: queued.map(\.0),
                    to: destination,
                    targetNames: queued.map(\.1),
                    origin: origin(.local, pane: pane(forLocalDirectory: destination))
                )
            }
        }
    }

    // MARK: 对侧直发

    /// 跨主机目标候选：所有 SSH 配置（含主会话，供「发送到其他服务器」使用）
    private var relayTargets: [SessionConfig] {
        appState.store.sessions.filter { $0.proto == .ssh }
    }

    /// 对侧直发：两栏都是远程时直接入队，不弹服务器选择。
    /// 目标同名冲突仍走统一四策略（覆盖/跳过/重命名/取消），不静默覆盖。
    private func sendToPeer(_ entries: [RemoteEntry], from source: SFTPSession, to peer: SFTPSession) {
        guard !entries.isEmpty else { return }
        // 两栏指向同一台服务器时会话被共享，路径也联动，互传没有意义——如实告知而不是静默无反应
        guard source !== peer else {
            relayError = "两侧指向同一台服务器，请先在一栏的下拉里切换到其他服务器。"
            return
        }
        let names = entries.map(\.name)
        let existing = Set(peer.entries.map(\.name))
        if names.contains(where: { existing.contains($0) }) {
            conflictBatch = .relay(entries: entries, names: names, existing: existing,
                                   source: source, peer: peer)
            return
        }
        let targetDir = peer.currentPath.isEmpty ? "/" : peer.currentPath
        Task {
            await TransferManager.shared.enqueueRemoteToRemote(entries: entries,
                                                               from: source,
                                                               to: peer,
                                                               targetDir: targetDir,
                                                               origin: origin(.sftp, pane: pane(forSession: source)))
        }
    }

    /// 判断条目来自哪一栏：用于「发送到其他服务器」的来源判定
    private func sourceSession(for entries: [RemoteEntry]) -> SFTPSession {
        guard let first = entries.first else { return session }
        return allRemoteSessions.first {
            $0.entries.contains(where: { $0.absolutePath == first.absolutePath })
        } ?? session
    }

    // MARK: 传输动作

    /// 上传入口：先检测目标同名文件，有冲突交用户决策。
    /// `target` 为空表示本栏主远程会话；双远程模式下左栏上传会显式传入自己的会话。
    private func requestUpload(_ urls: [URL], to target: SFTPSession? = nil) {
        let targetSession = target ?? session
        let names = urls.map(\.lastPathComponent)
        let existing = Set(targetSession.entries.map(\.name))
        if names.contains(where: { existing.contains($0) }) {
            conflictBatch = .upload(urls: urls, names: names, existing: existing, session: targetSession)
        } else {
            upload(urls, to: targetSession)
        }
    }

    /// 下载入口：同名本地文件同样交用户决策（默认不会静默覆盖）。
    /// `destination` 为对侧本地面板的当前目录（每栏各自决定落点，不再固定写死）。
    private func requestDownload(_ entries: [RemoteEntry], from source: SFTPSession, to destination: URL) {
        let names = entries.map(\.name)
        let existing = Set((try? FileManager.default.contentsOfDirectory(atPath: destination.path)) ?? [])
        if names.contains(where: { existing.contains($0) }) {
            conflictBatch = .download(entries: entries, names: names, existing: existing,
                                      session: source, destination: destination)
        } else {
            for entry in entries {
                Task {
                    await TransferManager.shared.enqueueDownload(entry: entry,
                                                                 to: destination,
                                                                 session: source,
                                                                 origin: origin(.sftp, pane: pane(forSession: source)))
                }
            }
        }
    }

    // MARK: 本地跨栏复制（P8-C4）

    /// 本地 A → 本地 B 复制入口：冲突走统一四策略，入队走 `.localCopy` 任务类型
    /// （不是伪装成 SFTP 上传/下载；任务中心展示为「本机复制」）。
    private func requestLocalCopy(_ urls: [URL], to destination: URL) {
        guard !urls.isEmpty else { return }
        let names = urls.map(\.lastPathComponent)
        let existing = Set((try? FileManager.default.contentsOfDirectory(atPath: destination.path)) ?? [])
        if names.contains(where: { existing.contains($0) }) {
            conflictBatch = .localCopy(urls: urls, names: names, existing: existing,
                                       destination: destination)
        } else {
            Task {
                await TransferManager.shared.enqueueLocalCopy(urls: urls,
                                                              to: destination,
                                                              origin: origin(.local, pane: pane(forLocalDirectory: destination)))
            }
        }
    }

    /// 上传：目录走智能模式（压缩/并发自动择优），单文件直传（断点续传生效）
    private func upload(_ urls: [URL], to target: SFTPSession? = nil) {
        let targetSession = target ?? session
        let origin = origin(.sftp, pane: pane(forSession: targetSession))
        for url in urls {
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
                targetSession.uploadFolderSmart(local: url, origin: origin)
            } else {
                targetSession.upload(local: url, origin: origin)
            }
        }
    }

    /// 远程拖入本地：按路径解析为条目后下载到**该本地栏**的当前目录
    private func downloadHere(_ payloads: [RemoteDragPayload], to browser: LocalBrowser) {
        for payload in payloads {
            let source = allRemoteSessions
                .first { $0.entries.contains(where: { $0.absolutePath == payload.absolutePath }) }
            guard let source,
                  let entry = source.entries.first(where: { $0.absolutePath == payload.absolutePath })
            else { continue }
            Task {
                await TransferManager.shared.enqueueDownload(entry: entry,
                                                             to: browser.currentURL,
                                                             session: source,
                                                             origin: origin(.sftp,
                                                                            pane: browser === localPeer ? .right : .left))
            }
        }
    }

    /// 跨主机：源会话已就绪，目标会话经 AppState 的 provider 建立（等待连接就绪）
    private func relay(_ entries: [RemoteEntry], to config: SessionConfig) async {
        guard !entries.isEmpty else { return }
        guard let target = await TransferManager.shared.sessionProvider?(config.id) else {
            relayError = "无法连接目标服务器：\(config.displayName)"
            return
        }
        let dir = target.currentPath.isEmpty ? "/" : target.currentPath
        await TransferManager.shared.enqueueRemoteToRemote(entries: entries,
                                                           from: sourceSession(for: entries),
                                                           to: target,
                                                           targetDir: dir)
    }

    private func pickFilesForUpload(to target: SFTPSession? = nil) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.message = "选择要上传的文件/目录（目录自动选择压缩或并发模式）"
        panel.prompt = "上传到远程"
        if panel.runModal() == .OK {
            upload(panel.urls, to: target)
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
    /// 本栏来源（下拉选中项；本地面板在切换来源后仍保留自己的浏览位置）
    var source: WorkspacePaneSource
    var candidates: [(source: WorkspacePaneSource, title: String)]
    var sourceError: String?
    /// 偏好持久化的栏位键（"left" / "right"，P8-B）
    var sideKey: String
    /// 所属工作区（P8-G）：拖出到 Finder 的远程条目按此归属入队
    var workspaceID: String = ""
    var workspaceLabel: String = ""
    /// 对侧远程会话：决定这一栏是否提供上传入口（对侧也是本机时为空）
    var uploadTarget: SFTPSession?
    var onPickSource: (WorkspacePaneSource) -> Void
    var onUploadToRemote: ([URL]) -> Void
    /// 打开文件选择器上传到对侧服务器（对侧非远程时为空）
    var onPickUpload: (() -> Void)?
    var onDownloadHere: ([RemoteDragPayload]) -> Void
    /// 对侧也是本机：跨栏复制（P8-C4）
    var peerIsLocal: Bool = false
    var onCopyToPeer: ([URL]) -> Void = { _ in }
    /// 拖入**本栏**（Finder / 其他窗口的本地栏）→ 复制到本栏当前目录。
    /// 与 `onCopyToPeer` 的区别：落点就是松手的那一栏，不是「对侧」——
    /// 跨窗口拖拽若按对侧语义落盘，文件会跑到另一个窗格的目录里（真机表现为「拷不过去」）。
    var onCopyHere: ([URL]) -> Void = { _ in }
    /// 选中项变化 → 上报属性信息给窗口检查器（P8-C3）
    var onSelectionInfo: ([FileInspectorInfo]) -> Void = { _ in }
    /// 本栏获得键盘/点击焦点（P8-C2/C3：⌘A 与检查器都作用于焦点栏）
    var onFocus: () -> Void = {}
    /// 打开属性检查器（P8-C3）
    var onInspect: () -> Void = {}
    /// 原生 Quick Look 预览（P8-E）：目标序列 + 初始索引
    var onQuickLook: ([QuickLookTarget], Int) -> Void = { _, _ in }

    /// 单元格几何（P8-F 拖出命中判断；引用类型，滚动更新不触发重渲染）
    @State private var frameStore = FileCellFrameStore()
    /// 拖出结果提示（真实计数：完成/失败/未接收）
    @State private var dragStatus: String?

    private var allowsUpload: Bool { uploadTarget != nil }

    /// 多选（Phase 6-B）：Command 切换、Shift 区间、⌘A 全选、Esc 清空
    @State private var selection = FileListSelection<String>()
    /// 本栏独立的显示偏好（P8-B）：搜索/排序/隐藏文件/时间分组 + 视图模式，持久化
    @State private var display = FilePaneSettings()
    /// 本栏独立导航历史（P8-C1）：放 Pane 而非会话/浏览器，两栏同配置也互不影响
    @State private var history = FileNavigationHistory()
    @State private var pathEditing = false
    @FocusState private var listFocused: Bool
    /// 窄窗口工具栏收纳（TF-NETCATTY-01）
    @State private var paneWidth: CGFloat = 600
    @State private var searchFocusRequest = 0

    private var query: FilePaneQuery { display.query }

    private var displayedEntries: [LocalEntry] {
        query.apply(to: browser.entries,
                    name: { $0.name },
                    size: { $0.size },
                    modified: { $0.modificationDate },
                    isDirectory: { $0.isDirectory })
    }

    /// 展示段落：未分组时整栏一段（无标题）；分组时「文件夹 + 各时间组」
    private var displaySections: [(bucket: TimeGroupBucket?, title: String, items: [LocalEntry])] {
        guard query.groupByTime else {
            return [(bucket: nil, title: "", items: displayedEntries)]
        }
        return TimeGroupBucket.sections(from: displayedEntries,
                                        now: Date(),
                                        modified: { $0.modificationDate },
                                        isDirectory: { $0.isDirectory })
    }

    private var orderedIDs: [String] { displayedEntries.map(\.id) }
    private var selectedEntries: [LocalEntry] {
        selection.ordered(in: orderedIDs).compactMap { id in
            browser.entries.first { $0.id == id }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            pathBar
            if let sourceError {
                Text(sourceError)
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.statusError)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
            }
            if selection.count > 1 { batchBar }
            Divider().overlay(TermFlowPalette.divider)
            if display.viewMode == .detail {
                FileColumnHeader(query: $display.query,
                                 columns: display.columns,
                                 density: display.density,
                                 showsPermissions: false)
            }
            entriesList
        }
        .background(TermFlowPalette.panelBackground)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { paneWidth = $0 }
        .onAppear {
            display = FilePaneSettings.load(side: sideKey)
            // 初始路径入历史（back 从这里开始）
            history.visit(browser.currentURL.path)
        }
        .onChange(of: display) { _, value in value.save(side: sideKey) }
        // 导航历史只在「成功列出新目录」后推进：LocalBrowser 失败不改 currentURL，
        // 因此这里不会把失败路径写进历史（P8-C1 §3.2）
        .onChange(of: browser.currentURL) { _, new in
            history.visit(new.path)
            selection.clear()
        }
        .onChange(of: orderedIDs) { _, new in selection.prune(to: new) }
        .onChange(of: selection) { _, _ in reportSelectionInfo() }
        .onChange(of: listFocused) { _, focused in
            if focused { onFocus() }
        }
    }

    /// 选中项属性 → 窗口检查器（本地读 attributesOfItem，量级毫秒）
    private func reportSelectionInfo() {
        let infos = selectedEntries.compactMap { FileInspectorInfo.local(url: $0.url) }
        onSelectionInfo(infos)
    }

    /// 拖出结果提示：数字全部来自真实请求/完成/失败，6 秒后自动收起
    private func showDragStatus(_ text: String) {
        dragStatus = text
        Task {
            try? await Task.sleep(for: .seconds(6))
            if dragStatus == text { dragStatus = nil }
        }
    }

    /// 批量操作条：只在多选时出现，避免单文件场景挤压列表
    private var batchBar: some View {
        HStack(spacing: 8) {
            Text("已选 \(selection.count) 项")
                .font(.system(size: 9.5, design: .monospaced))
                .foregroundStyle(TermFlowPalette.textSecondary)
            Spacer(minLength: 0)
            if peerIsLocal {
                Button("复制到对侧") { onCopyToPeer(selectedEntries.map(\.url)) }
                    .buttonStyle(.borderless)
                    .font(.system(size: 10))
            }
            if allowsUpload {
                Button("上传") { onUploadToRemote(selectedEntries.map(\.url)) }
                    .buttonStyle(.borderless)
                    .font(.system(size: 10))
            }
            Button("属性") { onInspect() }
                .buttonStyle(.borderless)
                .font(.system(size: 10))
            Button("取消选择") { selection.clear() }
                .buttonStyle(.borderless)
                .font(.system(size: 10))
        }
        .padding(.horizontal, 10)
        .frame(height: 24)
        .background(TermFlowPalette.accent.opacity(0.08))
    }

    private var pathBar: some View {
        let compact = FileToolbarLayout.isCompact(width: paneWidth)
        return HStack(spacing: 6) {
            PaneSourceMenu(source: source, candidates: candidates, onPick: onPickSource)
            // 导航历史（P8-C1）：后退 / 前进，仅在有可达历史时可用
            TermFlowIconButton(systemImage: "chevron.left", size: .compact, help: "后退") {
                if let target = history.backTarget() {
                    browser.list(URL(fileURLWithPath: target))
                }
            }
            .disabled(!history.canGoBack)
            if !compact {
                TermFlowIconButton(systemImage: "chevron.right", size: .compact, help: "前进") {
                    if let target = history.forwardTarget() {
                        browser.list(URL(fileURLWithPath: target))
                    }
                }
                .disabled(!history.canGoForward)
            }
            TermFlowIconButton(systemImage: "chevron.up", size: .compact, help: "上一级") {
                browser.goUp()
            }
            if !compact {
                TermFlowIconButton(systemImage: "arrow.clockwise", size: .compact, help: "刷新") {
                    browser.refresh()
                }

                Menu {
                    ForEach(LocalBrowser.quickLocations, id: \.0) { pair in
                        Button(pair.0) { browser.list(pair.1) }
                    }
                } label: {
                    Image(systemName: "house")
                        .font(.system(size: TermFlowControlTokens.iconInline))
                        .frame(width: TermFlowControlTokens.hitCompact, height: TermFlowControlTokens.hitCompact)
                        .contentShape(Rectangle())
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .menuIndicator(.hidden).clickableCursor()
                .help("快捷位置")
            }

            // 路径区：面包屑 ⇄ 手动输入（P8-C1）
            if pathEditing {
                FilePathInputView(
                    initialPath: browser.currentURL.path,
                    validate: { input in
                        let url = URL(fileURLWithPath: input)
                        var isDir: ObjCBool = false
                        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else {
                            return "路径不存在"
                        }
                        guard isDir.boolValue else { return "不是目录" }
                        return nil
                    },
                    onSubmit: { input in
                        pathEditing = false
                        browser.list(URL(fileURLWithPath: input))
                    },
                    onCancel: { pathEditing = false }
                )
            } else {
                FileBreadcrumbView(path: browser.currentURL.path) { target in
                    browser.list(URL(fileURLWithPath: target))
                }
                TermFlowIconButton(systemImage: "pencil.line", size: .compact, help: "输入路径") {
                    pathEditing = true
                }
            }
            if browser.listing {
                ProgressView().controlSize(.small)
            }

            FilePaneQueryControls(query: $display.query,
                                  viewMode: $display.viewMode,
                                  columns: $display.columns,
                                  density: $display.density,
                                  matchCount: displayedEntries.count,
                                  totalCount: browser.entries.count,
                                  compact: compact,
                                  focusRequest: searchFocusRequest)

            Menu {
                if let onPickUpload {
                    Button("上传到对侧服务器…") { onPickUpload() }
                }
                Button("在 Finder 中打开") {
                    NSWorkspace.shared.activateFileViewerSelecting([browser.currentURL])
                }
                if compact {
                    Divider()
                    Menu("排序") {
                        ForEach(FileSortKey.allCases, id: \.self) { key in
                            Button {
                                if display.query.sortKey == key {
                                    display.query.ascending.toggle()
                                } else {
                                    display.query.sortKey = key
                                    display.query.ascending = true
                                }
                            } label: {
                                if display.query.sortKey == key {
                                    Label("\(key.label)（\(display.query.ascending ? "升序" : "降序")）",
                                          systemImage: display.query.ascending ? "chevron.up" : "chevron.down")
                                } else {
                                    Label(key.label, systemImage: key.icon)
                                }
                            }
                        }
                    }
                    Menu("显示") {
                        Section("视图") {
                            ForEach(PaneViewMode.allCases, id: \.self) { mode in
                                Button(mode.label) { display.viewMode = mode }
                            }
                        }
                        Section {
                            Button(display.query.showsHidden ? "✓ 显示隐藏文件" : "显示隐藏文件") {
                                display.query.showsHidden.toggle()
                            }
                            Button(display.query.groupByTime ? "✓ 按修改时间分组" : "按修改时间分组") {
                                display.query.groupByTime.toggle()
                            }
                        }
                        Section("列（详细模式）") {
                            Button(display.columns.showsSize ? "✓ 大小" : "大小") {
                                display.columns.showsSize.toggle()
                            }
                            Button(display.columns.showsModified ? "✓ 修改时间" : "修改时间") {
                                display.columns.showsModified.toggle()
                            }
                            Button(display.columns.showsPermissions ? "✓ 权限" : "权限") {
                                display.columns.showsPermissions.toggle()
                            }
                        }
                    }
                    Button("切换为\(display.density.opposite.label)列表") {
                        display.density = display.density.opposite
                    }
                    Divider()
                    Menu("快捷位置") {
                        ForEach(LocalBrowser.quickLocations, id: \.0) { pair in
                            Button(pair.0) { browser.list(pair.1) }
                        }
                    }
                    Button("前进") {
                        if let target = history.forwardTarget() {
                            browser.list(URL(fileURLWithPath: target))
                        }
                    }
                    .disabled(!history.canGoForward)
                }
                Button("刷新") { browser.refresh() }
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
                } else if displayedEntries.isEmpty {
                    Text("无匹配项")
                        .font(.system(size: 10))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                        .padding(12)
                }
                ForEach(Array(displaySections.enumerated()), id: \.offset) { _, section in
                    if !section.title.isEmpty {
                        groupHeader(section.title)
                    }
                    if display.viewMode == .icon {
                        LazyVGrid(columns: iconGridColumns, alignment: .leading, spacing: 4) {
                            ForEach(section.items) { iconCell($0) }
                        }
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                    } else {
                        ForEach(section.items) { row($0, detail: display.viewMode == .detail) }
                    }
                }
            }
            .padding(.vertical, 4)
        }
        .focusable()
        .focused($listFocused)
        .onKeyPress { press in
            if press.modifiers.contains(.command), press.key == KeyEquivalent("f") {
                searchFocusRequest += 1
                return .handled
            }
            if press.modifiers.contains(.command), press.key == KeyEquivalent("a") {
                selection.selectAll(orderedIDs)
                return .handled
            }
            if press.key == .escape {
                selection.clear()
                return .handled
            }
            // Space（P8-E）：打开/关闭原生 Quick Look（无选中文件时静默不动）
            if press.key == .space, !press.modifiers.contains(.command),
               !press.modifiers.contains(.option), !press.modifiers.contains(.control) {
                requestQuickLook()
                return .handled
            }
            // 键盘上下移动选择（P8-C2）：Shift 扩展区间，普通键单选移动
            if press.key == .upArrow {
                selection.keyboardMove(-1, in: orderedIDs,
                                       extend: press.modifiers.contains(.shift))
                return .handled
            }
            if press.key == .downArrow {
                selection.keyboardMove(1, in: orderedIDs,
                                       extend: press.modifiers.contains(.shift))
                return .handled
            }
            return .ignored
        }
        // 自定义类型（旧路径） + 文件 URL（Finder/另一窗口本机栏） +
        // 文件承诺（远程条目：P8-F 起远程条目以 NSFilePromiseProvider 上拖动板，
        // 承诺条目本身不带自定义类型，落点由当前拖拽的来源信息解析）
        .onDrop(of: [UTType.termFlowRemoteEntry,
                     UTType.termFlowRemoteEntries,
                     UTType.filePromiseContentType,
                     UTType.fileURL], isTargeted: nil) { providers in
            handleRemoteDrop(providers)
                || handleActiveRemoteDrag()
                || handleIncomingFileURLs(providers)
        }
        // 框选只在图标视图启用（列表/详细信息行宽为整栏，不做框选）
        .modifier(RubberBandSelection(isEnabled: display.viewMode == .icon,
                                      orderedIDs: orderedIDs,
                                      selection: $selection,
                                      shouldStartOnBlank: { point in
                                          !frameStore.frames.values.contains { $0.contains(point) }
                                      }))
        .onPreferenceChange(FileCellFrameKey.self) { frameStore.frames = $0 }
        // 拖出锚点：真实 NSView，AppKit 拖动会话由它发起
        .background {
            GeometryReader { proxy in
                FileDragAnchor(
                    key: "local-\(sideKey)",
                    isRemote: false,
                    globalFrame: proxy.frame(in: .global),
                    frames: { frameStore.frames },
                    order: { displayedEntries.map(\.id) },
                    selected: { selection.selected },
                    buildItems: { ids, _ in
                        ids.compactMap { id in
                            guard let entry = browser.entries.first(where: { $0.id == id }) else { return nil }
                            return FileDragItem.local(url: entry.url, id: id)
                        }
                    },
                    selectOnly: { id in
                        var next = FileListSelection<String>()
                        next.click(id, in: displayedEntries.map(\.id), modifiers: [])
                        selection = next
                    },
                    onStatus: { text in showDragStatus(text) }
                )
            }
        }
        .overlay(alignment: .bottom) {
            if let dragStatus {
                Text(dragStatus)
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(TermFlowPalette.panelBackground.opacity(0.92))
            }
            if let status = browser.statusMessage {
                Text(status)
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.statusError)
                    .padding(8)
            }
        }
    }

    /// 分组标题条（P8-B 时间分组）
    private func groupHeader(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 9, weight: .semibold))
            .foregroundStyle(TermFlowPalette.textTertiary)
            .padding(.horizontal, 10)
            .padding(.top, 6)
            .padding(.bottom, 2)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(TermFlowPalette.panelSubBackground.opacity(0.6))
    }

    /// 图标视图的列定义：自适应宽度，窄栏也能放 2~3 列
    private var iconGridColumns: [GridItem] {
        [GridItem(.adaptive(minimum: 84))]
    }

    /// 列表 / 详细信息行（detail 模式追加修改时间列）
    private func row(_ entry: LocalEntry, detail: Bool) -> some View {
        let isSelected = selection.contains(entry.id)
        let icon = FileIconResolver.resolve(name: entry.name, isDirectory: entry.isDirectory)
        return interactions(
            HStack(spacing: 6) {
                Image(systemName: icon.symbol)
                    .font(.system(size: display.density.iconFontSize))
                    .foregroundStyle(icon.tint.color)
                    .frame(width: display.density.iconWidth)
                Text(entry.name)
                    .font(.system(size: display.density.nameFontSize))
                    .foregroundStyle(TermFlowPalette.textPrimary)
                    .lineLimit(1)
                Spacer(minLength: 0)
                if detail, display.columns.showsModified {
                    Text(FilePaneFormatting.modifiedLabel(entry.modificationDate))
                        .font(.system(size: display.density.metaFontSize, design: .monospaced))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                        .frame(width: 108, alignment: .trailing)
                }
                if display.columns.showsSize {
                    Text(entry.sizeLabel)
                        .font(.system(size: display.density.metaFontSize, design: .monospaced))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                        .frame(width: detail ? 62 : nil, alignment: .trailing)
                }
            }
            .padding(.horizontal, 10)
            .frame(height: display.density.rowHeight)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(isSelected ? TermFlowPalette.accent.opacity(0.16) : Color.clear)
            .contentShape(Rectangle())
            .fileCellFrame(id: entry.id),
            entry: entry,
            isSelected: isSelected
        )
    }

    /// 图标视图单元（P8-B）
    private func iconCell(_ entry: LocalEntry) -> some View {
        let isSelected = selection.contains(entry.id)
        let icon = FileIconResolver.resolve(name: entry.name, isDirectory: entry.isDirectory)
        return interactions(
            VStack(spacing: 3) {
                Image(systemName: icon.symbol)
                    .font(.system(size: display.density.gridIconSize, weight: .light))
                    .foregroundStyle(icon.tint.color)
                    .frame(height: 32)
                Text(entry.name)
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textPrimary)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                if !entry.isDirectory {
                    Text(entry.sizeLabel)
                        .font(.system(size: 8.5, design: .monospaced))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
            .padding(.horizontal, 4)
            .background(isSelected ? TermFlowPalette.accent.opacity(0.16) : Color.clear)
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .contentShape(RoundedRectangle(cornerRadius: 6))
            .fileCellFrame(id: entry.id),
            entry: entry,
            isSelected: isSelected
        )
    }

    /// 行/单元共用的交互语义：双击进入、单击选择、拖拽整批、右键菜单
    /// （列表与图标视图必须行为一致，避免两套手势各改各的）
    private func interactions<V: View>(_ base: V, entry: LocalEntry, isSelected: Bool) -> some View {
        base
            .onTapGesture(count: 2) {
                selection.clear()
                browser.enter(entry)
            }
            .onTapGesture {
                listFocused = true
                onFocus()
                selection.click(entry.id, in: orderedIDs, modifiers: currentClickModifiers)
            }
            .clickableCursor()
            // 拖出（P8-F）：不再用 SwiftUI .onDrag（一个 provider 只能拖出一项），
            // 改由 FileDragOutHub 起 AppKit 多条目拖动会话，见 entriesList 的锚点
            .contextMenu {
                if peerIsLocal {
                    if selection.count > 1, isSelected {
                        Button("复制 \(selection.count) 项到对侧") {
                            onCopyToPeer(selectedEntries.map(\.url))
                        }
                    } else {
                        Button("复制到对侧") { onCopyToPeer([entry.url]) }
                    }
                    Divider()
                }
                if allowsUpload {
                    if selection.count > 1, isSelected {
                        Button("上传选中 \(selection.count) 项到对侧服务器") {
                            onUploadToRemote(selectedEntries.map(\.url))
                        }
                    } else {
                        Button("上传到对侧服务器当前目录") { onUploadToRemote([entry.url]) }
                    }
                    Divider()
                }
                Button("显示简介") { onInspect() }
                Button("快速查看") { requestQuickLook(initial: entry) }
                Button("在 Finder 中显示") {
                    NSWorkspace.shared.activateFileViewerSelecting([entry.url])
                }
            }
            .help(entry.url.path)
    }

    /// Finder / 其他窗口的本地栏拖入文件 URL → **复制到本栏当前目录**。
    /// 旧实现按「对侧」落盘：跨窗口拖到本地栏时，文件会消失到对侧目录
    /// （对侧是远程时甚至被直接上传到服务器），这就是「本机文件拷不到另一个终端」。
    private func handleIncomingFileURLs(_ providers: [NSItemProvider]) -> Bool {
        let fileURLType = UTType.fileURL.identifier
        var accepted = false
        for provider in providers where provider.hasItemConformingToTypeIdentifier(fileURLType) {
            accepted = true
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                if let url {
                    DispatchQueue.main.async { onCopyHere([url]) }
                    return
                }
                // 原始 pasteboard item 上只有 file-url 数据时 loadObject 可能解不出来：
                // 退化为按 plist 数据解 URL，再退化为按路径字符串
                _ = provider.loadDataRepresentation(forTypeIdentifier: fileURLType) { data, _ in
                    if let data, let url = URL(dataRepresentation: data, relativeTo: nil) {
                        DispatchQueue.main.async { onCopyHere([url]) }
                        return
                    }
                    _ = provider.loadObject(ofClass: NSString.self) { object, _ in
                        guard let path = object as? String, !path.isEmpty else { return }
                        let url = URL(fileURLWithPath: path)
                        DispatchQueue.main.async { onCopyHere([url]) }
                    }
                }
            }
        }
        return accepted
    }

    /// 正在拖的是一批远程条目（例如从另一窗口的远程栏拖到本栏）：
    /// 承诺条目里没有自定义类型，来源信息由拖拽中枢在起拖时冻结，这里直接取用。
    private func handleActiveRemoteDrag() -> Bool {
        let entries = FileDragOutHub.shared.activeRemoteEntries
        guard !entries.isEmpty else { return false }
        onDownloadHere(entries.map {
            RemoteDragPayload(name: $0.name,
                              absolutePath: $0.absolutePath,
                              isDirectory: $0.isDirectory)
        })
        return true
    }

    /// 快速查看（P8-E）：目标序列取本栏展示列表（跳过目录，保持展示顺序）；
    /// 初始目标 = 右键行或选择顺序第一个文件（多选语义明确，不随机）
    private func requestQuickLook(initial entry: LocalEntry? = nil) {
        let files = QuickLookTargetList.plan(from: displayedEntries)
        guard !files.isEmpty else { return }
        let preferred = entry?.url.path ?? selectedEntries.first { !$0.isDirectory }?.url.path
        onQuickLook(files, QuickLookTargetList.initialIndex(in: files, preferredID: preferred))
    }

    /// 远程条目拖入 → 下载到本地当前目录（支持单条与批次两种自定义类型）
    private func handleRemoteDrop(_ providers: [NSItemProvider]) -> Bool {
        var accepted = false
        let singles = UTType.termFlowRemoteEntry.identifier
        let batches = UTType.termFlowRemoteEntries.identifier
        for provider in providers {
            let typeID: String
            if provider.hasItemConformingToTypeIdentifier(batches) {
                typeID = batches
            } else if provider.hasItemConformingToTypeIdentifier(singles) {
                typeID = singles
            } else {
                continue
            }
            accepted = true
            _ = provider.loadDataRepresentation(forTypeIdentifier: typeID) { data, _ in
                guard let data, let json = String(data: data, encoding: .utf8) else { return }
                let payloads = RemoteDragPayload.decodeBatch(json)
                guard !payloads.isEmpty else { return }
                DispatchQueue.main.async {
                    onDownloadHere(payloads)
                }
            }
        }
        return accepted
    }
}

// MARK: - 栏位占位（会话建立中 / 建立失败）

/// 远程来源尚未就绪时占位：仍保留下拉，用户可随时换一台或重试。
/// 不伪造目录内容，也不显示任何进度百分比。
private struct PaneSourcePlaceholder: View {
    let source: WorkspacePaneSource
    let candidates: [(source: WorkspacePaneSource, title: String)]
    let error: String?
    let onPickSource: (WorkspacePaneSource) -> Void
    let onRetry: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                PaneSourceMenu(source: source, candidates: candidates, onPick: onPickSource)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .frame(height: 36)
            .background(TermFlowPalette.panelSubBackground)

            Divider().overlay(TermFlowPalette.divider)

            VStack(spacing: 10) {
                Spacer()
                if let error {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.system(size: 24, weight: .light))
                        .foregroundStyle(TermFlowPalette.statusError)
                    Text(error)
                        .font(.system(size: 11))
                        .foregroundStyle(TermFlowPalette.textSecondary)
                        .multilineTextAlignment(.center)
                    Button("重试") { onRetry() }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                } else {
                    ProgressView().controlSize(.small)
                    Text("正在建立文件会话…")
                        .font(.system(size: 11))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                }
                Spacer()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(TermFlowPalette.panelBackground)
    }
}

// MARK: - 远程面板

private struct RemotePane: View {
    @ObservedObject var session: SFTPSession
    /// 本栏来源（下拉选中项）
    var source: WorkspacePaneSource
    /// 下拉候选：本机 + 全部 SSH 配置
    var candidates: [(source: WorkspacePaneSource, title: String)]
    /// 偏好持久化的栏位键（"left" / "right"，P8-B）
    var sideKey: String
    /// 所属工作区（P8-G）：拖出到 Finder 的远程条目按此归属入队
    var workspaceID: String = ""
    var workspaceLabel: String = ""
    /// 主操作文案：对侧是本机 →「下载到本机」；对侧是远程 →「发送到 xxx」
    var transferTitle: String
    var onPickSource: (WorkspacePaneSource) -> Void
    /// 传到对侧（本地目录或另一台服务器，由上层根据对侧来源决定）
    var onTransfer: ([RemoteEntry]) -> Void
    var onPreview: (RemoteEntry) -> Void
    var onChmod: (RemoteEntry) -> Void
    /// 交给「选择其他服务器」弹窗（跨主机，目标由用户指定）
    var onRelay: ([RemoteEntry]) -> Void
    var onUploadPanel: () -> Void
    var onNewFolder: () -> Void
    /// 选中项变化 → 上报属性信息给窗口检查器（P8-C3）
    var onSelectionInfo: ([FileInspectorInfo]) -> Void = { _ in }
    /// 本栏获得键盘/点击焦点（P8-C2/C3）
    var onFocus: () -> Void = {}
    /// 打开属性检查器（P8-C3）
    var onInspect: () -> Void = {}
    /// 原生 Quick Look 预览（P8-E）：目标序列 + 初始索引
    var onQuickLook: ([QuickLookTarget], Int) -> Void = { _, _ in }

    /// 单元格几何（P8-F 拖出命中判断）
    @State private var frameStore = FileCellFrameStore()
    /// 拖出结果提示（真实计数）
    @State private var dragStatus: String?

    /// 多选（Phase 6-B）
    @State private var selection = FileListSelection<String>()
    /// 本栏独立的显示偏好（P8-B）：搜索/排序/隐藏文件/时间分组 + 视图模式，持久化
    @State private var display = FilePaneSettings()
    /// 本栏独立导航历史（P8-C1）：放 Pane 而非会话，两栏同配置也互不影响
    @State private var history = FileNavigationHistory()
    @State private var pathEditing = false
    @FocusState private var listFocused: Bool
    /// 窄窗口工具栏收纳（TF-NETCATTY-01）
    @State private var paneWidth: CGFloat = 600
    @State private var searchFocusRequest = 0

    private var query: FilePaneQuery { display.query }

    private var displayedEntries: [RemoteEntry] {
        query.apply(to: session.entries,
                    name: { $0.name },
                    size: { $0.size },
                    modified: { $0.modificationDate },
                    isDirectory: { $0.isDirectory })
    }

    /// 展示段落：未分组时整栏一段（无标题）；分组时「文件夹 + 各时间组」
    private var displaySections: [(bucket: TimeGroupBucket?, title: String, items: [RemoteEntry])] {
        guard query.groupByTime else {
            return [(bucket: nil, title: "", items: displayedEntries)]
        }
        return TimeGroupBucket.sections(from: displayedEntries,
                                        now: Date(),
                                        modified: { $0.modificationDate },
                                        isDirectory: { $0.isDirectory })
    }

    private var orderedIDs: [String] { displayedEntries.map(\.id) }
    private var selectedEntries: [RemoteEntry] {
        selection.ordered(in: orderedIDs).compactMap { id in
            session.entries.first { $0.id == id }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            pathBar
            if selection.count > 1 { batchBar }
            Divider().overlay(TermFlowPalette.divider)
            if display.viewMode == .detail {
                FileColumnHeader(query: $display.query,
                                 columns: display.columns,
                                 density: display.density,
                                 showsPermissions: true)
            }
            entriesList
        }
        .background(TermFlowPalette.panelBackground)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { paneWidth = $0 }
        .onAppear {
            display = FilePaneSettings.load(side: sideKey)
            history.visit(session.currentPath)
        }
        .onChange(of: display) { _, value in value.save(side: sideKey) }
        // 导航历史只在成功列举后推进（SFTPSession 的 list 已是「成功才更新 currentPath」）
        .onChange(of: session.currentPath) { _, new in
            history.visit(new)
            selection.clear()
        }
        .onChange(of: orderedIDs) { _, new in selection.prune(to: new) }
        .onChange(of: selection) { _, _ in
            reportSelectionInfo()
            // 键盘选中/焦点移到文件夹时的意图预加载（防抖由数据层统一处理）
            if let id = selection.selected.first,
               let entry = session.entries.first(where: { $0.id == id }),
               entry.isDirectory {
                session.prefetchIntent(entry)
            }
        }
        .onChange(of: listFocused) { _, focused in
            if focused { onFocus() }
        }
        .onChange(of: session.phase) { _, new in
            if new == .closed {
                selection.clear()
                // 会话关闭：历史里的路径不可再信任，直接清空，恢复后从当前路径重建
                history.reset()
            }
        }
    }

    /// 选中项属性 → 窗口检查器（远程取内存 entries，无额外网络请求）
    private func reportSelectionInfo() {
        let host = "\(session.config.username)@\(session.config.host)"
        let infos = selectedEntries.compactMap { FileInspectorInfo.remote($0, host: host) }
        onSelectionInfo(infos)
    }

    /// 拖出结果提示：数字全部来自真实请求/完成/失败，6 秒后自动收起
    private func showDragStatus(_ text: String) {
        dragStatus = text
        Task {
            try? await Task.sleep(for: .seconds(6))
            if dragStatus == text { dragStatus = nil }
        }
    }

    private var batchBar: some View {
        HStack(spacing: 8) {
            Text("已选 \(selection.count) 项")
                .font(.system(size: 9.5, design: .monospaced))
                .foregroundStyle(TermFlowPalette.textSecondary)
            Spacer(minLength: 0)
            Button(transferTitle) { onTransfer(selectedEntries) }
                .buttonStyle(.borderless)
                .font(.system(size: 10))
            Button("属性") { onInspect() }
                .buttonStyle(.borderless)
                .font(.system(size: 10))
            Button("删除") { session.requestDeleteConfirmation(selectedEntries) }
                .buttonStyle(.borderless)
                .font(.system(size: 10))
                .foregroundStyle(TermFlowPalette.statusError)
            Button("取消选择") { selection.clear() }
                .buttonStyle(.borderless)
                .font(.system(size: 10))
        }
        .padding(.horizontal, 10)
        .frame(height: 24)
        .background(TermFlowPalette.accent.opacity(0.08))
    }

    private var pathBar: some View {
        let compact = FileToolbarLayout.isCompact(width: paneWidth)
        return HStack(spacing: 6) {
            PaneSourceMenu(source: source, candidates: candidates, onPick: onPickSource)
            // 导航历史（P8-C1）
            TermFlowIconButton(systemImage: "chevron.left", size: .compact, help: "后退") {
                if let target = history.backTarget() {
                    session.list(target)
                }
            }
            .disabled(!history.canGoBack)
            if !compact {
                TermFlowIconButton(systemImage: "chevron.right", size: .compact, help: "前进") {
                    if let target = history.forwardTarget() {
                        session.list(target)
                    }
                }
                .disabled(!history.canGoForward)
            }
            TermFlowIconButton(systemImage: "chevron.up", size: .compact, help: "上一级") {
                session.goUp()
            }
            if !compact {
                TermFlowIconButton(systemImage: "house", size: .compact, help: "主目录") {
                    session.list(".")
                }
                TermFlowIconButton(systemImage: "arrow.clockwise", size: .compact, help: "刷新") {
                    session.refresh()
                }
            }

            // 路径区：面包屑 ⇄ 手动输入（P8-C1）；远程失败由会话报错且不污染历史
            if pathEditing {
                FilePathInputView(
                    initialPath: session.currentPath,
                    validate: { input in
                        input.hasPrefix("/") ? nil : "远程路径须以 / 开头"
                    },
                    onSubmit: { input in
                        pathEditing = false
                        session.list(input)
                    },
                    onCancel: { pathEditing = false }
                )
            } else {
                FileBreadcrumbView(path: session.currentPath) { target in
                    session.list(target)
                }
                TermFlowIconButton(systemImage: "pencil.line", size: .compact, help: "输入路径") {
                    pathEditing = true
                }
            }
            if session.listing {
                ProgressView().controlSize(.small)
            }
            if session.isShowingStaleDirectory {
                Text("缓存")
                    .font(.system(size: 9))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                    .help("当前先显示缓存内容，正在后台刷新远端目录")
            }

            FilePaneQueryControls(query: $display.query,
                                  viewMode: $display.viewMode,
                                  columns: $display.columns,
                                  density: $display.density,
                                  matchCount: displayedEntries.count,
                                  totalCount: session.entries.count,
                                  compact: compact,
                                  focusRequest: searchFocusRequest)

            Menu {
                Button("上传文件/目录…") { onUploadPanel() }
                Button("新建文件夹…") { onNewFolder() }
                if compact {
                    Divider()
                    Menu("排序") {
                        ForEach(FileSortKey.allCases, id: \.self) { key in
                            Button {
                                if display.query.sortKey == key {
                                    display.query.ascending.toggle()
                                } else {
                                    display.query.sortKey = key
                                    display.query.ascending = true
                                }
                            } label: {
                                if display.query.sortKey == key {
                                    Label("\(key.label)（\(display.query.ascending ? "升序" : "降序")）",
                                          systemImage: display.query.ascending ? "chevron.up" : "chevron.down")
                                } else {
                                    Label(key.label, systemImage: key.icon)
                                }
                            }
                        }
                    }
                    Menu("显示") {
                        Section("视图") {
                            ForEach(PaneViewMode.allCases, id: \.self) { mode in
                                Button(mode.label) { display.viewMode = mode }
                            }
                        }
                        Section {
                            Button(display.query.showsHidden ? "✓ 显示隐藏文件" : "显示隐藏文件") {
                                display.query.showsHidden.toggle()
                            }
                            Button(display.query.groupByTime ? "✓ 按修改时间分组" : "按修改时间分组") {
                                display.query.groupByTime.toggle()
                            }
                        }
                        Section("列（详细模式）") {
                            Button(display.columns.showsSize ? "✓ 大小" : "大小") {
                                display.columns.showsSize.toggle()
                            }
                            Button(display.columns.showsModified ? "✓ 修改时间" : "修改时间") {
                                display.columns.showsModified.toggle()
                            }
                            Button(display.columns.showsPermissions ? "✓ 权限" : "权限") {
                                display.columns.showsPermissions.toggle()
                            }
                        }
                    }
                    Button("切换为\(display.density.opposite.label)列表") {
                        display.density = display.density.opposite
                    }
                    Divider()
                    Button("前进") {
                        if let target = history.forwardTarget() { session.list(target) }
                    }
                    .disabled(!history.canGoForward)
                    Button("主目录") { session.list(".") }
                    Button("刷新") { session.refresh() }
                } else {
                    Divider()
                    Button("刷新") { session.refresh() }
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
                } else if displayedEntries.isEmpty {
                    Text("无匹配项")
                        .font(.system(size: 10))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                        .padding(12)
                }
                ForEach(Array(displaySections.enumerated()), id: \.offset) { _, section in
                    if !section.title.isEmpty {
                        groupHeader(section.title)
                    }
                    if display.viewMode == .icon {
                        LazyVGrid(columns: iconGridColumns, alignment: .leading, spacing: 4) {
                            ForEach(section.items) { iconCell($0) }
                        }
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                    } else {
                        ForEach(section.items) { row($0, detail: display.viewMode == .detail) }
                    }
                }
            }
            .padding(.vertical, 4)
        }
        .focusable()
        .focused($listFocused)
        .onKeyPress { press in
            if press.modifiers.contains(.command), press.key == KeyEquivalent("f") {
                searchFocusRequest += 1
                return .handled
            }
            if press.modifiers.contains(.command), press.key == KeyEquivalent("a") {
                selection.selectAll(orderedIDs)
                return .handled
            }
            if press.key == .escape {
                selection.clear()
                return .handled
            }
            // Space（P8-E）：打开/关闭原生 Quick Look（无选中文件时静默不动）
            if press.key == .space, !press.modifiers.contains(.command),
               !press.modifiers.contains(.option), !press.modifiers.contains(.control) {
                requestQuickLook()
                return .handled
            }
            // 键盘上下移动选择（P8-C2）
            if press.key == .upArrow {
                selection.keyboardMove(-1, in: orderedIDs,
                                       extend: press.modifiers.contains(.shift))
                return .handled
            }
            if press.key == .downArrow {
                selection.keyboardMove(1, in: orderedIDs,
                                       extend: press.modifiers.contains(.shift))
                return .handled
            }
            if press.key == .delete {
                let targets = selectedEntries
                if !targets.isEmpty {
                    session.requestDeleteConfirmation(targets)
                    return .handled
                }
            }
            return .ignored
        }
        .onDrop(of: [.fileURL], isTargeted: nil) { providers in
            handleLocalDrop(providers)
        }
        // 框选只在图标视图启用
        .modifier(RubberBandSelection(isEnabled: display.viewMode == .icon,
                                      orderedIDs: orderedIDs,
                                      selection: $selection,
                                      shouldStartOnBlank: { point in
                                          !frameStore.frames.values.contains { $0.contains(point) }
                                      }))
        .onPreferenceChange(FileCellFrameKey.self) { frameStore.frames = $0 }
        .background {
            GeometryReader { proxy in
                FileDragAnchor(
                    key: "remote-\(sideKey)",
                    isRemote: true,
                    globalFrame: proxy.frame(in: .global),
                    frames: { frameStore.frames },
                    order: { displayedEntries.map(\.id) },
                    selected: { selection.selected },
                    buildItems: { ids, batch in
                        // 拖动开始时冻结来源：会话对象、远端路径、大小/时间都在此刻取定；
                        // 之后切目录或换连接不会改变这批交付的来源
                        ids.compactMap { id in
                            guard let entry = session.entries.first(where: { $0.id == id }) else { return nil }
                            return RemoteDragProvider.make(
                                entry: entry,
                                session: session,
                                batch: batch,
                                origin: TransferOrigin.workspace(workspaceID,
                                                                 label: workspaceLabel,
                                                                 pane: sideKey,
                                                                 protocolKind: .sftp))
                        }
                    },
                    selectOnly: { id in
                        var next = FileListSelection<String>()
                        next.click(id, in: displayedEntries.map(\.id), modifiers: [])
                        selection = next
                    },
                    onStatus: { text in showDragStatus(text) }
                )
            }
        }
        .overlay(alignment: .bottom) {
            if let dragStatus {
                Text(dragStatus)
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(TermFlowPalette.panelBackground.opacity(0.92))
            }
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

    /// 分组标题条（P8-B 时间分组）
    private func groupHeader(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 9, weight: .semibold))
            .foregroundStyle(TermFlowPalette.textTertiary)
            .padding(.horizontal, 10)
            .padding(.top, 6)
            .padding(.bottom, 2)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(TermFlowPalette.panelSubBackground.opacity(0.6))
    }

    /// 图标视图的列定义：自适应宽度，窄栏也能放 2~3 列
    private var iconGridColumns: [GridItem] {
        [GridItem(.adaptive(minimum: 84))]
    }

    /// 列表 / 详细信息行（detail 模式追加修改时间列）
    private func row(_ entry: RemoteEntry, detail: Bool) -> some View {
        let isSelected = selection.contains(entry.id)
        let icon = FileIconResolver.resolve(name: entry.name,
                                           isDirectory: entry.isDirectory,
                                           isSymlink: entry.isSymlink)
        return interactions(
            HStack(spacing: 6) {
                Image(systemName: icon.symbol)
                    .font(.system(size: display.density.iconFontSize))
                    .foregroundStyle(icon.tint.color)
                    .frame(width: display.density.iconWidth)
                Text(entry.name)
                    .font(.system(size: display.density.nameFontSize))
                    .foregroundStyle(TermFlowPalette.textPrimary)
                    .lineLimit(1)
                Spacer(minLength: 0)
                if display.columns.showsPermissions {
                    Text(entry.permissionLabel)
                        .font(.system(size: display.density.metaFontSize, design: .monospaced))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                        .frame(width: 64, alignment: .trailing)
                }
                if detail, display.columns.showsModified {
                    Text(FilePaneFormatting.modifiedLabel(entry.modificationDate))
                        .font(.system(size: display.density.metaFontSize, design: .monospaced))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                        .frame(width: 108, alignment: .trailing)
                }
                if display.columns.showsSize {
                    Text(entry.sizeLabel)
                        .font(.system(size: display.density.metaFontSize, design: .monospaced))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                        .frame(width: 62, alignment: .trailing)
                }
            }
            .padding(.horizontal, 10)
            .frame(height: display.density.rowHeight)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(isSelected ? TermFlowPalette.accent.opacity(0.16) : Color.clear)
            .contentShape(Rectangle())
            .fileCellFrame(id: entry.id),
            entry: entry,
            isSelected: isSelected
        )
    }

    /// 图标视图单元（P8-B）
    private func iconCell(_ entry: RemoteEntry) -> some View {
        let isSelected = selection.contains(entry.id)
        let icon = FileIconResolver.resolve(name: entry.name,
                                           isDirectory: entry.isDirectory,
                                           isSymlink: entry.isSymlink)
        return interactions(
            VStack(spacing: 3) {
                Image(systemName: icon.symbol)
                    .font(.system(size: display.density.gridIconSize, weight: .light))
                    .foregroundStyle(icon.tint.color)
                    .frame(height: 32)
                Text(entry.name)
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textPrimary)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                if !entry.isDirectory {
                    Text(entry.sizeLabel)
                        .font(.system(size: 8.5, design: .monospaced))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
            .padding(.horizontal, 4)
            .background(isSelected ? TermFlowPalette.accent.opacity(0.16) : Color.clear)
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .contentShape(RoundedRectangle(cornerRadius: 6))
            .fileCellFrame(id: entry.id),
            entry: entry,
            isSelected: isSelected
        )
    }

    /// 行/单元共用的交互语义：双击进入/预览、单击选择、拖拽整批、右键菜单
    private func interactions<V: View>(_ base: V, entry: RemoteEntry, isSelected: Bool) -> some View {
        base
            .onTapGesture(count: 2) {
                if entry.isDirectory {
                    selection.clear()
                    session.enter(entry)
                } else {
                    onPreview(entry)
                }
            }
            .onTapGesture {
                listFocused = true
                onFocus()
                selection.click(entry.id, in: orderedIDs, modifiers: currentClickModifiers)
            }
            .clickableCursor()
            .onHover { hovering in
                if hovering, entry.isDirectory { session.prefetchIntent(entry) }
            }
            // 拖出（P8-F）：每个选中项一个 pasteboard item，由 FileDragOutHub 统一起会话
            .contextMenu {
                if selection.count > 1, isSelected {
                    Button("\(transferTitle)（\(selection.count) 项）") { onTransfer(selectedEntries) }
                    Button("发送到其他服务器…") { onRelay(selectedEntries) }
                    Divider()
                    Button("删除选中 \(selection.count) 项…", role: .destructive) {
                        session.requestDeleteConfirmation(selectedEntries)
                    }
                } else {
                    Button(transferTitle) { onTransfer([entry]) }
                    if !entry.isDirectory {
                        Button("快速查看") { requestQuickLook(initial: entry) }
                        Button("预览") { onPreview(entry) }
                    }
                    Divider()
                    Button("发送到其他服务器…") { onRelay([entry]) }
                    Divider()
                    Button("显示简介") { onInspect() }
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
            }
            .help("\(entry.absolutePath)\(entry.isDirectory ? "" : " · \(entry.sizeLabel)")")
    }

    /// 快速查看（P8-E）：目标序列取本栏展示列表（跳过目录），
    /// 初始目标 = 右键行或选择顺序第一个文件；连接身份用于缓存隔离
    private func requestQuickLook(initial entry: RemoteEntry? = nil) {
        let files = QuickLookTargetList.plan(from: displayedEntries, connectionID: session.config.id)
        guard !files.isEmpty else { return }
        let preferred = entry?.absolutePath ?? selectedEntries.first { !$0.isDirectory }?.absolutePath
        onQuickLook(files, QuickLookTargetList.initialIndex(in: files, preferredID: preferred))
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
                        session.uploadFolderSmart(local: url,
                                                   origin: TransferOrigin.workspace(workspaceID,
                                                                                    label: workspaceLabel,
                                                                                    pane: sideKey,
                                                                                    protocolKind: .sftp))
                    } else {
                        session.upload(local: url)
                    }
                }
            }
        }
        return accepted
    }
}

/// 当前点击的修饰键（SwiftUI 的 onTapGesture 不提供，只能读当前事件）
@MainActor
private var currentClickModifiers: FileListClickModifiers {
    let flags = NSApp.currentEvent?.modifierFlags ?? []
    var result: FileListClickModifiers = []
    if flags.contains(.command) { result.insert(.command) }
    if flags.contains(.shift) { result.insert(.shift) }
    return result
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
                    .buttonStyle(.borderless)
                    .controlSize(.small)
                    .tint(TermFlowPalette.accent)
                    .frame(width: 44)
                    .clickableCursor()
                    .help("断点续传：从已传输位置继续")
            } else {
                Color.clear.frame(width: 44)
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

    @StateObject private var editor: RemoteEditorSession
    @State private var image: NSImage?
    @State private var isLoading = true
    @State private var isEditing = false
    @State private var discardConfirm = false

    init(session: SFTPSession, entry: RemoteEntry) {
        self.session = session
        self.entry = entry
        _editor = StateObject(wrappedValue: RemoteEditorSession(session: session,
                                                                remotePath: entry.absolutePath,
                                                                fileName: entry.name))
    }

    private var canEdit: Bool {
        switch editor.phase {
        case .editing, .conflict, .saved: return true
        default: return false
        }
    }

    /// 状态栏文案与配色集中在这里，避免把大段条件塞进 ViewBuilder
    private var statusLine: (text: String, color: Color)? {
        if let message = editor.statusMessage {
            return (message, TermFlowPalette.textTertiary)
        }
        switch editor.phase {
        case .readOnly(let reason): return (reason, TermFlowPalette.textTertiary)
        case .failed(let message): return (message, TermFlowPalette.statusError)
        case .conflict(let message): return (message, TermFlowPalette.statusWarn)
        case .saved: return ("已保存", TermFlowPalette.textTertiary)
        default: return nil
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().overlay(TermFlowPalette.divider)
            content
            Divider().overlay(TermFlowPalette.divider)
            footer
        }
        .frame(width: 780, height: 560)
        .background(TermFlowPalette.panelBackground)
        .task { await load() }
        .interactiveDismissDisabled(editor.hasUnsavedChanges)
        .alert("放弃未保存的修改？", isPresented: $discardConfirm) {
            Button("放弃并关闭", role: .destructive) { dismiss() }
            Button("继续编辑", role: .cancel) {}
        } message: {
            Text("当前内容尚未保存到远端。")
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: headerIcon)
                .foregroundStyle(TermFlowPalette.accent)
            Text(entry.name)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(TermFlowPalette.textPrimary)
            Text(entry.sizeLabel)
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(TermFlowPalette.textTertiary)
            if editor.hasUnsavedChanges {
                Text("未保存")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(TermFlowPalette.statusWarn)
            }
            Spacer()
            if canEdit {
                Text(editor.encoding.displayName)
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                Text(editor.lineEnding.displayName)
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundStyle(TermFlowPalette.textTertiary)
            }
            headerActions
            Button("关闭") { requestClose() }
                .keyboardShortcut(.escape, modifiers: [])
        }
        .padding(.horizontal, 14)
        .frame(height: 40)
        .background(TermFlowPalette.panelSubBackground)
    }

    private var headerIcon: String {
        if image != nil { return "photo" }
        return isEditing ? "square.and.pencil" : "doc.text"
    }

    @ViewBuilder
    private var headerActions: some View {
        if canEdit {
            if isEditing {
                Button("只读") {
                    if editor.hasUnsavedChanges { discardConfirm = true } else { isEditing = false }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            } else {
                Button("编辑") { isEditing = true }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        }
    }

    @ViewBuilder
    private var content: some View {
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
        } else if isEditing {
            TextEditor(text: $editor.text)
                .font(.system(size: 11, design: .monospaced))
                .scrollContentBackground(.hidden)
                .background(TermFlowPalette.panelBackground)
                .padding(8)
        } else {
            ScrollView {
                Text(editor.text)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(TermFlowPalette.textPrimary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
            }
        }
    }

    private var footer: some View {
        HStack(spacing: 8) {
            if let statusLine {
                Text(statusLine.text)
                    .font(.system(size: 9.5))
                    .foregroundStyle(statusLine.color)
                    .lineLimit(2)
            }
            Spacer()
            footerActions
        }
        .padding(.horizontal, 14)
        .frame(height: 40)
        .background(TermFlowPalette.panelSubBackground)
    }

    @ViewBuilder
    private var footerActions: some View {
        if isEditing {
            if case .conflict = editor.phase {
                Button("重新加载远端") { Task { await editor.discardChanges() } }
                    .controlSize(.small)
                Button("用我的版本覆盖") { Task { await editor.overwriteResolvingConflict() } }
                    .controlSize(.small)
                    .buttonStyle(.borderedProminent)
            } else {
                Button("保存") { Task { await editor.save() } }
                    .controlSize(.small)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut("s", modifiers: .command)
            }
        }
    }

    private func requestClose() {
        if editor.hasUnsavedChanges {
            discardConfirm = true
        } else {
            dismiss()
        }
    }

    private func load() async {
        guard isLoading else { return }
        let ext = entry.name.lowercased().split(separator: ".").last.map(String.init) ?? ""
        let imageExtensions = ["png", "jpg", "jpeg", "gif", "webp", "bmp", "heic", "tiff"]
        if imageExtensions.contains(ext),
           let data = await session.readFilePreview(entry, maxBytes: 8 * 1024 * 1024),
           let img = NSImage(data: data) {
            image = img
            isLoading = false
            return
        }
        await editor.loadIfNeeded()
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
                        .buttonStyle(.borderless)
                        .controlSize(.small)
                        .font(.system(size: 10, design: .monospaced))
                        .clickableCursor()
                }
            }
            HStack {
                Spacer()
                Button("取消") { dismiss() }
                    .buttonStyle(TermFlowPageButtonStyle(kind: .standard))
                    .controlSize(.regular)
                TermFlowPrimaryButton("应用") {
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
    /// 单条载荷（保留旧行为：注册 com.termflow.remote-entry）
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

    /// 批次载荷（Phase 6-B）：多选拖动时整批带走
    func itemProvider(for batch: [RemoteDragPayload]) -> NSItemProvider {
        guard batch.count > 1 else { return itemProvider }
        let provider = NSItemProvider()
        let data = (try? JSONEncoder().encode(batch)) ?? Data()
        provider.registerDataRepresentation(
            forTypeIdentifier: UTType.termFlowRemoteEntries.identifier,
            visibility: .all
        ) { completion in
            completion(data, nil)
            return nil
        }
        return provider
    }
}
// MARK: - 跨主机传输目标选择（TF-FMTS Phase G）
//
// 远端 A → 远端 B 走本地中继：源文件按 32KB 分块读入、立即写入目标临时文件，
// 不把整文件读进内存；目标端完成后原子替换。

private struct RemoteRelaySheet: View {
    /// 待发送批次（为空表示仅选择服务器：双远程模式的左栏绑定用）
    let entries: [RemoteEntry]
    let candidates: [SessionConfig]
    var onCancel: () -> Void
    var onPick: (SessionConfig) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var query = ""

    private var filtered: [SessionConfig] {
        let keyword = query.trimmingCharacters(in: .whitespaces)
        guard !keyword.isEmpty else { return candidates }
        return candidates.filter {
            $0.displayName.localizedCaseInsensitiveContains(keyword)
                || $0.host.localizedCaseInsensitiveContains(keyword)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "arrow.left.arrow.right")
                    .font(.system(size: 12))
                    .foregroundStyle(TermFlowPalette.accent)
                Text(entries.isEmpty ? "选择服务器" : "发送到其他服务器")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(TermFlowPalette.textPrimary)
                Spacer()
                TermFlowIconButton(systemImage: "xmark", size: .compact, help: "取消") {
                    onCancel()
                    dismiss()
                }
            }
            .padding(.horizontal, 14)
            .frame(height: 40)

            Text(entries.isEmpty
                 ? "选择后作为左栏浏览的服务器（两栏会话互相独立）"
                 : "\(entries.count == 1 ? entries[0].name : "\(entries.count) 个条目") → 目标服务器当前目录（经本地中继，不落盘整文件）")
                .font(.system(size: 10))
                .foregroundStyle(TermFlowPalette.textTertiary)
                .padding(.horizontal, 14)
                .padding(.bottom, 8)

            TextField("搜索服务器", text: $query)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 11))
                .padding(.horizontal, 14)
                .padding(.bottom, 8)

            Divider().overlay(TermFlowPalette.divider)

            if filtered.isEmpty {
                Text(candidates.isEmpty ? "没有其他可用的 SSH 服务器" : "无匹配项")
                    .font(.system(size: 11))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                    .frame(maxWidth: .infinity, minHeight: 120)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(filtered) { config in
                            Button {
                                onPick(config)
                                dismiss()
                            } label: {
                                HStack(spacing: 8) {
                                    Image(systemName: "server.rack")
                                        .font(.system(size: 11))
                                        .foregroundStyle(TermFlowPalette.textSecondary)
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(config.displayName)
                                            .font(.system(size: 11))
                                            .foregroundStyle(TermFlowPalette.textPrimary)
                                        Text("\(config.username)@\(config.host):\(config.port)")
                                            .font(.system(size: 9, design: .monospaced))
                                            .foregroundStyle(TermFlowPalette.textTertiary)
                                    }
                                    Spacer()
                                }
                                .padding(.horizontal, 14)
                                .frame(height: 40)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .clickableCursor()
                        }
                    }
                }
                .frame(maxHeight: 260)
            }
        }
        .frame(width: 380)
        .background(TermFlowPalette.panelBackground)
    }
}

// MARK: - 原生窗口标题（SFTP 浏览器）

/// 通过 AppKit 原生机制显示窗口标题：设置 `NSWindow.title` + `titleVisibility = .visible`，
/// 不往内容区放任何 Text，也不改动标题栏高度/红绿灯位置。
/// 主窗融合逻辑在窗口 becoming key 时会统一把标题隐藏，所以这里跟随重新应用。
private struct WindowNativeTitle: NSViewRepresentable {
    let title: String

    func makeNSView(context: Context) -> WindowNativeTitleView {
        let view = WindowNativeTitleView()
        view.title = title
        return view
    }

    func updateNSView(_ nsView: WindowNativeTitleView, context: Context) {
        nsView.title = title
        nsView.applyTitle()
    }
}

final class WindowNativeTitleView: NSView {
    var title = ""
    private var keyObserver: NSObjectProtocol?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let keyObserver {
            NotificationCenter.default.removeObserver(keyObserver)
            self.keyObserver = nil
        }
        guard let window else { return }
        applyTitle()
        // SwiftUI/AppDelegate 的标题栏形态可能在上屏后才应用，延迟再兜底几次
        for delay in [0.05, 0.3, 0.8] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                Task { @MainActor in self?.applyTitle() }
            }
        }
        keyObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeKeyNotification,
            object: window,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.applyTitle() }
        }
    }

    func applyTitle() {
        guard let window else { return }
        window.title = title
        // 标准不透明标题栏：标题独占标题栏区域（不悬浮、不与内容重叠）
        window.titleVisibility = .visible
        window.titlebarAppearsTransparent = false
        window.titlebarSeparatorStyle = .line
        window.styleMask.insert(.titled)
        if window.styleMask.contains(.fullSizeContentView) {
            window.styleMask.remove(.fullSizeContentView)
        }
    }
}
