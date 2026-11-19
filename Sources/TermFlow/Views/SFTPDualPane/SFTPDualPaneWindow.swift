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
    @StateObject private var local = LocalBrowser()
    /// 本地↔本地模式的右栏（独立浏览位置与选择，不与左栏共享）
    @StateObject private var localPeer = LocalBrowser()

    @State private var layout: PaneLayout = .localRemote
    /// 底部传输区：高度与收起状态（跨栏共用一份，窗口内唯一）
    @State private var transferPanel = TransferPanelLayout()
    /// 双远程模式的左栏会话（第二台服务器）。与主会话各自独立，互不复用状态。
    @State private var secondarySession: SFTPSession?
    @State private var secondaryPickerPresented = false
    @State private var secondaryError: String?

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
            header
            // 上方：双栏（各栏独立导航 / 选择 / 搜索 / 排序）
            HSplitView {
                leftPane
                    .frame(minWidth: 300, idealWidth: layout == .localLocal ? 470 : 340)
                rightPane
                    .frame(minWidth: 340, idealWidth: 560)
            }
            .frame(maxHeight: .infinity)

            // 下方：统一传输列表（可拖动调高、可收起；数据来自 TransferManager）
            WorkspaceTransferPanel(layout: $transferPanel)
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
        // 双远程：选择左栏服务器
        .sheet(isPresented: $secondaryPickerPresented) {
            RemoteRelaySheet(
                entries: [],
                candidates: relayTargets,
                onCancel: { secondaryPickerPresented = false },
                onPick: { config in
                    secondaryPickerPresented = false
                    loadSecondary(configID: config.id)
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
        // D-5：双远程左栏会话的引用随窗口一起归还（否则关窗后它会成为无主会话）
        .onDisappear {
            if let id = secondarySession?.config.id {
                appState.releaseFileWindow(id)
            }
        }
    }

    // MARK: 双栏组合（P8-A）

    /// 左栏：本地↔远程 / 本地↔本地 → 本地；远程↔本地 / 远程 A↔B → 远程
    @ViewBuilder
    private var leftPane: some View {
        switch layout {
        case .localRemote:
            localPane(browser: local, uploadTarget: session)
        case .remoteLocal, .remoteRemote:
            if layout == .remoteRemote {
                secondaryPane
            } else {
                remotePane(for: session, label: "远程", peerLabel: nil, onSendToPeer: nil)
            }
        case .localLocal:
            // 双本地：左栏只做浏览/整理，不提供「上传到远程」
            localPane(browser: local, uploadTarget: nil)
        }
    }

    /// 右栏与其左栏严格对称：每个分支都使用不同的会话/浏览器实例，状态不共享
    @ViewBuilder
    private var rightPane: some View {
        switch layout {
        case .localRemote:
            remotePane(for: session, label: "远程", peerLabel: nil, onSendToPeer: nil)
        case .remoteLocal:
            // 远程在左，本地在右：本地面板上传仍指向左侧远程会话
            localPane(browser: local, uploadTarget: session)
        case .remoteRemote:
            remotePane(for: session,
                       label: "远程 B",
                       peerLabel: secondarySession.map { "远程 A（\($0.config.displayName)）" },
                       onSendToPeer: { entries in sendToPeer(entries) })
        case .localLocal:
            localPane(browser: localPeer, uploadTarget: nil)
        }
    }

    private func localPane(browser: LocalBrowser, uploadTarget: SFTPSession?) -> some View {
        LocalPane(
            browser: browser,
            allowsUpload: uploadTarget != nil,
            onUploadToRemote: { urls in
                guard let target = uploadTarget else { return }
                requestUpload(urls, to: target)
            },
            onDownloadHere: { payloads in downloadHere(payloads) }
        )
    }

    private func remotePane(for target: SFTPSession,
                            label: String,
                            peerLabel: String?,
                            onSendToPeer: (([RemoteEntry]) -> Void)?) -> some View {
        RemotePane(
            session: target,
            label: label,
            peerLabel: peerLabel,
            onDownload: { entries in requestDownload(entries, from: target) },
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
            onSendToPeer: onSendToPeer,
            onUploadPanel: { pickFilesForUpload(to: target) },
            onNewFolder: {
                newFolderName = ""
                newFolderTarget = target
                newFolderPresented = true
            }
        )
    }

    // MARK: 顶栏

    private var header: some View {
        HStack(spacing: 8) {
            // 红绿灯让位区（同主窗口工具条：系统按钮浮于其上，宽度容纳三键 + 边距）
            Color.clear.frame(width: 84)
            Image(systemName: "arrow.left.arrow.right.square")
                .font(.system(size: 13))
                .foregroundStyle(TermFlowPalette.accent)
            Text("文件工作区")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(TermFlowPalette.textPrimary)
            Text("\(session.config.displayName) · \(session.config.username)@\(session.config.host)")
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(TermFlowPalette.textSecondary)
                .lineLimit(1)

            Spacer()

            // 栏位布局：本地↔远程 / 远程↔本地 / 远程 A↔B / 本地↔本地（P8-A）
            TermFlowSegmentedPicker(
                items: PaneLayout.allCases,
                selection: $layout,
                title: { $0.title },
                icon: { $0.icon },
                compact: true,
                glass: false
            )
            .fixedSize()

            if layout.needsSecondaryRemote {
                TermFlowIconButton(systemImage: "server.rack",
                                   size: .compact,
                                   help: secondarySession == nil ? "选择左栏服务器" : "更换左栏服务器") {
                    secondaryPickerPresented = true
                }
            }

            Text("智能上传：≥15 文件自动压缩 / 并发择优")
                .font(.system(size: 9))
                .foregroundStyle(TermFlowPalette.textTertiary)

            TermFlowIconButton(systemImage: "arrow.clockwise", size: .toolbar, help: "刷新远端目录") {
                session.refresh()
                secondarySession?.refresh()
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 44)
        .background(TermFlowPalette.panelSubBackground)
        .overlay(alignment: .bottom) { Rectangle().fill(TermFlowPalette.divider).frame(height: 1) }
    }

    // MARK: 冲突策略

    enum ConflictBatch {
        /// 上传冲突：`session` 为目标的远程会话（双远程模式下可能来自任一栏）
        case upload(urls: [URL], names: [String], existing: Set<String>, session: SFTPSession)
        /// 下载冲突：`session` 为该批条目的来源会话
        case download(entries: [RemoteEntry], names: [String], existing: Set<String>, session: SFTPSession)
        /// 跨主机冲突：`peer` 为目标会话，`source` 为来源会话
        case relay(entries: [RemoteEntry], names: [String], existing: Set<String>,
                   source: SFTPSession, peer: SFTPSession)

        var names: [String] {
            switch self {
            case .upload(_, let names, _, _): return names
            case .download(_, let names, _, _): return names
            case .relay(_, let names, _, _, _): return names
            }
        }

        var existing: Set<String> {
            switch self {
            case .upload(_, _, let existing, _): return existing
            case .download(_, _, let existing, _): return existing
            case .relay(_, _, let existing, _, _): return existing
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
                    target.uploadFolderSmart(local: url)
                } else {
                    // D-7：重命名对目录与文件一致 —— 目标根目录改名，子项按新根递归
                    Task {
                        await TransferManager.shared.enqueueUpload(local: url,
                                                                  to: target.currentPath,
                                                                  remoteName: name == url.lastPathComponent ? nil : name,
                                                                  session: target)
                    }
                }
            }
        case .download(let entries, _, _, let source):
            for (entry, action) in zip(entries, plan.actions) {
                guard case .transfer(let name) = action else { continue }
                Task {
                    await TransferManager.shared.enqueueDownload(
                        entry: entry,
                        to: local.currentURL,
                        localName: name == entry.name ? nil : name,
                        session: source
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
                    targetNames: queued.map(\.1)
                )
            }
        }
    }

    // MARK: 双远程（Phase 6-A）

    /// 左栏：未选服务器时给出空态入口；已选则为第二个独立的远程面板。
    /// 两栏各自持有 SFTPSession —— 目录、条目、连接相位、传输镜像都不共享。
    @ViewBuilder
    private var secondaryPane: some View {
        if let secondarySession {
            RemotePane(
                session: secondarySession,
                label: "远程 A",
                peerLabel: "远程 B（\(session.config.displayName)）",
                onDownload: { entries in requestDownload(entries, from: secondarySession) },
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
                onSendToPeer: { entries in sendToPeer(entries) },
                onUploadPanel: { pickFilesForUpload(to: secondarySession) },
                onNewFolder: {
                    newFolderName = ""
                    newFolderTarget = secondarySession
                    newFolderPresented = true
                }
            )
        } else {
            VStack(spacing: 10) {
                Image(systemName: "server.rack")
                    .font(.system(size: 26, weight: .light))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                Text("双远程模式")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                Text("选择第二台服务器，左右两栏可各自浏览并互传文件")
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                if let secondaryError {
                    Text(secondaryError)
                        .font(.system(size: 10))
                        .foregroundStyle(TermFlowPalette.statusError)
                        .multilineTextAlignment(.center)
                }
                Button("选择服务器…") { secondaryPickerPresented = true }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(TermFlowPalette.panelBackground)
        }
    }

    /// 可作跨主机目标 / 左栏会话的服务器：SSH 且不是当前主会话
    private var relayTargets: [SessionConfig] {
        appState.store.sessions.filter {
            $0.proto == .ssh && $0.id != session.config.id
        }
    }

    /// 建立第二会话：复用 AppState 的会话工厂（凭据解析、跳板计划、主机密钥策略一致）。
    /// 失败不清空已有会话，只提示，避免误伤正在传输的一侧。
    private func loadSecondary(configID: UUID) {
        secondaryError = nil
        Task {
            guard let created = await appState.windowFiles(for: configID) else {
                secondaryError = "无法建立会话：配置不存在或缺少可用凭据"
                return
            }
            // D-5：更换左栏服务器时，旧会话的引用要释放，否则它会一直常驻
            if let previous = secondarySession?.config.id, previous != configID {
                appState.releaseFileWindow(previous)
            }
            appState.retainFileWindow(configID)
            secondarySession = created
        }
    }

    /// 对侧直发：双远程模式下 A↔B 直接入队，不弹服务器选择。
    /// 目标同名冲突仍走统一四策略（覆盖/跳过/重命名/取消），不静默覆盖。
    private func sendToPeer(_ entries: [RemoteEntry]) {
        guard !entries.isEmpty, let peer = peerSession(for: entries) else { return }
        let source = sourceSession(for: entries)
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
                                                               targetDir: targetDir)
        }
    }

    /// 判断条目来自哪一栏：用于「对侧」语义（左栏选中 → 发到右栏，反之亦然）
    private func sourceSession(for entries: [RemoteEntry]) -> SFTPSession {
        if let first = entries.first,
           let secondarySession,
           secondarySession.entries.contains(where: { $0.absolutePath == first.absolutePath }) {
            return secondarySession
        }
        return session
    }

    private func peerSession(for entries: [RemoteEntry]) -> SFTPSession? {
        let source = sourceSession(for: entries)
        if source === session { return secondarySession }
        return session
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
    /// `from` 为空表示主远程会话；双远程模式下左栏条目必须带自己的来源会话。
    private func requestDownload(_ entries: [RemoteEntry], from source: SFTPSession? = nil) {
        let sourceSession = source ?? session
        let names = entries.map(\.name)
        let existing = Set((try? FileManager.default.contentsOfDirectory(atPath: local.currentURL.path)) ?? [])
        if names.contains(where: { existing.contains($0) }) {
            conflictBatch = .download(entries: entries, names: names, existing: existing, session: sourceSession)
        } else {
            for entry in entries {
                Task {
                    await TransferManager.shared.enqueueDownload(entry: entry,
                                                                 to: local.currentURL,
                                                                 session: sourceSession)
                }
            }
        }
    }

    /// 上传：目录走智能模式（压缩/并发自动择优），单文件直传（断点续传生效）
    private func upload(_ urls: [URL], to target: SFTPSession? = nil) {
        let targetSession = target ?? session
        for url in urls {
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
                targetSession.uploadFolderSmart(local: url)
            } else {
                targetSession.upload(local: url)
            }
        }
    }

    /// 远程拖入本地：按路径解析为当前目录条目后下载到本地当前目录（两栏条目都能解析）
    private func downloadHere(_ payloads: [RemoteDragPayload]) {
        for payload in payloads {
            let source = [secondarySession, session]
                .compactMap { $0 }
                .first { $0.entries.contains(where: { $0.absolutePath == payload.absolutePath }) }
            guard let source,
                  let entry = source.entries.first(where: { $0.absolutePath == payload.absolutePath })
            else { continue }
            Task {
                await TransferManager.shared.enqueueDownload(entry: entry,
                                                             to: local.currentURL,
                                                             session: source)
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
    /// 本地↔本地模式下没有远程目标，此栏不提供「上传」
    var allowsUpload: Bool = true
    var onUploadToRemote: ([URL]) -> Void
    var onDownloadHere: ([RemoteDragPayload]) -> Void

    /// 多选（Phase 6-B）：Command 切换、Shift 区间、⌘A 全选、Esc 清空
    @State private var selection = FileListSelection<String>()
    /// 本栏独立的搜索 + 排序（P8-A：左右两栏互不影响）
    @State private var query = FilePaneQuery()
    @FocusState private var listFocused: Bool

    private var displayedEntries: [LocalEntry] {
        query.apply(to: browser.entries,
                    name: { $0.name },
                    size: { $0.size },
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
            if selection.count > 1 { batchBar }
            Divider().overlay(TermFlowPalette.divider)
            entriesList
        }
        .background(TermFlowPalette.panelBackground)
        .onChange(of: browser.currentURL) { _, _ in selection.clear() }
        .onChange(of: orderedIDs) { _, new in selection.prune(to: new) }
    }

    /// 批量操作条：只在多选时出现，避免单文件场景挤压列表
    private var batchBar: some View {
        HStack(spacing: 8) {
            Text("已选 \(selection.count) 项")
                .font(.system(size: 9.5, design: .monospaced))
                .foregroundStyle(TermFlowPalette.textSecondary)
            Spacer(minLength: 0)
            if allowsUpload {
                Button("上传") { onUploadToRemote(selectedEntries.map(\.url)) }
                    .buttonStyle(.borderless)
                    .font(.system(size: 10))
            }
            Button("取消选择") { selection.clear() }
                .buttonStyle(.borderless)
                .font(.system(size: 10))
        }
        .padding(.horizontal, 10)
        .frame(height: 24)
        .background(TermFlowPalette.accent.opacity(0.08))
    }

    private var pathBar: some View {
        HStack(spacing: 6) {
            Text("本地")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(TermFlowPalette.textSecondary)
            TermFlowIconButton(systemImage: "chevron.up", size: .compact, help: "上一级") {
                browser.goUp()
            }
            TermFlowIconButton(systemImage: "arrow.clockwise", size: .compact, help: "刷新") {
                browser.refresh()
            }

            FilePaneQueryControls(query: $query)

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
                } else if displayedEntries.isEmpty {
                    Text("无匹配项")
                        .font(.system(size: 10))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                        .padding(12)
                }
                ForEach(displayedEntries) { entry in
                    row(entry)
                }
            }
            .padding(.vertical, 4)
        }
        .focusable()
        .focused($listFocused)
        .onKeyPress { press in
            if press.modifiers.contains(.command), press.key == KeyEquivalent("a") {
                selection.selectAll(orderedIDs)
                return .handled
            }
            if press.key == .escape {
                selection.clear()
                return .handled
            }
            return .ignored
        }
        .onDrop(of: [UTType.termFlowRemoteEntry, UTType.termFlowRemoteEntries], isTargeted: nil) { providers in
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
        let isSelected = selection.contains(entry.id)
        return HStack(spacing: 6) {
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
        .background(isSelected ? TermFlowPalette.accent.opacity(0.16) : Color.clear)
        .contentShape(Rectangle())
        .onTapGesture(count: 2) {
            selection.clear()
            browser.enter(entry)
        }
        .onTapGesture {
            listFocused = true
            selection.click(entry.id, in: orderedIDs, modifiers: currentClickModifiers)
        }
        .clickableCursor()
        .onDrag {
            // 拖动多选中的条目时整批带走（Finder 侧只认文件 URL，故逐条提供）
            let urls = isSelected && selection.count > 1 ? selectedEntries.map(\.url) : [entry.url]
            let provider = NSItemProvider(contentsOf: urls.first ?? entry.url) ?? NSItemProvider()
            provider.suggestedName = entry.name
            return provider
        }
        .contextMenu {
            if selection.count > 1, isSelected {
                Button("上传选中 \(selection.count) 项到远程") {
                    onUploadToRemote(selectedEntries.map(\.url))
                }
            } else {
                Button("上传到远程当前目录") { onUploadToRemote([entry.url]) }
            }
            Divider()
            Button("在 Finder 中显示") {
                NSWorkspace.shared.activateFileViewerSelecting([entry.url])
            }
        }
        .help(entry.url.path)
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

// MARK: - 远程面板

private struct RemotePane: View {
    @ObservedObject var session: SFTPSession
    /// 栏位标签（本地↔远程模式为「远程」；双远程模式为「远程 A / 远程 B」）
    var label: String
    /// 对侧服务器名；非双远程模式为 nil（隐藏「发送到对侧」入口）
    var peerLabel: String?
    var onDownload: ([RemoteEntry]) -> Void
    var onPreview: (RemoteEntry) -> Void
    var onChmod: (RemoteEntry) -> Void
    /// 交给「选择其他服务器」弹窗（跨主机，目标由用户指定）
    var onRelay: ([RemoteEntry]) -> Void
    /// 直接发到对侧（双远程模式专用）
    var onSendToPeer: (([RemoteEntry]) -> Void)?
    var onUploadPanel: () -> Void
    var onNewFolder: () -> Void

    /// 多选（Phase 6-B）
    @State private var selection = FileListSelection<String>()
    /// 本栏独立的搜索 + 排序（P8-A：左右两栏互不影响）
    @State private var query = FilePaneQuery()
    @FocusState private var listFocused: Bool

    private var displayedEntries: [RemoteEntry] {
        query.apply(to: session.entries,
                    name: { $0.name },
                    size: { $0.size },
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
            entriesList
        }
        .background(TermFlowPalette.panelBackground)
        .onChange(of: session.currentPath) { _, _ in selection.clear() }
        .onChange(of: orderedIDs) { _, new in selection.prune(to: new) }
        .onChange(of: session.phase) { _, new in
            if new == .closed { selection.clear() }
        }
    }

    private var batchBar: some View {
        HStack(spacing: 8) {
            Text("已选 \(selection.count) 项")
                .font(.system(size: 9.5, design: .monospaced))
                .foregroundStyle(TermFlowPalette.textSecondary)
            Spacer(minLength: 0)
            Button("下载") { onDownload(selectedEntries) }
                .buttonStyle(.borderless)
                .font(.system(size: 10))
            if let onSendToPeer, peerLabel != nil {
                Button("发送到对侧") { onSendToPeer(selectedEntries) }
                    .buttonStyle(.borderless)
                    .font(.system(size: 10))
            }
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
        HStack(spacing: 6) {
            Text(label)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(TermFlowPalette.textSecondary)
            TermFlowIconButton(systemImage: "chevron.up", size: .compact, help: "上一级") {
                session.goUp()
            }
            TermFlowIconButton(systemImage: "house", size: .compact, help: "主目录") {
                session.list(".")
            }
            TermFlowIconButton(systemImage: "arrow.clockwise", size: .compact, help: "刷新") {
                session.refresh()
            }

            FilePaneQueryControls(query: $query)
            TermFlowIconButton(
                systemImage: "arrow.up.doc",
                size: .compact,
                help: "上传文件/目录（目录自动压缩或并发择优）",
                action: onUploadPanel
            )
            TermFlowIconButton(systemImage: "folder.badge.plus", size: .compact, help: "新建文件夹", action: onNewFolder)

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
                } else if displayedEntries.isEmpty {
                    Text("无匹配项")
                        .font(.system(size: 10))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                        .padding(12)
                }
                ForEach(displayedEntries) { entry in
                    row(entry)
                }
            }
            .padding(.vertical, 4)
        }
        .focusable()
        .focused($listFocused)
        .onKeyPress { press in
            if press.modifiers.contains(.command), press.key == KeyEquivalent("a") {
                selection.selectAll(orderedIDs)
                return .handled
            }
            if press.key == .escape {
                selection.clear()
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
        let isSelected = selection.contains(entry.id)
        return HStack(spacing: 6) {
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
        .background(isSelected ? TermFlowPalette.accent.opacity(0.16) : Color.clear)
        .contentShape(Rectangle())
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
            selection.click(entry.id, in: orderedIDs, modifiers: currentClickModifiers)
        }
        .clickableCursor()
        .onDrag {
            // 多选时优先带走整批（自定义类型，对侧/本地面板可解析）
            let batch = isSelected && selection.count > 1 ? selectedEntries : [entry]
            return RemoteDragProvider.make(entries: batch, primary: entry, session: session)
        }
        .contextMenu {
            if selection.count > 1, isSelected {
                Button("下载选中 \(selection.count) 项") { onDownload(selectedEntries) }
                if let onSendToPeer, let peerLabel {
                    Button("发送到 \(peerLabel)") { onSendToPeer(selectedEntries) }
                }
                Button("发送到其他服务器…") { onRelay(selectedEntries) }
                Divider()
                Button("删除选中 \(selection.count) 项…", role: .destructive) {
                    session.requestDeleteConfirmation(selectedEntries)
                }
            } else {
                Button("下载到本地当前目录") { onDownload([entry]) }
                if !entry.isDirectory {
                    Button("预览") { onPreview(entry) }
                }
                Divider()
                if let onSendToPeer, let peerLabel {
                    Button("发送到 \(peerLabel)") { onSendToPeer([entry]) }
                }
                Button("发送到其他服务器…") { onRelay([entry]) }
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
