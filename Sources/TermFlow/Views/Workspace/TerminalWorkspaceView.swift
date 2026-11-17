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

// MARK: - 中央 Terminal Workspace（V2.0 §4.2）
// 服务器连接标签（§4.2）→ 终端会话标签（§4.3）→ 分屏容器（§4.4）→ 快捷命令栏（§4.8）
// Phase 3（v0.10.0）：真实终端会话（AppState.openTabs + SwiftTerm）；
//   真实会话 = 一级"服务器"标签，其分屏 pane 映射为二级终端标签。
// v0.10.1：关闭按钮独立成真按钮；中央区 Mock 演示移除（空态引导）。
// v0.11.0（Phase 4 / 收尾轮）：
//   1) 文件标签（OpenTab.files）入一级标签行，中央区切换为 SFTP 浏览器（SFTPBrowserView）；
//   2) 多层分屏：pane≥3 起自动网格布局（3 格=主格+右列上下分；4 格=2×2），分隔条可拖拽；
//   3) 广播输入：appState.broadcastEnabled 控制，输入经 SwiftTerm 委托同步到所有已连接
//      终端（RealTerminalHostView.send 桥）；二级标签栏的广播图标已移除
//   4) 激活标签常显关闭钮（inactive 悬停显隐）——Safari/VSCode 惯例，也便于键盘外操作。

struct TerminalWorkspaceView: View {
    @ObservedObject var context: WorkspaceContextModel
    /// v0.28.0：空态服务器列表数据源（无打开标签时中央区展示服务器列表）
    @ObservedObject var sessionStore: SessionStore
    /// v0.28.64：命令库（SSH 终端底部快捷命令栏 + 命令管理）
    @ObservedObject var snippetStore: SnippetStore
    @ObservedObject var appState: AppState
    /// v0.28.0：空态服务器列表的编辑入口（右键菜单）
    var onEditSession: (SessionConfig) -> Void
    /// v0.28.0：空态服务器列表点击连接（凭据缺失弹输入框，TOFU 首连弹确认）
    var onConnect: (SessionConfig) -> Void
    /// 填入当前激活终端（真实优先；不带换行，回车才执行 §7.5）。返回 false = 无可用终端
    /// （v0.28.9：快捷命令栏移除后由命令面板 ⌘K 片段填入使用）
    var fillActiveTerminal: (_ name: String, _ command: String) -> Bool
    // MARK: 分屏布局状态（工作区级；不持久化——跨启动恢复为等分，与 v0.7 口径一致）

    /// 2 格：左右占比
    @State private var hFraction: CGFloat = 0.5
    /// 3/4 格：左列（上半行）占比
    @State private var mainFraction: CGFloat = 0.55
    /// 3 格：右列上下占比
    @State private var vFraction: CGFloat = 0.5
    /// 4 格：行占比
    @State private var rowFraction: CGFloat = 0.5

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
            if !realSessions.isEmpty || !fileSessions.isEmpty || !rdpSessions.isEmpty
                || !rawTabs.isEmpty || !vncTabs.isEmpty {
                serverTabs
            }
            if let real = activeRealSession {
                realPaneTabs(for: real)
                realPaneArea(for: real)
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
                    onRevealInTerminal: { sendCD($0, for: files.config.id) }
                )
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
                                 onToggleDetached: { appState.detachVNCTab(model: model) })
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
            }
        }
        .onAppear {
            // 启动恢复的工作区：已恢复的真实标签优先展示（RDP/VNC/Telnet/串口不持久化，仅一致性保险）
            if context.activeServerID == nil, let id = appState.activeTabID,
               appState.openTabs.contains(where: { $0.id == id }) {
                context.activeServerID = id
                context.activeTerminalID = id
            }
        }
        // v0.37.0：⌘K / ⌘⇧P 统一由 MainWorkspaceView 监听（全局唯一分发点），本视图不再判断工作区
    }

    /// 同配置活跃终端的 OSC 7 目录（SFTP「跟随终端」用；跨面板联动）
    private func terminalCWD(for configID: UUID?) -> String? {
        appState.openTabs.compactMap { if case .terminal(let t) = $0 { return t } else { return nil } }
            .first { $0.config.id == configID && $0.currentDirectory != nil }?
            .currentDirectory
    }

    /// 在活跃 SSH 终端执行 cd（SFTP 双击目录同步；路径按 POSIX 单引号转义）
    private func sendCD(_ path: String, for configID: UUID?) -> Bool {
        let target = appState.openTabs
            .compactMap { if case .terminal(let t) = $0 { return t } else { return nil } }
            .first { $0.config.id == configID && $0.phase == .connected }
        guard let target else { return false }
        let escaped = path.replacingOccurrences(of: "'", with: "'\\''")
        target.send(Array("cd '\(escaped)'\n".utf8))
        return true
    }

    // MARK: 一级标签：真实终端 + 文件会话（§4.2：状态 = 色点 + 文字 + 关闭）

    private var serverTabs: some View {
        HStack(spacing: 2) {
            ForEach(realSessions) { session in
                RealSessionTab(
                    session: session,
                    isActive: session.id == context.activeServerID,
                    isBroadcasting: appState.broadcastEnabled,
                    onSelect: {
                        context.activeServerID = session.id
                        context.activeTerminalID = session.id
                    },
                    onActivate: {
                        appState.activeTabID = session.id
                        context.activeServerID = session.id
                        context.activeTerminalID = session.id
                    },
                    onClose: {
                        appState.closeTab(id: session.id)
                        if context.activeServerID == session.id { context.activeServerID = nil }
                    },
                    onNewSameLevel: { appState.connect(session.config) },
                    onCloseOthers: { appState.closeOtherTabs(keeping: session.id) },
                    onCloseServer: { appState.closeTerminalTabs(forConfig: session.config.id) },
                    onToggleBroadcast: { appState.toggleBroadcastInput() }
                )
            }
            ForEach(fileSessions) { session in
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
            }
            // v0.28.19：RDP 原生 Tab 入标签行（Phase 2 接线遗漏——RDPSessionTab 视图
            // 已就位但未在 serverTabs 渲染，导致连接成功后标签也不出现）
            ForEach(rdpSessions) { session in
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
            }
            // v0.33.0：VNC / Telnet / 串口一律作为工作区一级标签
            ForEach(vncTabs + rawTabs) { tab in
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
        .padding(.horizontal, 8)
        // 一行标签必须撑满并左对齐：移除右侧「新建会话」按钮后 HStack 变成固有宽度，
        // 会被外层 VStack 居中（用户反馈「会话框集体跑到右边」）
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(height: 32)
        .background(TermFlowPalette.panelBackground)
        .overlay(alignment: .bottom) { Rectangle().fill(TermFlowPalette.divider).frame(height: 1) }
    }

    // MARK: 真实会话二级标签：主会话 + 分屏 pane（§4.3/§4.4）+ 广播开关

    /// 一个真实会话的所有 pane（主会话在前）
    private func allPanes(of session: TerminalSession) -> [TerminalSession] {
        [session] + session.panes
    }

    private func realPaneTabs(for session: TerminalSession) -> some View {
        RealPaneTabs(session: session, context: context, appState: appState)
    }

    private func activePaneID(of session: TerminalSession) -> UUID {
        if let id = context.activeTerminalID, allPanes(of: session).contains(where: { $0.id == id }) {
            return id
        }
        return session.id
    }

    // MARK: 多层分屏容器（v0.11.0：1 格直铺 / 2 格左右 / 3 格主+右列 / 4 格 2×2；分隔条可拖拽）

    @ViewBuilder
    private func realPaneArea(for session: TerminalSession) -> some View {
        let panes = allPanes(of: session)
        let activeID = activePaneID(of: session)
        let pane = panes.first { $0.id == activeID } ?? session
        // 每块 pane 独立身份：切换 shell 时必须重建 NSViewRepresentable，
        // 否则 SwiftUI 会复用同一 TerminalView/Coordinator（显示与输入串到上一个 shell）
        paneView(pane, mainSession: session)
            .id(pane.id)
    }

    /// pane 内容：主会话带恢复连接按钮；分屏 pane 独立会话
    private func paneView(_ pane: TerminalSession, mainSession: TerminalSession) -> some View {
        RealTerminalPane(session: pane, appState: appState, onConnectRestored: pane.id == mainSession.id ? {
            appState.startRestoredTerminal(mainSession)
        } : nil)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private static func clamp(_ f: CGFloat) -> CGFloat { min(0.8, max(0.2, f)) }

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

    private var panes: [TerminalSession] { [session] + session.panes }

    private var activePaneID: UUID {
        if let id = context.activeTerminalID, panes.contains(where: { $0.id == id }) { return id }
        return session.id
    }

    var body: some View {
        HStack(spacing: 2) {
            ForEach(Array(panes.enumerated()), id: \.element.id) { index, pane in
                TerminalTab(
                    title: "shell\(index + 1)",
                    isActive: activePaneID == pane.id,
                    onSelect: { context.activeTerminalID = pane.id },
                    onClose: { close(pane, index: index) },
                    menu: { menu(for: pane, index: index) }
                )
            }
            TermFlowIconButton(
                systemImage: "plus",
                help: session.panes.count >= 3
                    ? "已达上限（主会话 + 3 个 shell）"
                    : "新建 shell（同一服务器新开连接）"
            ) {
                if appState.splitTerminal(session), let newPane = session.panes.last {
                    context.activeTerminalID = newPane.id
                }
            }
            .disabled(session.panes.count >= 3 || session.isEnded)

            Spacer(minLength: 4)
        }
        .padding(.horizontal, 8)
        .frame(height: 30)
        .background(TermFlowPalette.panelBackground)
        .overlay(alignment: .bottom) { Rectangle().fill(TermFlowPalette.divider).frame(height: 1) }
    }

    private func close(_ pane: TerminalSession, index: Int) {
        if index == 0 {
            appState.closeTab(id: session.id)
            context.activeServerID = nil
        } else {
            appState.closePane(of: session, paneID: pane.id)
            if context.activeTerminalID == pane.id { context.activeTerminalID = session.id }
        }
    }

    @ViewBuilder
    private func menu(for pane: TerminalSession, index: Int) -> some View {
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
        Button("关闭", role: .destructive) { close(pane, index: index) }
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
        .background(TermFlowPalette.terminalBackground)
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
            TermFlowSegmentedPicker(items: ServerHubViewMode.allCases,
                                    selection: $viewMode,
                                    title: { $0.title },
                                    icon: { $0.icon },
                                    // 选中项保持主文字色（黑），不用强调蓝：这是模式切换，不是主操作
                                    selectedTint: { _ in TermFlowPalette.textPrimary },
                                    // 与运维页签同一套液态玻璃：按住/拖动时才浮起透镜
                                    glass: true)
                .frame(width: 122)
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
            .controlSize(.regular)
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
                        onDelete: { sessionStore.delete(id: config.id) },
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
                        onDelete: { sessionStore.delete(id: config.id) },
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
