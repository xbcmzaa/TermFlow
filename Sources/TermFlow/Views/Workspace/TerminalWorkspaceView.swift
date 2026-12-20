import SwiftUI
import AppKit

// MARK: - TEMP-DIAGNOSTIC（空白问题诊断用，验证后移除）
// TERMFLOW_GEO_LOG=1 时把标记视图的全局 frame 追加写入 ~/termflow-geo.log
// （锁屏/无屏幕环境下也能离线采集真实应用的布局几何）
private struct GeoProbeLogger: ViewModifier {
    static let on = ProcessInfo.processInfo.environment["TERMFLOW_GEO_LOG"] == "1"
    let tag: String
    func body(content: Content) -> some View {
        if Self.on {
            content.background(
                GeometryReader { geo in
                    Color.clear
                        .onAppear { Self.log(tag, geo.frame(in: .global)) }
                        .onChange(of: geo.frame(in: .global)) { _, frame in Self.log(tag, frame) }
                }
            )
        } else {
            content
        }
    }
    static func log(_ tag: String, _ frame: CGRect) {
        let line = "\(Date().timeIntervalSince1970) \(tag) minXY=(\(frame.minX),\(frame.minY)) size=(\(frame.width),\(frame.height))\n"
        let pathString = ProcessInfo.processInfo.environment["TERMFLOW_GEO_LOG_PATH"]
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("termflow-geo.log").path
        let path = URL(fileURLWithPath: pathString)
        if !FileManager.default.fileExists(atPath: path.path) {
            FileManager.default.createFile(atPath: path.path, contents: nil)
        }
        if let h = FileHandle(forWritingAtPath: path.path) {
            h.seekToEndOfFile(); h.write(line.data(using: .utf8)!); try? h.close()
        }
    }
}

// MARK: - 窗口关闭钩子（TF-WORKSPACE-MULTISESSION Phase 5）
// 监听宿主 NSWindow 的 willCloseNotification：窗口销毁时回调一次。
// 为什么不用 onDisappear：workspaceCanvas 是条件分支（activeRealSession 为 nil 时不存在），
// 切到文件/RDP 标签会触发 onDisappear，但 Workspace 本身仍存活。
private final class WindowCloseWatchNSView: NSView {
    var onClose: (() -> Void)?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // 经典 selector 观察者：removeObserver(self) 后重挂；对象释放时系统自动清理
        NotificationCenter.default.removeObserver(self)
        guard let window else { return }
        NotificationCenter.default.addObserver(
            self, selector: #selector(windowWillClose(_:)),
            name: NSWindow.willCloseNotification, object: window
        )
    }

    @objc private func windowWillClose(_ note: Notification) { onClose?() }
}

private struct WindowCloseWatcher: NSViewRepresentable {
    let onClose: () -> Void

    func makeNSView(context: Context) -> WindowCloseWatchNSView {
        let view = WindowCloseWatchNSView()
        view.onClose = onClose
        return view
    }

    func updateNSView(_ view: WindowCloseWatchNSView, context: Context) {
        view.onClose = onClose
    }
}

// MARK: - 中央 Terminal Workspace（V2.0 §4.2）
// 服务器连接标签（§4.2）→ 终端会话标签（§4.3）→ 分屏容器（§4.4）→ 快捷命令栏（§4.8）
// Phase 3（v0.10.0）：真实终端会话（AppState.openTabs + SwiftTerm）；
//   真实会话 = 一级"服务器"标签，其分屏 pane 映射为二级终端标签。
// v0.10.1：关闭按钮独立成真按钮；中央区 Mock 演示移除（空态引导）。
// v0.11.0（Phase 4 / 收尾轮）：
//   1) 文件标签（OpenTab.files）入一级标签行，中央区切换为 SFTP 浏览器（SFTPBrowserView）；
//   2) 多层分屏：TF-SSH-MULTIVIEW 起由 SSHWorkspaceLayout 决定（单 / 左右 / 上下 / 1~9 网格），
//      双视图分隔条可拖拽；网格为均分 + 静态分隔线，空位可放已有 Shell 或新建；
//   3) 广播输入：每窗口 BroadcastManager 控制（TF-CODE-QUALITY Phase 1 按 Workspace 隔离），输入经 SwiftTerm 委托同步到已选目标
//      终端（RealTerminalHostView.send 桥）；二级标签栏的广播图标已移除
//   4) 激活标签常显关闭钮（inactive 悬停显隐）——Safari/VSCode 惯例，也便于键盘外操作。

struct TerminalWorkspaceView: View {
    @ObservedObject var context: WorkspaceContextModel
    /// v0.28.0：空态服务器列表数据源（无打开标签时中央区展示服务器列表）
    @ObservedObject var sessionStore: SessionStore
    /// v0.28.64：命令库（SSH 终端底部快捷命令栏 + 命令管理）
    @ObservedObject var snippetStore: SnippetStore
    @ObservedObject var appState: AppState
    /// 本窗口的广播状态机（TF-CODE-QUALITY Phase 1：按 Workspace 隔离；MainWorkspaceView 持有传入）
    @ObservedObject var broadcast: BroadcastManager
    /// 打开指定服务器配置的文件工作区（VNC 备用传输入口）
    @Environment(\.openWindow) private var openWindow
    /// v0.28.0：空态服务器列表的编辑入口（右键菜单）
    var onEditSession: (SessionConfig) -> Void
    /// v0.28.0：空态服务器列表点击连接（凭据缺失弹输入框，TOFU 首连弹确认）
    var onConnect: (SessionConfig) -> Void
    /// 填入当前激活终端（真实优先；不带换行，回车才执行 §7.5）。返回 false = 无可用终端
    /// （v0.28.9：快捷命令栏移除后由命令面板 ⌘K 片段填入使用）
    var fillActiveTerminal: (_ name: String, _ command: String) -> Bool
    // MARK: Workspace 多视图布局状态（TF-WORKSPACE-MULTISESSION Phase 1）
    //
    // WorkspaceID：每个窗口（每个 TerminalWorkspaceView 实例）一个，窗口生命周期内稳定。
    // 布局键 = WorkspaceID（不再是主会话 ID）：一份画布承载全部 Session 的 Shell。
    // B 层（Workspace 运行级）：`layoutRegistry` 存 View 结构、View↔Shell 绑定、焦点、比例，
    // 每个窗口各持一份值类型状态，窗口之间不共享、不互相覆盖。
    // A 层（配置级）：只有模式与比例作为形态模板落盘（SSHWorkspaceLayoutStore），
    // 跨启动恢复形态，但 ViewID / ShellID 都是运行态身份，永不复用旧 ID。
    // workspaceID 由 MainWorkspaceView 持有（广播状态机同生命周期共用），本视图以 let 引用。
    let workspaceID: UUID
    @State private var layoutRegistry = SSHWorkspaceLayoutRegistry()
    /// 文件页右键「广播此文件夹」：待广播的远程来源（sheet 展示广播向导）
    @State private var remoteBroadcastSource: RemoteBroadcastSource?
    /// RDP 原生全屏：隐藏一级会话标签行，让远端画面独占窗口。
    @State private var rdpFullscreenActive = false

    // MARK: 选择模型（context.activeServerID 统一承载终端/文件会话 UUID）

    /// 真实终端会话（一级标签）
    private var realSessions: [TerminalSession] {
        appState.openTabs.compactMap {
            if case .terminal(let s) = $0 { return s }
            return nil
        }
    }

    /// 真实文件会话（一级标签，Phase 4）
    private var fileSessions: [SFTPSession] {
        appState.openTabs.compactMap {
            if case .files(let s) = $0 { return s }
            return nil
        }
    }

    private var activeRealSession: TerminalSession? {
        realSessions.first { $0.id == context.activeServerID }
    }

    private var activeFileSession: SFTPSession? {
        fileSessions.first { $0.id == context.activeServerID }
    }

    /// RDP 原生会话（一级标签，Phase 2）
    private var rdpSessions: [RDPNativeSession] {
        appState.openTabs.compactMap {
            if case .rdp(let s) = $0 { return s }
            return nil
        }
    }

    private var activeRDPSession: RDPNativeSession? {
        rdpSessions.first { $0.id == context.activeServerID }
    }

    /// Telnet / 串口标签（v0.33.0：与 RDP 同构，不再使用独立窗口）
    private var rawTabs: [OpenTab] {
        appState.openTabs.filter {
            if case .telnet = $0 { return true }
            if case .serial = $0 { return true }
            return false
        }
    }

    private var vncTabs: [OpenTab] {
        appState.openTabs.filter { if case .vnc = $0 { return true } else { return false } }
    }

    private var activeRawTab: OpenTab? {
        rawTabs.first { $0.id == context.activeServerID }
    }

    private var activeVNCModel: VNCWindowModel? {
        vncTabs.compactMap { tab -> VNCWindowModel? in
            if case .vnc(let model) = tab, model.id == context.activeServerID { return model }
            return nil
        }.first
    }

    var body: some View {
        VStack(spacing: 0) {
            // v0.28.5：无任何打开标签时隐藏一级标签行（右侧「新建会话」按钮已于
            // v0.28.67 移除——与服务器页头部的蓝色主按钮重复，用户反馈多余）
            // 沉浸全屏：会话标签行一并隐藏（与工具栏/侧栏同步）
            if !rdpFullscreenActive,
               !realSessions.isEmpty || !fileSessions.isEmpty || !rdpSessions.isEmpty
                || !rawTabs.isEmpty || !vncTabs.isEmpty {
                serverTabs
            }
            if let real = activeRealSession {
                realPaneTabs(for: real)
                workspaceCanvas
                CommandQuickBar(
                    appState: appState,
                    // v0.37.0：命令管理弹窗单一归属（MainWorkspaceView），
                    // 避免 SSH 底栏与全局面板各持一份 showCommandManager 造成双弹窗
                    onManage: {
                        NotificationCenter.default.post(name: .termFlowOpenCommandManager, object: nil)
                    },
                    // v0.37.0：底栏入口与 ⌘K 共用全局通知，不再按工作区分流
                    onOpenPanel: {
                        NotificationCenter.default.post(name: .termFlowToggleQuickCommandPanel, object: nil)
                    }
                )
            } else if let files = activeFileSession {
                SFTPBrowserView(
                    session: files,
                    onConnectRestored: { appState.startRestoredFileBrowser(files) },
                    onFollowTerminalCWD: { terminalCWD(for: files.config.id) },
                    onRevealInTerminal: { sendCD($0, for: files.config.id) },
                    onBroadcastFolder: { entry in
                        remoteBroadcastSource = RemoteBroadcastSource(session: files, entry: entry)
                    }
                )
                .sheet(item: $remoteBroadcastSource) { source in
                    FileBroadcastView(appState: appState,
                                      store: sessionStore,
                                      remoteSource: source)
                }
            } else if let rdp = activeRDPSession {
                // Phase 2：RDP 原生 Tab（远程画面 + 状态条；键鼠直发）
                RDPWorkspaceView(session: rdp)
            } else if let tab = activeRawTab {
                // v0.33.0：Telnet / 串口在工作区内承载（终端 + 快捷命令栏 + 补全）
                switch tab {
                case .telnet(let session):
                    RawTerminalHostView(session: session, snippetStore: appState.snippetStore)
                case .serial(let session):
                    RawTerminalHostView(session: session, snippetStore: appState.snippetStore)
                default:
                    EmptyView()
                }
            } else if let model = activeVNCModel {
                // v0.33.0：VNC 在工作区内承载；v0.33.1 可弹出独立窗口/沉浸式全屏
                VNCWorkspaceView(model: model,
                                 isDetached: false,
                                 onToggleDetached: { appState.detachVNCTab(model: model) },
                                 fallbackSessions: sessionStore.sessions,
                                 onOpenFallback: { configID in
                                     openWindow(id: "sftp-dual", value: configID)
                                 })
            } else {
                emptyPane
            }
            // v0.28.9：底部快捷命令栏移除（用户反馈不需要——片段功能保留在
            // 左栏片段面板与命令面板 ⌘K，快捷 chips 不再常驻终端区下方）
        }
        // 连接/恢复/关闭引起 appState.activeTabID 变化 → 一级标签跟随（新连接自动聚焦）
        // v0.28.19：补 rdpSessions——Phase 2 接线时遗漏导致 RDP Tab 创建后中央区不切换
        // （用户反馈「点击连接没反应」：标签不显示 + activeServerID 不同步，双重缺失）
        .onChange(of: appState.activeTabID) { _, newID in
            guard let id = newID else { return }
            if appState.openTabs.contains(where: { $0.id == id }) {
                context.activeServerID = id
                context.activeTerminalID = id
                // Workspace 画布（TF-WORKSPACE-MULTISESSION）：新激活的终端 Session
                // 若没有任何 View 绑定它的 Shell，把主 Shell 放进画布（保持「切标签=看该服务器」直觉）。
                // 被动联动只补绑不聚焦：焦点已由显式操作（点标签 / 点终端内容区）定好——
                // 否则跨 Session 点击 pane 时，ensureSessionVisible 会把焦点拉回首个绑定 View（跳格）。
                if let session = realSessions.first(where: { $0.id == id }) {
                    ensureSessionInCanvas(session)
                }
            }
        }
        .onAppear {
            // 启动恢复的工作区：已恢复的真实标签优先展示（RDP/VNC/Telnet/串口不持久化，仅一致性保险）
            if context.activeServerID == nil, let id = appState.activeTabID,
               appState.openTabs.contains(where: { $0.id == id }) {
                context.activeServerID = id
                context.activeTerminalID = id
                if let session = realSessions.first(where: { $0.id == id }) {
                    ensureSessionVisible(session)
                }
            }
        }
        // v0.37.0：⌘K / ⌘⇧P 统一由 MainWorkspaceView 监听（全局唯一分发点），本视图不再判断工作区
        // TF-SSH-MULTIVIEW-FINAL-01 §3：⌘1...⌘9 只挂在终端区域（realPaneArea）里，
        // 不在本视图根节点注册——否则 RDP/VNC/Telnet 标签下也会占住这组键。
        // TF-WORKSPACE-MULTISESSION Phase 5：窗口级 Workspace 生命周期。
        // workspaceCanvas 在 body 里是条件分支（activeRealSession 为 nil 时不存在），
        // 不能用 onDisappear 判窗口关闭——这里监听宿主 NSWindow 的 willClose：
        // 窗口销毁时释放本 Workspace 占用的全部 Shell（独占原则收尾）。
        .background { WindowCloseWatcher { [workspaceID] in
            // 窗口关闭：释放 Shell 占用 + 清理本 Workspace 的广播状态（TF-CODE-QUALITY Phase 1）
            appState.shellRegistry.releaseWorkspace(workspaceID)
            appState.unregisterWorkspaceBroadcast(for: workspaceID)
        } }
        // D5：VNC 独立窗口内的“文件传输（SFTP）”入口转交主工作区打开 SFTP 浏览器
        .onReceive(NotificationCenter.default.publisher(for: .termFlowOpenSFTPBrowserFromVNC)) { note in
            guard let id = note.object as? UUID else { return }
            openWindow(id: "sftp-dual", value: id)
        }
        // RDP 原生全屏进出：只隐藏/恢复标签行，不改用户标签与会话状态
        .onReceive(NotificationCenter.default.publisher(
            for: .termFlowRDPFullscreenEntered)) { _ in
            rdpFullscreenActive = true
        }
        .onReceive(NotificationCenter.default.publisher(
            for: .termFlowRDPFullscreenExited)) { _ in
            rdpFullscreenActive = false
        }
    }

    /// 聚焦第 N 个 View；空位也算 View（⌘N 语义 = 布局位置，不是 Shell 序号）
    private func focusView(at index: Int) {
        let layout = currentLayout()
        guard index >= 0, index < layout.views.count else { return }
        focus(viewID: layout.views[index].id)
    }

    /// 同配置活跃终端的 OSC 7 目录（SFTP「跟随终端」用；跨面板联动）
    private func terminalCWD(for configID: UUID?) -> String? {
        appState.openTabs.compactMap { if case .terminal(let t) = $0 { return t } else { return nil } }
            .first { $0.config.id == configID && $0.currentDirectory != nil }?
            .currentDirectory
    }

    /// 在活跃 SSH 终端执行 cd（SFTP 双击目录同步；路径按 POSIX 单引号转义）
    private func sendCD(_ path: String, for configID: UUID?) -> Bool {
        var target: TerminalSession?
        for tab in appState.openTabs {
            guard case .terminal(let session) = tab else { continue }
            if session.config.id == configID && session.phase == .connected {
                target = session
                break
            }
        }
        guard let target else { return false }
        let escaped = path.replacingOccurrences(of: "'", with: "'\\''")
        target.send(Array("cd '\(escaped)'\n".utf8))
        return true
    }

    // MARK: 一级标签：真实终端 + 文件会话（§4.2：状态 = 色点 + 文字 + 关闭）

    private var serverTabs: some View {
        VStack(spacing: 0) {
            // 让出透明标题栏（红绿灯）高度：标签行若整个压进标题栏区域，
            // 拖动会被系统当作「拖窗口」处理。留 6pt 即可让标签贴近顶部，
            // 手柄中心仍落在标题栏区域之外（面板上边距 10 + 6 + 15 = 31 > 28）。
            Color.clear.frame(height: 6)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 2) {
                    // 统一按 openTabs 顺序渲染：拖动手柄可跨类型调整标签顺序
                    ForEach(appState.openTabs) { tab in
                        SessionTabDropTarget(tabID: tab.id, appState: appState) {
                            sessionTab(tab)
                        }
                    }
                    SessionTabEndDropTarget(appState: appState)
                }
                .padding(.horizontal, 8)
                .frame(height: 30)
            }
            .frame(height: 30)
        }
        .frame(height: 36)
        .background(TermFlowPalette.panelBackground)
        .overlay(alignment: .bottom) { Rectangle().fill(TermFlowPalette.divider).frame(height: 1) }
    }

    @ViewBuilder
    private func sessionTab(_ tab: OpenTab) -> some View {
        switch tab {
        case .terminal(let session):
            RealSessionTab(
                session: session,
                isActive: session.id == context.activeServerID,
                isBroadcasting: broadcast.isEnabled,
                onSelect: { activateTerminalSession(session) },
                onActivate: { activateTerminalSession(session) },
                onClose: {
                    appState.closeTab(id: session.id)
                    if context.activeServerID == session.id { context.activeServerID = nil }
                },
                onNewSameLevel: { appState.connect(session.config) },
                onCloseOthers: { appState.closeOtherTabs(keeping: session.id) },
                onCloseServer: { appState.closeTerminalTabs(forConfig: session.config.id) },
                onToggleBroadcast: { broadcast.toggleBroadcastInput() }
            )
        case .files(let session):
            FileSessionTab(
                session: session,
                isActive: session.id == context.activeServerID,
                onSelect: {
                    context.activeServerID = session.id
                    context.activeTerminalID = session.id
                },
                onClose: {
                    appState.closeTab(id: session.id)
                    if context.activeServerID == session.id { context.activeServerID = nil }
                }
            )
        case .rdp(let session):
            RDPSessionTab(
                session: session,
                isActive: session.id == context.activeServerID,
                onSelect: {
                    context.activeServerID = session.id
                    context.activeTerminalID = session.id
                },
                onClose: {
                    appState.closeTab(id: session.id)
                    if context.activeServerID == session.id { context.activeServerID = nil }
                }
            )
        case .vnc, .telnet, .serial:
            ProtocolSessionTab(
                tab: tab,
                isActive: tab.id == context.activeServerID,
                onSelect: {
                    context.activeServerID = tab.id
                    context.activeTerminalID = tab.id
                },
                onClose: {
                    appState.closeTab(id: tab.id)
                    if context.activeServerID == tab.id { context.activeServerID = nil }
                }
            )
        }
    }

    // MARK: 真实会话二级标签：主会话 + 分屏 pane（§4.3/§4.4）+ 广播开关

    /// 一个真实会话的所有 pane（主会话在前）
    private func allPanes(of session: TerminalSession) -> [TerminalSession] {
        [session] + session.panes
    }

    private func realPaneTabs(for session: TerminalSession) -> some View {
        RealPaneTabs(session: session,
                     context: context,
                     appState: appState,
                     broadcast: broadcast,
                     layoutMode: currentLayout().mode,
                     onSetMode: { setMode($0) },
                     onAddShell: { addShell(to: session.id) },
                     onFocusShell: { focusOrAdd(shellID: $0) },
                     onCloseShell: { closeShell(id: $0) })
    }

    // MARK: Workspace 画布（TF-WORKSPACE-MULTISESSION：跨 Session 多视图）

    /// Workspace 可见的全部 Shell：主会话在前，按一级标签顺序（跨 Session）
    private var workspaceShells: [TerminalSession] {
        realSessions.flatMap { [$0] + $0.panes }
    }

    private var liveShellIDs: Set<UUID> {
        Set(workspaceShells.map(\.id))
    }

    /// Shell 归属的 Session 标签身份（主会话 TerminalSession.id）
    private func owningSessionID(ofShell shellID: UUID) -> UUID? {
        realSessions.first { $0.id == shellID || $0.panes.contains(where: { $0.id == shellID }) }?.id
    }

    private func shell(byID id: UUID) -> TerminalSession? {
        workspaceShells.first { $0.id == id }
    }

    /// 被其他 Workspace 占用的 Shell（选择器不可选；独占原则 §2.4）
    private var occupiedByOtherShells: Set<UUID> {
        Set(workspaceShells.compactMap { shell in
            guard let holder = appState.shellRegistry.workspaceID(occupying: shell.id),
                  holder != workspaceID else { return nil }
            return shell.id
        })
    }

    /// 占用 / 释放 Shell（Workspace 独占；失败静默——单 Workspace 下恒成功）
    private func acquireOccupancy(_ shellID: UUID) {
        appState.shellRegistry.acquire(shellID, by: workspaceID)
    }

    private func releaseOccupancy(_ shellID: UUID) {
        appState.shellRegistry.release(shellID, from: workspaceID)
    }

    /// 工作区内容区：按 Workspace 布局并排渲染多个 Shell（可来自不同 SSH Session）。
    ///
    /// 关键约束：布局只决定几何，Shell 生命周期不动——移除 View 不等于关闭连接，
    /// 切单视图只是把其他 Surface 送进 detached 池（继续接收输出）。
    private var workspaceCanvas: some View {
        TerminalPaneGridView(
            shells: workspaceShells,
            sessions: realSessions,
            appState: appState,
            layout: layoutBinding(),
            activeSessionID: context.activeServerID,
            occupiedByOtherShells: occupiedByOtherShells,
            onFocusView: { focus(viewID: $0) },
            onAddShell: { addShell(to: activeSessionID()) },
            onCreateShell: { sessionID in addShell(to: sessionID) },
            onAssignShell: { shellID, viewID in assign(shellID, toView: viewID) },
            onCloseShell: { closeShell(id: $0) },
            onRemoveView: { removeView($0) },
            onShowSingle: { showSingle($0) },
            onSwapViews: { swapViews($0, $1) },
            onAddShellToLayout: { focusOrAdd(shellID: $0) },
            onConnectRestored: { shellID in
                if let shell = shell(byID: shellID), !shell.isEnded {
                    appState.startRestoredTerminal(shell)
                }
            }
        )
        .onAppear { loadLayoutIfNeeded() }
        // TF-SSH-MULTIVIEW-FINAL-01 §3：⌘1...⌘9 只存在于终端区域。
        .background { shellFocusShortcuts() }
    }

    /// ⌘1...⌘9 = 聚焦当前工作区第 N 个视图位置（含空位；N 语义 = 布局位置，不是 Shell 序号）。
    ///
    /// 挂在终端分支而不是工作区根节点：RDP / VNC / Telnet / 串口 / 文件标签下
    /// 这组键根本不存在，语义不会跨连接类型漂移。
    /// 序号不存在时直接返回，不报错、不新建 Shell。
    private func shellFocusShortcuts() -> some View {
        ForEach(1...SSHWorkspaceLayout.maxPanes, id: \.self) { n in
            Button("") { focusView(at: n - 1) }
                .keyboardShortcut(KeyEquivalent(Character("\(n)")), modifiers: .command)
                .opacity(0)
                .frame(width: 0, height: 0)
                .accessibilityHidden(true)
        }
    }

    // MARK: 布局读写（B 层内存 per Workspace；A 层只落盘形态模板）

    private func currentLayout() -> SSHWorkspaceLayout {
        layoutRegistry.layout(for: workspaceID, liveShells: liveShellIDs)
    }

    /// 形态模板落盘归属：焦点 Shell（或首个绑定 Shell）所属服务器的配置
    private func templateConfigID(of layout: SSHWorkspaceLayout) -> UUID? {
        let shellID = layout.focusedShellID ?? layout.views.compactMap(\.shellID).first
        return shellID.flatMap(shell(byID:))?.config.id
    }

    private func applyLayout(_ layout: SSHWorkspaceLayout) {
        let normalized = layout.normalized(liveShells: liveShellIDs)
        layoutRegistry.set(normalized, for: workspaceID, liveShells: liveShellIDs)
        if let configID = templateConfigID(of: normalized) {
            SSHWorkspaceLayoutStore.saveTemplate(SSHWorkspaceLayoutTemplate(normalized), configID: configID)
        }
    }

    private func layoutBinding() -> Binding<SSHWorkspaceLayout> {
        Binding(
            get: { layoutRegistry.layout(for: workspaceID, liveShells: liveShellIDs) },
            set: { newValue in
                let normalized = newValue.normalized(liveShells: liveShellIDs)
                layoutRegistry.set(normalized, for: workspaceID, liveShells: liveShellIDs)
                // 拖分割线只改比例：同步进模板（View 结构/焦点本来就不进模板）
                if let configID = templateConfigID(of: normalized) {
                    SSHWorkspaceLayoutStore.saveTemplate(SSHWorkspaceLayoutTemplate(normalized), configID: configID)
                }
            }
        )
    }

    /// Workspace 首次出现时用配置级模板播种（Shell 集聚合自全部终端 Session）
    private func loadLayoutIfNeeded() {
        guard !layoutRegistry.hasLayout(for: workspaceID) else { return }
        let shells = workspaceShells.map(\.id)
        let configID = activeRealSession?.config.id ?? realSessions.first?.config.id
        let template = configID.map { SSHWorkspaceLayoutStore.loadTemplate(configID: $0) }
            ?? SSHWorkspaceLayoutTemplate()
        layoutRegistry.seedIfNeeded(for: workspaceID,
                                    template: template,
                                    shells: shells,
                                    focusShellID: context.activeTerminalID)
        syncFocusContext()
    }

    // MARK: Workspace 操作（View / Shell / Session 三层语义）

    /// 把焦点上下文同步到当前布局焦点（context.activeTerminalID = 焦点 Shell）
    private func syncFocusContext() {
        let layout = currentLayout()
        guard let shellID = layout.focusedShellID else { return }
        context.activeTerminalID = shellID
        if let sessionID = owningSessionID(ofShell: shellID) {
            context.activeServerID = sessionID
            appState.activeTabID = sessionID
        }
    }

    /// 聚焦某个 View（含空位）；焦点 Shell 的归属 Session 联动一级标签高亮（M08）
    private func focus(viewID: UUID) {
        let layout = currentLayout()
        guard layout.view(byID: viewID) != nil else { return }
        if layout.focusedViewID != viewID {
            var updated = layout
            updated.focusedViewID = viewID
            layoutRegistry.set(updated, for: workspaceID, liveShells: liveShellIDs)
        }
        syncFocusContext()
    }

    /// 点一级终端标签：激活 Session；其 Shell 已在画布 → 聚焦首个绑定 View，
    /// 否则把主 Shell 放进画布（保持「切标签 = 看该服务器」直觉，不影响其他 View）
    private func activateTerminalSession(_ session: TerminalSession) {
        context.activeServerID = session.id
        appState.activeTabID = session.id
        ensureSessionVisible(session)
    }

    private func ensureSessionVisible(_ session: TerminalSession) {
        loadLayoutIfNeeded()
        let layout = currentLayout()
        let sessionShells = Set(allPanes(of: session).map(\.id))
        if let bound = layout.views.first(where: { $0.shellID.map(sessionShells.contains) ?? false }) {
            focus(viewID: bound.id)
        } else if !session.isEnded && !occupiedByOtherShells.contains(session.id) {
            applyLayout(layout.adding(shell: session.id))
            acquireOccupancy(session.id)
            // 主 Shell 未连接也可见（恢复引导 / 连接中）；焦点即该 Shell
            context.activeTerminalID = session.id
        }
    }

    /// 被动联动（activeTabID onChange）：只保证 Session 在画布可见（无绑定 → 补绑主 Shell），
    /// 不抢焦点——焦点已由显式操作定好，避免跨 Session 点 pane 时焦点跳回首个绑定 View
    private func ensureSessionInCanvas(_ session: TerminalSession) {
        loadLayoutIfNeeded()
        let layout = currentLayout()
        let sessionShells = Set(allPanes(of: session).map(\.id))
        guard !layout.views.contains(where: { $0.shellID.map(sessionShells.contains) ?? false }) else { return }
        if !session.isEnded && !occupiedByOtherShells.contains(session.id) {
            applyLayout(layout.adding(shell: session.id))
            acquireOccupancy(session.id)
        }
    }

    /// 点二级 shell 标签：已绑定 → 聚焦；未绑定 → 放进画布并聚焦
    private func focusOrAdd(shellID: UUID) {
        loadLayoutIfNeeded()
        let layout = currentLayout()
        if let view = layout.view(binding: shellID) {
            focus(viewID: view.id)
        } else {
            applyLayout(layout.adding(shell: shellID))
            acquireOccupancy(shellID)
            context.activeTerminalID = shellID
            if let sessionID = owningSessionID(ofShell: shellID) {
                context.activeServerID = sessionID
                appState.activeTabID = sessionID
            }
        }
    }

    private func setMode(_ mode: SSHWorkspacePaneMode) {
        let layout = currentLayout()
        applyLayout(layout.switching(to: mode,
                                     shells: workspaceShells.map(\.id),
                                     focusShellID: context.activeTerminalID))
        syncFocusContext()
    }

    /// 新建 Shell：归属指定 Session（复用 splitTerminal 的连接管理，不新建 PTY 体系）。
    /// 新 Shell 追加为末位 View 并聚焦；**默认不加入广播目标**（splitTerminal 只订阅相位）。
    /// 不改视图模式：单视图下新增 Shell 仍保持单视图，是否分屏由用户主动切换。
    private func addShell(to sessionID: UUID) {
        guard let session = realSessions.first(where: { $0.id == sessionID }) else { return }
        guard appState.splitTerminal(session), let pane = session.panes.last else { return }
        applyLayout(currentLayout().adding(shell: pane.id))
        acquireOccupancy(pane.id)
        context.activeTerminalID = pane.id
        context.activeServerID = sessionID
    }

    /// 「新建 Shell」默认归属：当前激活 Session（无激活时回落首个终端 Session）
    private func activeSessionID() -> UUID {
        context.activeServerID ?? realSessions.first?.id ?? UUID()
    }

    /// 把 Shell 绑定到指定 View（空位填充 / 替换内容）。
    /// Shell 已绑在别的 View 时移动语义（旧 View 变空位，不重建 Shell）；
    /// 被替换下来的旧 Shell 若不再被任何 View 绑定 → 视为移出工作区（退出广播目标）。
    private func assign(_ shellID: UUID, toView viewID: UUID) {
        let layout = currentLayout()
        let displaced = layout.view(byID: viewID)?.shellID
        applyLayout(layout.assigning(viewID: viewID, shell: shellID))
        acquireOccupancy(shellID)
        if let displaced, displaced != shellID, currentLayout().view(binding: displaced) == nil {
            // 被替换下来的旧 Shell 不再被任何 View 绑定 → 移出工作区语义
            releaseOccupancy(displaced)
            broadcast.noteShellsLeftWorkspace([displaced])
        }
        focus(viewID: viewID)
    }

    /// 移除 View：Shell 保留连接，但不得再静默接收本工作区广播（任务书 §4.2）
    private func removeView(_ viewID: UUID) {
        let layout = currentLayout()
        if let shellID = layout.view(byID: viewID)?.shellID {
            releaseOccupancy(shellID)
            broadcast.noteShellsLeftWorkspace([shellID])
        }
        applyLayout(layout.removing(viewID: viewID))
    }

    /// 只显示这一格：其余 View 解绑（Shell 保留；广播目标按「切换布局不变」原则保留）
    private func showSingle(_ viewID: UUID) {
        let layout = currentLayout()
        let focusShell = layout.view(byID: viewID)?.shellID
        let updated = layout.switching(to: .single,
                                       shells: workspaceShells.map(\.id),
                                       focusShellID: focusShell)
        applyLayout(updated)
        if let focused = updated.resolvedFocusedView?.id {
            focus(viewID: focused)
        }
    }

    /// 交换两个 View 的位置：只动位置，不动绑定（任务书 §3.3 交换语义）
    private func swapViews(_ a: UUID, _ b: UUID) {
        applyLayout(currentLayout().swapping(a, b))
    }

    /// 关闭 Shell（真断开）。主会话 Shell = 关闭整个标签（其全部 pane 一并断开）。
    ///
    /// ShellID 身份下无需任何下标重映射：关闭 Shell = 从布局删除绑定它的 View，
    /// 其余 View 的绑定原样保留（v1 模型的 compacting 错位问题在此模型中不存在）。
    private func closeShell(id shellID: UUID) {
        guard let owner = realSessions.first(where: {
            $0.id == shellID || $0.panes.contains(where: { $0.id == shellID })
        }) else { return }
        if shellID == owner.id {
            // 主会话：关闭整个标签（含全部 pane）
            applyLayout(currentLayout().removingShells(Set([owner.id] + owner.panes.map(\.id))))
            appState.closeTab(id: shellID)
            if context.activeServerID == shellID {
                context.activeServerID = nil
                context.activeTerminalID = nil
            }
        } else {
            appState.closePane(of: owner, paneID: shellID)
            applyLayout(currentLayout().removingShells([shellID]))
        }
        // 焦点跟随布局收敛结果；无绑定 Shell 时聚焦空位（不报错）
        syncFocusContext()
    }

    // MARK: 空态（无任何真实会话）：v0.28.0 起为服务器列表（按分组分节；点击连接）

    private var emptyPane: some View {
        ServerHubView(context: context,
                      sessionStore: sessionStore,
                      appState: appState,
                      reachability: appState.reachability,
                      monitor: appState.monitor,
                      onEditSession: onEditSession,
                      onConnect: onConnect)
    }
}

// MARK: - 终端二级标签（shell1 / shell2…；独立观察 session，panes 变化即时刷新）

private struct RealPaneTabs: View {
    @ObservedObject var session: TerminalSession
    @ObservedObject var context: WorkspaceContextModel
    @ObservedObject var appState: AppState
    /// 本窗口的广播状态机（TF-CODE-QUALITY Phase 1：按 Workspace 隔离）
    @ObservedObject var broadcast: BroadcastManager
    /// 当前布局模式（由 Workspace 布局状态驱动，不是本视图自有状态）
    var layoutMode: SSHWorkspacePaneMode = .single
    var onSetMode: (SSHWorkspacePaneMode) -> Void = { _ in }
    /// 新增 Shell 必须经工作区（要同步布局绑定），不能在这里直接 splitTerminal
    var onAddShell: () -> Void = {}
    /// 点二级标签 = 聚焦该 Shell（未在画布时由工作区放入并聚焦）
    var onFocusShell: (UUID) -> Void = { _ in }
    /// 关闭某个 Shell（真断开）——统一走工作区，才能同步删除关联 View
    var onCloseShell: (UUID) -> Void = { _ in }

    private var panes: [TerminalSession] { [session] + session.panes }

    private var activePaneID: UUID {
        if let id = context.activeTerminalID, panes.contains(where: { $0.id == id }) { return id }
        return session.id
    }

    var body: some View {
        HStack(spacing: 2) {
            ForEach(panes, id: \.id) { pane in
                TerminalTab(
                    title: "shell\((panes.firstIndex { $0.id == pane.id } ?? 0) + 1)",
                    isActive: activePaneID == pane.id,
                    onSelect: { onFocusShell(pane.id) },
                    onClose: { onCloseShell(pane.id) },
                    menu: { menu(for: pane) }
                )
            }
            TermFlowIconButton(
                systemImage: "plus",
                help: session.panes.count >= SSHWorkspaceLayout.maxPanes - 1
                    ? "已达上限（主会话 + \(SSHWorkspaceLayout.maxPanes - 1) 个 shell）"
                    : "新建 shell（同一服务器新开连接）"
            ) {
                onAddShell()
            }
            .disabled(session.panes.count >= SSHWorkspaceLayout.maxPanes - 1 || session.isEnded)

            Spacer(minLength: 4)

            // 会话文本日志（TF-SESSION-LOGS：默认自动记录，会话内不提供开关）
            if let active = panes.first(where: { $0.id == activePaneID }) {
                // 每行输出时间戳（本地渲染，按会话记忆）
                Button {
                    active.showLineTimestamps.toggle()
                } label: {
                    Image(systemName: active.showLineTimestamps ? "clock.fill" : "clock")
                        .font(.system(size: 11))
                        .frame(width: 22, height: 22)
                        .termFlowIconHover(isActive: active.showLineTimestamps, cornerRadius: 4)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .clickableCursor()
                .help(active.showLineTimestamps
                      ? "隐藏每行输出时间戳"
                      : "显示每行输出时间戳（仅本地显示，不写入远端）")
            }

            // 会话工具（监控 / 转发 / 代理 / 身份 / 关联笔记），绑定当前 SSH 会话
            SessionToolsButton(appState: appState, config: session.config)

            // 广播输入入口（TF-BROADCAST-MULTISHELL）：开关 + Shell 级目标选择
            BroadcastTargetButton(broadcast: broadcast, focusedShellID: activePaneID)

            // 多视图入口（TF-SSH-MULTIVIEW）：单 / 左右 / 网格 + 完整布局菜单
            HStack(spacing: 1) {
                modeButton(.single, help: "单视图（只显示当前 Shell）")
                modeButton(.splitHorizontal, help: "左右分屏")
                modeButton(.grid, help: "网格视图（最多 \(SSHWorkspaceLayout.maxPanes) 个 Shell）")
                layoutMenu
            }
        }
        .padding(.horizontal, 8)
        .frame(height: 30)
        .background(TermFlowPalette.panelBackground)
        .overlay(alignment: .bottom) { Rectangle().fill(TermFlowPalette.divider).frame(height: 1) }
    }

    /// 模式切换小按钮（选中态用强调色，保持克制）
    private func modeButton(_ mode: SSHWorkspacePaneMode, help: String) -> some View {
        Button { onSetMode(mode) } label: {
            Image(systemName: mode.symbol)
                .font(.system(size: 11))
                .frame(width: 22, height: 22)
                .termFlowIconHover(isActive: layoutMode == mode, cornerRadius: 4)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
    }

    /// 布局菜单：上下分屏等次要入口（主入口是左侧三个按钮）
    private var layoutMenu: some View {
        Menu {
            ForEach(SSHWorkspacePaneMode.allCases, id: \.self) { mode in
                Button { onSetMode(mode) } label: {
                    Label(mode.label, systemImage: mode.symbol)
                }
            }
        } label: {
            Image(systemName: "chevron.down")
                .font(.system(size: 9, weight: .semibold))
                .frame(width: 16, height: 22)
                .termFlowIconHover(cornerRadius: 4)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("布局菜单")
    }

    /// 关闭统一回到工作区：这里直接 closePane 会让布局绑定漏清理
    private func close(pane: TerminalSession) {
        onCloseShell(pane.id)
    }

    @ViewBuilder
    private func menu(for pane: TerminalSession) -> some View {
        Button("新开同级会话") { appState.connect(session.config) }
        Divider()
        Menu("本会话主题") {
            Button("跟随服务器 / 全局") { pane.themeOverrideID = nil }
            ForEach(TerminalThemeStore.shared.allThemes) { theme in
                Button {
                    pane.themeOverrideID = theme.id
                } label: {
                    if pane.themeOverrideID == theme.id {
                        Label(theme.name, systemImage: "checkmark")
                    } else {
                        Text(theme.name)
                    }
                }
            }
        }
        Divider()
        // 单独添加 / 移除广播目标（身份 = ShellID，与布局位置无关）
        Button(broadcast.isTarget(pane.id) ? "从广播目标移除" : "加入广播目标") {
            broadcast.toggleTarget(pane.id)
        }
        Divider()
        Button("在访达中显示会话日志") {
            pane.revealSessionLog()
        }
        Button("打开连接日志文件夹") {
            ConnectionLogStore.shared.openBaseDirectory()
        }
        Divider()
        Button("关闭", role: .destructive) { close(pane: pane) }
    }
}

// MARK: - 中央服务器表格（v0.28.0 引入；v0.28.2 参照用户参考图重做）
//
// 无任何打开标签时的中央区内容：顶部「未连接」状态 + 统计/批量连接 + 服务器表格
// （复选框多选 / 橙色服务器图标 / 蓝色分组 / 协议 / 主机 / 端口 / 用户 / 在线状态 /
// CPU / 内存缓存 / 标签 / 备注 / 连接操作）。
// 数据口径（不伪造）：
// - 在线状态：活跃终端连接 → 绿点；否则 TCP 端口探活（无凭据/无认证，30s 缓存）；
// - CPU/内存：最近一次监控采集的规格缓存（hostSpecAt 落库），未连接过显示「—」；
// - 标签：模型暂无该字段，如实占位「—」。

struct ServerHubView: View {
    /// v0.28.44：会话搜索共享词由左栏承担（主区搜索框已移除）
    @ObservedObject var context: WorkspaceContextModel
    @ObservedObject var sessionStore: SessionStore
    @ObservedObject var appState: AppState
    /// 共享 TCP 探活实例（与左栏会话列表同源，保证两处在线状态一致）
    @ObservedObject var reachability: ServerReachability
    /// 只读监控条目（实时使用率仅来自这里；无条目时展示配置规格）
    @ObservedObject var monitor: MonitorManager
    var onEditSession: (SessionConfig) -> Void
    var onConnect: (SessionConfig) -> Void
    /// 出现时是否自动 TCP 探活（产品 true；离屏渲染测试传 false——测试不碰真实网络）
    var probeOnAppear: Bool = true

    @State private var connectingID: UUID?
    @State private var selectedIDs: Set<UUID> = []
    /// v0.28.129：选中高亮只由左侧勾选表达——单击不再留下粘滞选中态
    /// v0.28.80：悬停行（滚动区与吸右操作列分属两棵视图树，需在行级共享，
    /// 否则同一行只有左半段亮起，操作列看起来「没有选中状态」）
    @State private var hoveredScrollRowID: UUID?
    /// 手动刷新序列（触发重探）
    @State private var probeTick = 0
    /// v0.28.116 Phase 1：中间区独立搜索词（不与左侧会话面板共享）
    @State private var searchText = ""
    /// v0.28.124：列表与表格合并——列表（默认）/ 卡片两种视图
    @State private var viewMode: ServerHubViewMode = .list
    /// Phase 2：三个筛选条件与排序（全部为本地状态，交集逻辑）
    @State private var protocolFilter: SessionProtocol?
    @State private var statusFilter: ServerRuntimeStatus?
    /// nil = 全部分组；"" = 未分组
    @State private var groupFilter: String?
    @State private var sortKey: ServerHubSortKey = .name
    @State private var sortAscending = true
    /// 批量连接确认（只做数量确认，不改变批量连接业务逻辑）
    @State private var showBatchConfirm = false

    /// 实际选中集合：按会话存储顺序取全部勾选项，不受当前筛选结果影响
    private var selectedConfigs: [SessionConfig] {
        sessionStore.sessions.filter { selectedIDs.contains($0.id) }
    }

    /// 被当前筛选隐藏的选中项数量
    private var hiddenSelectedCount: Int {
        let visible = Set(displayList.map(\.id))
        return selectedConfigs.filter { !visible.contains($0.id) }.count
    }

    private var batchConfirmMessage: String {
        let hidden = hiddenSelectedCount
        if hidden > 0 {
            return "将连接 \(selectedIDs.count) 台服务器，其中 \(hidden) 台不在当前筛选结果中；凭据与密钥确认仍按各自连接流程"
        }
        return "将连接 \(selectedIDs.count) 台服务器（凭据与密钥确认按各自流程）"
    }

    private var hasActiveFilters: Bool {
        protocolFilter != nil || statusFilter != nil || groupFilter != nil
    }

    /// 状态口径与列表行完全一致（活跃会话 > 探活 > 探测中 > 未知）
    private func runtimeStatus(of config: SessionConfig) -> ServerRuntimeStatus {
        ServerRuntimeStatus.resolve(config: config,
                                    isLive: isLive(config),
                                    reachable: reachability.results[config.id])
    }

    /// 搜索 + 协议 + 状态 + 分组：交集
    private var filtered: [SessionConfig] {
        let keyword = searchText.trimmingCharacters(in: .whitespaces)
        return sessionStore.sessions.filter { config in
            if !keyword.isEmpty {
                let matched = config.name.localizedStandardContains(keyword)
                    || config.host.localizedStandardContains(keyword)
                    || config.username.localizedStandardContains(keyword)
                    || config.group.localizedStandardContains(keyword)
                    || config.note.localizedStandardContains(keyword)
                if !matched { return false }
            }
            if let protocolFilter, config.proto != protocolFilter { return false }
            if let groupFilter, config.group != groupFilter { return false }
            if let statusFilter, runtimeStatus(of: config) != statusFilter { return false }
            return true
        }
    }

    /// 展示顺序：收藏置顶 → 按所选键排序（方向仅作用于组内）
    private var displayList: [SessionConfig] {
        filtered.sorted { lhs, rhs in
            if lhs.isFavorite != rhs.isFavorite { return lhs.isFavorite }
            let ascending: Bool
            switch sortKey {
            case .name:
                ascending = lhs.displayName.localizedStandardCompare(rhs.displayName) == .orderedAscending
            case .proto:
                let l = lhs.proto.label, r = rhs.proto.label
                if l != r { ascending = l.localizedStandardCompare(r) == .orderedAscending }
                else { ascending = lhs.displayName.localizedStandardCompare(rhs.displayName) == .orderedAscending }
            case .status:
                let l = runtimeStatus(of: lhs).sortRank, r = runtimeStatus(of: rhs).sortRank
                if l != r { ascending = l < r }
                else { ascending = lhs.displayName.localizedStandardCompare(rhs.displayName) == .orderedAscending }
            }
            return sortAscending ? ascending : !ascending
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            filterBar
            statsBar
            if displayList.isEmpty {
                emptyState
            } else {
                switch viewMode {
                case .list: compactList
                case .card: cardGrid
                }
            }
        }
        // v0.39.1：服务器页底色与会话页/AI 面板统一为纯白（panelBackground），
        // 不再用 terminalBackground（0xFAFBFC 灰）；终端内容区由 RealTerminalHostView 自绘底色
        .background(TermFlowPalette.panelBackground)
        .alert("批量连接", isPresented: $showBatchConfirm) {
            Button("取消", role: .cancel) {}
            Button("连接 \(selectedIDs.count) 台") {
                let picked = selectedConfigs
                for config in picked { selectedIDs.remove(config.id) }
                appState.connectBatch(picked)
            }
        } message: {
            Text(batchConfirmMessage)
        }
#if DEBUG
        // 截图核对用：TERMFLOW_SERVER_HUB_VIEW=card 直接以卡片视图打开
        .onAppear {
            switch ProcessInfo.processInfo.environment["TERMFLOW_SERVER_HUB_VIEW"] {
            case "card": viewMode = .card
            default: break
            }
            if let keyword = ProcessInfo.processInfo.environment["TERMFLOW_SERVER_HUB_SEARCH"],
               !keyword.isEmpty {
                searchText = keyword
            }
            if let proto = ProcessInfo.processInfo.environment["TERMFLOW_SERVER_HUB_PROTO"] {
                protocolFilter = SessionProtocol.allCases.first { $0.rawValue == proto }
            }
            if let status = ProcessInfo.processInfo.environment["TERMFLOW_SERVER_HUB_STATUS"] {
                statusFilter = [ServerRuntimeStatus.online, .offline, .probing, .unknown]
                    .first { String(describing: $0) == status }
            }
            if let group = ProcessInfo.processInfo.environment["TERMFLOW_SERVER_HUB_GROUP"] {
                groupFilter = group
            }
            if let sort = ProcessInfo.processInfo.environment["TERMFLOW_SERVER_HUB_SORT"],
               let key = ServerHubSortKey(rawValue: sort) {
                sortKey = key
            }
            // 截图核对：预先勾选全部服务器，验证筛选切换后选择状态仍保留
            if ProcessInfo.processInfo.environment["TERMFLOW_SERVER_HUB_PICK_ALL"] == "1" {
                selectedIDs = Set(sessionStore.sessions.map(\.id))
            }
        }
#endif
        // 只在首次出现与手动刷新时探测；搜索/筛选/切换视图不触发网络请求
        .task(id: probeTick) {
            guard probeOnAppear else { return }
            reachability.probeAll(displayList)
        }
    }

    // MARK: 顶部标题行（页面标题 + 刷新/批量连接；v0.28.44 移除「未连接」标题与搜索框）

    private var header: some View {
        HStack(spacing: 8) {
            Text("服务器")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(TermFlowPalette.textPrimary)
            // v0.28.104：数量与「会话」面板一致，用标题旁的数字徽标表达
            Text("\(sessionStore.sessions.count)")
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(TermFlowPalette.textSecondary)
                .frame(minWidth: 18, minHeight: 16)
                .padding(.horizontal, 4)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(TermFlowPalette.segmentTrack)
                )
            Spacer()
            TermFlowStandardSegmentedPicker(
                segments: ServerHubViewMode.allCases.map {
                    TermFlowSegment(item: $0,
                                    title: $0.title,
                                    systemImage: $0.icon)
                },
                selection: $viewMode)
            .frame(width: 122, alignment: .leading)
            .help("切换服务器展示方式")
            TermFlowIconButton(systemImage: "arrow.clockwise", size: .toolbar,
                               help: "重新探测全部服务器的端口可达性（TCP）") {
                probeTick += 1
                reachability.invalidate()
            }
            Button {
                showBatchConfirm = true
            } label: {
                Label("批量连接", systemImage: "square.stack.3d.up")
            }
            .buttonStyle(TermFlowPageButtonStyle(kind: .standard)).clickableCursor()
            .disabled(selectedIDs.isEmpty)
            .help(selectedIDs.isEmpty
                  ? "勾选服务器后批量连接"
                  : batchConfirmMessage)
        }
        .padding(.horizontal, 14)
        // 与「会话」面板标题行同高同顶距，两边标题基线对齐
        .padding(.top, 6)
        .frame(height: 50)
    }

    // MARK: 搜索 + 筛选 + 排序（全部本地状态，交集；不触发探测）

    private var filterBar: some View {
        HStack(spacing: 8) {
            TermFlowSearchField("搜索名称、主机、用户或分组…",
                                text: $searchText,
                                height: 26)
            ServerHubFilterMenu(label: "协议", icon: "network",
                                items: [SessionProtocol.ssh, .rdp, .vnc, .telnet, .serial],
                                selection: protocolFilter,
                                allTitle: "全部协议",
                                    title: { $0.label },
                                onSelect: { protocolFilter = $0 })
            ServerHubFilterMenu(label: "状态", icon: "circle.dotted",
                                items: [ServerRuntimeStatus.online, .offline, .probing, .unknown],
                                selection: statusFilter,
                                allTitle: "全部状态",
                                    title: { $0.text },
                                onSelect: { statusFilter = $0 })
            ServerHubFilterMenu(label: "分组", icon: "folder",
                                items: groupFilterOptions,
                                selection: groupFilter,
                                allTitle: "全部分组",
                                    title: { $0.isEmpty ? ConnectionsPane.ungroupedLabel : $0 },
                                onSelect: { groupFilter = $0 })
            sortMenu
            if hasActiveFilters {
                Button("清除") {
                    protocolFilter = nil
                    statusFilter = nil
                    groupFilter = nil
                }
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(TermFlowPalette.accent)
                .buttonStyle(.plain)
                .clickableCursor()
                .help("清除协议 / 状态 / 分组筛选（不改变搜索关键词）")
            }
        }
        .padding(.horizontal, 14)
        .padding(.bottom, 8)
    }

    /// 分组选项：现有数据模型派生（含空分组的「未分组」），不新建分组体系
    private var groupFilterOptions: [String] {
        var options: [String] = []
        if sessionStore.sessions.contains(where: { $0.group.isEmpty }) {
            options.append("")
        }
        options.append(contentsOf: sessionStore.groups)
        return options
    }

    private var sortMenu: some View {
        Menu {
            ForEach(ServerHubSortKey.allCases, id: \.self) { key in
                Button {
                    if sortKey == key {
                        sortAscending.toggle()
                    } else {
                        sortKey = key
                        sortAscending = true
                    }
                } label: {
                    if sortKey == key {
                        Label("\(key.title) \(sortAscending ? "升序" : "降序")",
                                    systemImage: sortAscending ? "chevron.up" : "chevron.down")
                    } else {
                        Text(key.title)
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "arrow.up.arrow.down")
                    .font(.system(size: 9, weight: .medium))
                Text("\(sortKey.title)\(sortAscending ? " ↑" : " ↓")")
                    .font(.system(size: 11))
                Image(systemName: "chevron.down")
                    .font(.system(size: 8, weight: .semibold))
            }
            .foregroundStyle(TermFlowPalette.textSecondary)
            .padding(.horizontal, 8)
            .frame(height: 26)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(TermFlowPalette.segmentTrack)
            )
            .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("排序：点击同一项切换升序/降序；收藏始终置顶")
    }

    // MARK: 紧凑列表（Phase 1 默认视图）

    private var compactList: some View {
        ScrollView(.vertical) {
            LazyVStack(spacing: 0) {
                ForEach(displayList) { config in
                    ServerCompactRow(
                        config: config,
                        isLive: isLive(config),
                        reachable: reachability.results[config.id],
                        monitorEntry: monitor.entry(for: config.id),
                        picked: selectedIDs.contains(config.id),
                        hovering: hoveredScrollRowID == config.id,
                        onHoverChange: { inside in
                            if inside {
                                hoveredScrollRowID = config.id
                            } else if hoveredScrollRowID == config.id {
                                hoveredScrollRowID = nil
                            }
                        },
                        onTogglePick: { togglePick(config) },
                        onConnect: { connect(config) },
                        onEdit: { onEditSession(config) },
                        onDuplicate: {
                            if let copy = sessionStore.duplicate(config.id) { onEditSession(copy) }
                        },
                        onDelete: { appState.deleteSession(config.id) },
                        onToggleFavorite: { sessionStore.toggleFavorite(config.id) }
                    )
                }
            }
            .padding(.bottom, 10)
        }
    }

    // MARK: 卡片网格（Phase 3；仅消费 displayList 与回调，不重复业务规则）

    private var cardGrid: some View {
        ScrollView(.vertical) {
            LazyVGrid(
                columns: [GridItem(.adaptive(minimum: 264, maximum: 380), spacing: 12)],
                alignment: .leading,
                spacing: 12
            ) {
                ForEach(displayList) { config in
                    ServerHubCard(
                        config: config,
                        isLive: isLive(config),
                        reachable: reachability.results[config.id],
                        monitorEntry: monitor.entry(for: config.id),
                        picked: selectedIDs.contains(config.id),
                        onTogglePick: { togglePick(config) },
                        onConnect: { connect(config) },
                        onEdit: { onEditSession(config) },
                        onDuplicate: {
                            if let copy = sessionStore.duplicate(config.id) { onEditSession(copy) }
                        },
                        onDelete: { appState.deleteSession(config.id) },
                        onToggleFavorite: { sessionStore.toggleFavorite(config.id) }
                    )
                }
            }
            .padding(.horizontal, 14)
            // 顶部留出描边/阴影空间：贴边时选中描边会被 ScrollView 裁掉上沿
            .padding(.top, 10)
            .padding(.bottom, 12)
        }
    }

    // MARK: 统计行（常显：数量 + 全选 / 取消选择）

    private var statsBar: some View {
        HStack(spacing: 8) {
            Text(selectedIDs.isEmpty
                 ? "共 \(displayList.count) 台"
                 : "已选 \(selectedIDs.count) / \(displayList.count) 台")
                .font(.system(size: 10))
                .foregroundStyle(TermFlowPalette.textSecondary)
            if hiddenSelectedCount > 0 {
                Text("· 其中 \(hiddenSelectedCount) 台被筛选隐藏，批量操作仍会包含")
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.statusWarn)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            // 常显全选：不必先勾一台再找「全选」；范围是当前筛选 + 搜索结果
            Button("全选") {
                selectedIDs.formUnion(displayList.map(\.id))
            }
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(allVisiblePicked ? TermFlowPalette.textTertiary : TermFlowPalette.accent)
            .buttonStyle(.plain)
            .clickableCursor()
            .disabled(displayList.isEmpty || allVisiblePicked)
            .help("勾选当前筛选结果中的全部 \(displayList.count) 台")
            Button("取消选择") { selectedIDs.removeAll() }
                .font(.system(size: 10))
                .foregroundStyle(TermFlowPalette.textSecondary)
                .buttonStyle(.plain)
                .clickableCursor()
                .disabled(selectedIDs.isEmpty)
                .help("清空全部勾选（含被筛选隐藏的项）")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 14)
        .padding(.bottom, 6)
    }

    /// 当前筛选结果是否已全部勾选
    private var allVisiblePicked: Bool {
        !displayList.isEmpty && displayList.allSatisfy { selectedIDs.contains($0.id) }
    }

    /// 活跃会话（任一协议已连接 → 直接判在线，优先于探活）
    private func isLive(_ config: SessionConfig) -> Bool {
        appState.isConfigOnline(config.id)
    }

    private func togglePick(_ config: SessionConfig) {
        if selectedIDs.contains(config.id) {
            selectedIDs.remove(config.id)
        } else {
            selectedIDs.insert(config.id)
        }
    }

    private func connect(_ config: SessionConfig) {
        guard connectingID == nil else { return }
        connectingID = config.id
        onConnect(config)
        Task {
            try? await Task.sleep(for: .seconds(2))
            if connectingID == config.id { connectingID = nil }
        }
    }

    private var emptyState: some View {
        let searching = !searchText.trimmingCharacters(in: .whitespaces).isEmpty
        return VStack(spacing: 12) {
            Image(systemName: "server.rack")
                .font(.system(size: 34, weight: .light))
                .foregroundStyle(TermFlowPalette.textTertiary)
            Text(searching ? "没有匹配的服务器" : "还没有服务器")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(TermFlowPalette.textSecondary)
            Text(searching
                 ? "换个关键词，或清空上方搜索"
                 : "点击左侧「会话」标题旁的 + 新建（名称 / 主机 / 认证 / 跳板均可配置）")
                .font(.system(size: 11))
                .foregroundStyle(TermFlowPalette.textTertiary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// 行背景规则（复选选中 > 单击选中 > 悬停 > 透明；滚动行与吸右操作格共用）
enum ServerRowStyles {
    static func background(picked: Bool, selected: Bool, hovering: Bool) -> Color {
        if picked { return TermFlowPalette.accent.opacity(0.10) }
        if selected { return TermFlowPalette.rowSelected }
        if hovering { return TermFlowPalette.rowHover }
        return Color.clear
    }
}

// MARK: - 真实会话一级标签（状态色点 + 标题 + 独立关闭按钮）
// v0.10.1 修正：xmark 关闭按钮独立于切换按钮（原嵌套实现点击只会切换标签）。
// v0.11.0：激活标签常显关闭钮；非激活标签悬停显隐。

private struct RealSessionTab: View {
    @ObservedObject var session: TerminalSession
    let isActive: Bool
    let isBroadcasting: Bool
    let onSelect: () -> Void
    let onActivate: () -> Void
    let onClose: () -> Void
    let onNewSameLevel: () -> Void
    let onCloseOthers: () -> Void
    let onCloseServer: () -> Void
    let onToggleBroadcast: () -> Void

    var body: some View {
        TermFlowTab(
            title: session.config.displayName,
            leading: .dotSymbol(dot: dotColor, symbol: "terminal",
                                tint: isActive ? TermFlowPalette.textSecondary : TermFlowPalette.textTertiary),
            showsDragHandle: true,
            dragPayload: "termflow-tab:\(session.id.uuidString)",
            badge: "\(1 + session.panes.count)",
            accessorySymbol: isBroadcasting ? "dot.radiowaves.left.and.right" : nil,
            accessoryTint: TermFlowPalette.accent,
            accessoryHelp: "广播输入已开启",
            isActive: isActive,
            help: "\(statusText) · \(session.config.displayName)",
            closeHelp: "关闭会话",
            onSelect: onSelect,
            onClose: onClose
        ) {
            Button("激活此服务器") { onActivate() }
                .disabled(isActive)
            Divider()
            Button("新建普通终端") { onNewSameLevel() }
            Toggle("持久终端", isOn: .constant(false))
                .disabled(true)
            Divider()
            Toggle("广播输入", isOn: Binding(
                get: { isBroadcasting },
                set: { _ in onToggleBroadcast() }
            ))
            Divider()
            Button("复制连接信息") { copyConnectionInfo() }
            Button("关闭其他标签") { onCloseOthers() }
            Divider()
            Button("关闭服务器所有终端", role: .destructive) { onCloseServer() }
        }
    }

    private func copyConnectionInfo() {
        let config = session.config
        var text = "ssh \(config.username)@\(config.host)"
        if config.port != 22 { text += " -p \(config.port)" }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    private var dotColor: Color {
        switch session.phase {
        case .connected: return TermFlowPalette.statusOK
        case .connecting, .reconnecting: return TermFlowPalette.statusWarn
        case .failed: return TermFlowPalette.statusError
        case .idle, .closed: return TermFlowPalette.textTertiary
        }
    }

    private var statusText: String {
        switch session.phase {
        case .connected: return "在线"
        case .connecting: return "连接中"
        case .reconnecting: return "重连中"
        case .failed: return "失败"
        case .idle, .closed: return "离线"
        }
    }
}

// MARK: - 文件会话一级标签（Phase 4：SFTP 浏览器入口）

private struct FileSessionTab: View {
    @ObservedObject var session: SFTPSession
    let isActive: Bool
    let onSelect: () -> Void
    let onClose: () -> Void
    var body: some View {
        TermFlowTab(
            title: session.config.displayName,
            leading: .dotSymbol(dot: dotColor, symbol: "externaldrive.fill", tint: iconTint),
            showsDragHandle: true,
            dragPayload: "termflow-tab:\(session.id.uuidString)",
            isActive: isActive,
            help: "SFTP 文件管理 · \(session.config.displayName) · \(statusText)",
            closeHelp: "关闭文件会话",
            onSelect: onSelect,
            onClose: onClose
        ) {
            Button("关闭会话", role: .destructive, action: onClose)
        }
    }

    private var iconTint: Color {
        switch session.phase {
        case .connected: return TermFlowPalette.accent
        case .connecting: return TermFlowPalette.statusWarn
        case .failed: return TermFlowPalette.statusError
        case .idle, .closed: return TermFlowPalette.textTertiary
        }
    }

    private var dotColor: Color {
        switch session.phase {
        case .connected: return TermFlowPalette.statusOK
        case .connecting: return TermFlowPalette.statusWarn
        case .failed: return TermFlowPalette.statusError
        case .idle, .closed: return TermFlowPalette.textTertiary
        }
    }

    private var statusText: String {
        switch session.phase {
        case .connected: return "在线"
        case .connecting: return "连接中"
        case .failed: return "失败"
        case .idle, .closed: return "离线"
        }
    }
}

// MARK: - Phase 2 RDP 原生会话标签（一级标签行；FileSessionTab 同风格）

private struct RDPSessionTab: View {
    @ObservedObject var session: RDPNativeSession
    let isActive: Bool
    let onSelect: () -> Void
    let onClose: () -> Void
    var body: some View {
        TermFlowTab(
            title: session.config.displayName,
            leading: .dotSymbol(dot: dotColor, symbol: "display", tint: iconTint),
            showsDragHandle: true,
            dragPayload: "termflow-tab:\(session.id.uuidString)",
            isActive: isActive,
            help: "RDP 远程桌面 · \(session.config.displayName) · \(statusText)",
            closeHelp: "关闭远程桌面会话",
            onSelect: onSelect,
            onClose: onClose
        ) {
            Button("关闭会话", role: .destructive, action: onClose)
        }
    }

    private var iconTint: Color {
        switch session.phase {
        case .connected: return TermFlowPalette.accent
        case .preparing, .connecting: return TermFlowPalette.statusWarn
        case .failed: return TermFlowPalette.statusError
        case .disconnected: return TermFlowPalette.textTertiary
        }
    }

    private var dotColor: Color {
        switch session.phase {
        case .connected: return TermFlowPalette.statusOK
        case .preparing, .connecting: return TermFlowPalette.statusWarn
        case .failed: return TermFlowPalette.statusError
        case .disconnected: return TermFlowPalette.textTertiary
        }
    }

    private var statusText: String {
        switch session.phase {
        case .connected: return "在线"
        case .preparing: return "准备"
        case .connecting: return "连接中"
        case .failed: return "失败"
        case .disconnected: return "已断开"
        }
    }
}

// MARK: - VNC / Telnet / 串口一级标签（v0.33.0：与 RDP 同构）

private struct ProtocolSessionTab: View {
    let tab: OpenTab
    let isActive: Bool
    let onSelect: () -> Void
    let onClose: () -> Void

    var body: some View {
        TermFlowTab(
            title: tab.tabLabel,
            leading: .dotSymbol(dot: dotColor,
                                symbol: tab.systemImage ?? "terminal",
                                tint: iconTint),
            showsDragHandle: true,
            dragPayload: "termflow-tab:\(tab.id.uuidString)",
            isActive: isActive,
            help: "\(statusText) · \(tab.tabLabel)",
            closeHelp: "关闭会话",
            onSelect: onSelect,
            onClose: onClose
        ) {
            Button("关闭会话", role: .destructive, action: onClose)
        }
    }

    private var iconTint: Color {
        switch state {
        case .online: return TermFlowPalette.accent
        case .busy: return TermFlowPalette.statusWarn
        case .failed: return TermFlowPalette.statusError
        case .idle: return TermFlowPalette.textTertiary
        }
    }

    /// 与 SSH / RDP / 文件标签一致的在线状态点
    private var dotColor: Color {
        switch state {
        case .online: return TermFlowPalette.statusOK
        case .busy: return TermFlowPalette.statusWarn
        case .failed: return TermFlowPalette.statusError
        case .idle: return TermFlowPalette.textTertiary
        }
    }

    private var statusText: String {
        switch state {
        case .online: return "在线"
        case .busy: return "连接中"
        case .failed: return "连接失败"
        case .idle: return "离线"
        }
    }

    private enum State { case online, busy, failed, idle }

    private var state: State {
        switch tab {
        case .vnc(let model):
            switch model.phase {
            case .connected: return .online
            case .connecting: return .busy
            case .failed: return .failed
            case .disconnected: return .idle
            }
        case .telnet(let session):
            switch session.phase {
            case .connected: return .online
            case .connecting: return .busy
            case .failed: return .failed
            case .idle, .closed: return .idle
            }
        case .serial(let session):
            switch session.phase {
            case .connected: return .online
            case .connecting: return .busy
            case .failed: return .failed
            case .idle, .closed: return .idle
            }
        default:
            return .idle
        }
    }
}

// MARK: - 终端会话标签（点击切换会话；右键菜单：新开/关闭）
// v0.8.1 修正沿用：Menu+onTapGesture 会进入菜单跟踪态吞点击，故 Button 切换 + contextMenu 右键。
// v0.10.1 修正：关闭按钮从选择按钮 label 内部移出（嵌套 Button 命中不可靠），独立成按钮。

private struct TerminalTab<MenuContent: View>: View {
    let title: String
    let isActive: Bool
    let onSelect: () -> Void
    let onClose: (() -> Void)?
    @ViewBuilder let menu: () -> MenuContent

    var body: some View {
        TermFlowTab(
            title: title,
            isActive: isActive,
            help: title,
            onSelect: onSelect,
            onClose: onClose,
            menu: menu
        )
    }
}

// MARK: - 会话标签拖动落点（TF-SESSION-TAB-DRAG-REORDER）

private let tabDragPrefix = "termflow-tab:"

/// 单个标签的落点：拖到标签左半区 = 插到该标签之前；高亮左侧插入指示条。
private struct SessionTabDropTarget<Content: View>: View {
    let tabID: UUID
    let appState: AppState
    let content: Content
    @State private var isTargeted = false

    init(tabID: UUID, appState: AppState, @ViewBuilder content: () -> Content) {
        self.tabID = tabID
        self.appState = appState
        self.content = content()
    }

    var body: some View {
        content
            .onDrag {
                NSItemProvider(object: "\(tabDragPrefix)\(tabID.uuidString)" as NSString)
            }
            .overlay(alignment: .leading) {
                if isTargeted {
                    RoundedRectangle(cornerRadius: 1)
                        .fill(TermFlowPalette.accent)
                        .frame(width: 2)
                        .padding(.vertical, 5)
                        .offset(x: -1)
                }
            }
            .dropDestination(for: String.self) { items, _ in
                guard let raw = items.first, raw.hasPrefix(tabDragPrefix),
                      let movingID = UUID(uuidString: String(raw.dropFirst(tabDragPrefix.count)))
                else { return false }
                appState.moveTab(id: movingID, before: tabID)
                return true
            } isTargeted: { isTargeted = $0 }
    }
}

/// 标签行末尾的落点：拖到这里 = 移到最后一位。
private struct SessionTabEndDropTarget: View {
    let appState: AppState
    @State private var isTargeted = false

    var body: some View {
        Color.clear
            .frame(width: 18)
            .overlay(alignment: .leading) {
                if isTargeted {
                    RoundedRectangle(cornerRadius: 1)
                        .fill(TermFlowPalette.accent)
                        .frame(width: 2)
                        .padding(.vertical, 5)
                }
            }
            .dropDestination(for: String.self) { items, _ in
                guard let raw = items.first, raw.hasPrefix(tabDragPrefix),
                      let movingID = UUID(uuidString: String(raw.dropFirst(tabDragPrefix.count)))
                else { return false }
                appState.moveTabToEnd(id: movingID)
                return true
            } isTargeted: { isTargeted = $0 }
    }
}
