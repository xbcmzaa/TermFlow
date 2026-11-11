import SwiftUI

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
//   3) 广播输入：二级标签栏开关（appState.broadcastEnabled），输入经 SwiftTerm 委托同步到
//      所有已连接终端（RealTerminalHostView.send 桥）；
//   4) 激活标签常显关闭钮（inactive 悬停显隐）——Safari/VSCode 惯例，也便于键盘外操作。

struct TerminalWorkspaceView: View {
    @ObservedObject var context: WorkspaceContextModel
    /// v0.28.0：空态服务器列表数据源（无打开标签时中央区展示服务器列表）
    @ObservedObject var sessionStore: SessionStore
    @ObservedObject var appState: AppState
    var onNewSession: () -> Void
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

    var body: some View {
        VStack(spacing: 0) {
            // v0.28.5：无任何打开标签时隐藏一级标签行——整行只剩右侧「+ 新建会话」
            // 文字按钮，与下方服务器页头部的蓝色「新建会话」主按钮重复（用户反馈多余）
            if !realSessions.isEmpty || !fileSessions.isEmpty || !rdpSessions.isEmpty {
                serverTabs
            }
            if let real = activeRealSession {
                realPaneTabs(for: real)
                realPaneArea(for: real)
            } else if let files = activeFileSession {
                SFTPBrowserView(
                    session: files,
                    onConnectRestored: { appState.startRestoredFileBrowser(files) },
                    onFollowTerminalCWD: { terminalCWD(for: files.config.id) }
                )
            } else if let rdp = activeRDPSession {
                // Phase 2：RDP 原生 Tab（远程画面 + 状态条；键鼠直发）
                RDPWorkspaceView(session: rdp)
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
            if realSessions.contains(where: { $0.id == id })
                || fileSessions.contains(where: { $0.id == id })
                || rdpSessions.contains(where: { $0.id == id }) {
                context.activeServerID = id
                context.activeTerminalID = id
            }
        }
        .onAppear {
            // 启动恢复的工作区：已恢复的真实标签优先展示（RDP 不持久化，仅一致性保险）
            if context.activeServerID == nil, let id = appState.activeTabID,
               realSessions.contains(where: { $0.id == id })
                || fileSessions.contains(where: { $0.id == id })
                || rdpSessions.contains(where: { $0.id == id }) {
                context.activeServerID = id
                context.activeTerminalID = id
            }
        }
    }

    /// 同配置活跃终端的 OSC 7 目录（SFTP「跟随终端」用；跨面板联动）
    private func terminalCWD(for configID: UUID?) -> String? {
        appState.openTabs.compactMap { if case .terminal(let t) = $0 { return t } else { return nil } }
            .first { $0.config.id == configID && $0.currentDirectory != nil }?
            .currentDirectory
    }

    // MARK: 一级标签：真实终端 + 文件会话（§4.2：状态 = 色点 + 文字 + 关闭）

    private var serverTabs: some View {
        HStack(spacing: 2) {
            ForEach(realSessions) { session in
                RealSessionTab(
                    session: session,
                    isActive: session.id == context.activeServerID,
                    onSelect: {
                        context.activeServerID = session.id
                        context.activeTerminalID = session.id
                    },
                    onClose: {
                        appState.closeTab(id: session.id)
                        if context.activeServerID == session.id { context.activeServerID = nil }
                    },
                    onNewSameLevel: { appState.connect(session.config) }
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
            Spacer(minLength: 4)
            Button(action: onNewSession) {
                HStack(spacing: 3) {
                    Image(systemName: "plus")
                        .font(.system(size: 10, weight: .semibold))
                    Text("新建会话")
                        .font(.system(size: 11))
                }
                .foregroundStyle(TermFlowPalette.textSecondary)
                .padding(.horizontal, 8)
                .frame(height: 26)
            }
            .buttonStyle(.plain)
            .help("新建会话")
        }
        .padding(.horizontal, 8)
        .frame(height: 32)
        .background(TermFlowPalette.panelSubBackground)
        .overlay(alignment: .bottom) { Rectangle().fill(TermFlowPalette.divider).frame(height: 1) }
    }

    // MARK: 真实会话二级标签：主会话 + 分屏 pane（§4.3/§4.4）+ 广播开关

    /// 一个真实会话的所有 pane（主会话在前）
    private func allPanes(of session: TerminalSession) -> [TerminalSession] {
        [session] + session.panes
    }

    private func realPaneTabs(for session: TerminalSession) -> some View {
        HStack(spacing: 2) {
            ForEach(Array(allPanes(of: session).enumerated()), id: \.element.id) { index, pane in
                TerminalTab(
                    // v0.27.2：主格显示会话名/远端标题（OSC 0/2 上报后自动更新，如 root@host:~），
                    // 不再硬编码 "shell"；分屏格保留 shell 序号（同配置多格需可区分）
                    title: index == 0 ? pane.title : "shell \(index + 1)",
                    isActive: activePaneID(of: session) == pane.id,
                    onSelect: { context.activeTerminalID = pane.id },
                    onClose: {
                        if index == 0 {
                            appState.closeTab(id: session.id)
                            context.activeServerID = nil
                        } else {
                            appState.closePane(of: session, paneID: pane.id)
                            if context.activeTerminalID == pane.id { context.activeTerminalID = session.id }
                        }
                    },
                    menu: {
                        Button("新开同级会话") { appState.connect(session.config) }
                        Divider()
                        // v0.27.2：本会话临时主题（原终端格状态栏入口，随状态栏移除迁来）
                        Menu("本会话主题") {
                            Button("跟随服务器 / 全局") { pane.themeOverrideID = nil }
                            ForEach(TerminalTheme.builtins) { theme in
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
                        Button("关闭", role: .destructive) {
                            if index == 0 {
                                appState.closeTab(id: session.id)
                                context.activeServerID = nil
                            } else {
                                appState.closePane(of: session, paneID: pane.id)
                                if context.activeTerminalID == pane.id { context.activeTerminalID = session.id }
                            }
                        }
                    }
                )
            }
            // 新增分屏 pane（同一配置新开连接；最多 3 个附加格）
            Button {
                _ = appState.splitTerminal(session)
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.plain)
            .disabled(session.panes.count >= 3 || session.isEnded)
            .help(session.panes.count >= 3 ? "分屏已达上限（主会话 + 3 格）" : "新增分屏（同一服务器新开连接；≥3 格自动网格布局）")

            Spacer(minLength: 4)

            // 广播开关（§7.4：开启后本格输入同步发送到所有已连接终端，含各标签分屏 pane）
            Button {
                appState.broadcastEnabled.toggle()
            } label: {
                Image(systemName: "antenna.radiowaves.left.and.right")
                    .font(.system(size: 10))
                    .foregroundStyle(appState.broadcastEnabled ? TermFlowPalette.accent : TermFlowPalette.textTertiary)
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.plain)
            .help(appState.broadcastEnabled
                  ? "广播已开启：输入同步到所有已连接终端（再点关闭）"
                  : "开启广播：输入同步发送到所有已连接终端")

            // 已打开的 pane 总数徽标
            Text("\(allPanes(of: session).count) 格")
                .font(.system(size: 9, design: .monospaced))
                .foregroundStyle(TermFlowPalette.textTertiary)
                .padding(.trailing, 4)
        }
        .padding(.horizontal, 8)
        .frame(height: 30)
        .background(TermFlowPalette.panelBackground)
        .overlay(alignment: .bottom) { Rectangle().fill(TermFlowPalette.divider).frame(height: 1) }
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
        switch panes.count {
        case ...1:
            RealTerminalPane(session: session, appState: appState, onConnectRestored: {
                appState.startRestoredTerminal(session)
            })
        case 2:
            GeometryReader { geo in
                HStack(spacing: 0) {
                    paneView(panes[0], mainSession: session)
                        .frame(width: max(220, geo.size.width * hFraction))
                    TermFlowResizeDivider { delta in
                        hFraction = Self.clamp(hFraction + delta / max(geo.size.width, 1))
                    }
                    paneView(panes[1], mainSession: session)
                }
            }
        case 3:
            GeometryReader { geo in
                HStack(spacing: 0) {
                    paneView(panes[0], mainSession: session)
                        .frame(width: max(220, geo.size.width * mainFraction))
                    TermFlowResizeDivider { delta in
                        mainFraction = Self.clamp(mainFraction + delta / max(geo.size.width, 1))
                    }
                    VStack(spacing: 0) {
                        paneView(panes[1], mainSession: session)
                            .frame(height: max(90, geo.size.height * vFraction))
                        TermFlowResizeDivider(vertical: true) { delta in
                            vFraction = Self.clamp(vFraction + delta / max(geo.size.height, 1))
                        }
                        paneView(panes[2], mainSession: session)
                    }
                }
            }
        default:   // 4 格 = 2×2
            GeometryReader { geo in
                VStack(spacing: 0) {
                    HStack(spacing: 0) {
                        paneView(panes[0], mainSession: session)
                            .frame(width: geo.size.width * hFraction)
                        TermFlowResizeDivider { delta in
                            hFraction = Self.clamp(hFraction + delta / max(geo.size.width, 1))
                        }
                        paneView(panes[1], mainSession: session)
                    }
                    .frame(height: max(90, geo.size.height * rowFraction))
                    TermFlowResizeDivider(vertical: true) { delta in
                        rowFraction = Self.clamp(rowFraction + delta / max(geo.size.height, 1))
                    }
                    HStack(spacing: 0) {
                        paneView(panes[2], mainSession: session)
                            .frame(width: geo.size.width * hFraction)
                        TermFlowResizeDivider { delta in
                            hFraction = Self.clamp(hFraction + delta / max(geo.size.width, 1))
                        }
                        paneView(panes[3], mainSession: session)
                    }
                }
            }
        }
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
        ServerHubView(sessionStore: sessionStore,
                      appState: appState,
                      onNewSession: onNewSession,
                      onEditSession: onEditSession,
                      onConnect: onConnect)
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
    @ObservedObject var sessionStore: SessionStore
    @ObservedObject var appState: AppState
    var onNewSession: () -> Void
    var onEditSession: (SessionConfig) -> Void
    var onConnect: (SessionConfig) -> Void
    /// 出现时是否自动 TCP 探活（产品 true；离屏渲染测试传 false——测试不碰真实网络）
    var probeOnAppear: Bool = true

    @State private var searchText = ""
    @State private var connectingID: UUID?
    @State private var selectedIDs: Set<UUID> = []
    /// v0.28.7：单击选中的行（视觉高亮；连接改为双击/操作列按钮触发）
    @State private var selectedRowID: UUID?
    @StateObject private var reachability = ServerReachability()
    /// 手动刷新序列（触发重探）
    @State private var probeTick = 0

    private var filtered: [SessionConfig] {
        let keyword = searchText.trimmingCharacters(in: .whitespaces)
        guard !keyword.isEmpty else { return sessionStore.sessions }
        return sessionStore.sessions.filter {
            $0.name.localizedStandardContains(keyword)
                || $0.host.localizedStandardContains(keyword)
                || $0.username.localizedStandardContains(keyword)
                || $0.group.localizedStandardContains(keyword)
                || $0.note.localizedStandardContains(keyword)
        }
    }

    /// 展示顺序：收藏置顶 → 名称稳定排序
    private var displayList: [SessionConfig] {
        filtered.sorted {
            if $0.isFavorite != $1.isFavorite { return $0.isFavorite }
            return $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            statsBar
            if displayList.isEmpty {
                emptyState
            } else {
                table
            }
        }
        .background(TermFlowPalette.terminalBackground)
        .task(id: probeTick) {
            guard probeOnAppear else { return }
            reachability.probeAll(filtered)
        }
    }

    // MARK: 顶部状态行（未连接 + 搜索 + 新建）

    private var header: some View {
        HStack(spacing: 10) {
            HStack(spacing: 5) {
                Image(systemName: "antenna.radiowaves.left.and.right.slash")
                    .font(.system(size: 12))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                Text("未连接")
                    .font(.system(size: 11))
                    .foregroundStyle(TermFlowPalette.textTertiary)
            }
            Spacer()
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                TextField("搜索名称 / 主机 / 分组", text: $searchText)
                    .textFieldStyle(.plain)
                    .font(.system(size: 11))
                    .frame(width: 170)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(TermFlowPalette.divider))
            Button("新建会话", action: onNewSession)
                .buttonStyle(TermFlowPrimaryButtonStyle())
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
    }

    // MARK: 统计行（台数/已选 + 批量连接 + 探活刷新）

    private var statsBar: some View {
        HStack(spacing: 8) {
            Text("服务器 \(sessionStore.sessions.count) 台 · 已选 \(selectedIDs.count) 台")
                .font(.system(size: 10))
                .foregroundStyle(TermFlowPalette.textSecondary)
            Spacer()
            Button {
                probeTick += 1
                reachability.invalidate()
            } label: {
                Label("刷新状态", systemImage: "arrow.clockwise")
                    .font(.system(size: 10))
            }
            .controlSize(.small)
            .buttonStyle(.borderless)
            .foregroundStyle(TermFlowPalette.textSecondary)
            .help("重新探测全部服务器的端口可达性（TCP）")
            Button {
                let picked = displayList.filter { selectedIDs.contains($0.id) }
                for config in picked { selectedIDs.remove(config.id) }
                appState.connectBatch(picked)
            } label: {
                Label("批量连接", systemImage: "square.stack.3d.up")
                    .font(.system(size: 11, weight: .medium))
            }
            .buttonStyle(.bordered)
            .controlSize(.regular)
            .disabled(selectedIDs.isEmpty)
            .help(selectedIDs.isEmpty ? "勾选服务器后批量连接" : "连接选中的 \(selectedIDs.count) 台（凭据/密钥确认按各自流程）")
        }
        .padding(.horizontal, 14)
        .padding(.bottom, 8)
    }

    // MARK: 表格

    /// 基准列宽（v0.28.8 等比伸缩的基准；列宽调整时改 ServerColumnWidths）
    private static let columnBase = ServerColumnWidths()

    /// 按视口计算列宽：可用宽（视口 − 操作列 60 − 行左右内边距 24）宽于基准宽时，
    /// 复选框列外 11 列等比放大恰好铺满到操作列（空白分散到各列文字后）；不足时
    /// 保持基准宽参与横向滚动
    private func columnWidths(viewport: CGFloat) -> ServerColumnWidths {
        let available = viewport - 60 - 24
        let factor = (available - Self.columnBase.check) / Self.columnBase.scalableTotal
        return Self.columnBase.scaled(factor: factor)
    }

    private var table: some View {
        // v0.28.3：横向可滚——表格固定列宽不再向父级传播最小宽度需求，
        // 窄窗/左右栏展开时中央区不会被撑爆挤掉兄弟栏（布局协作：左右栏保持
        // 用户设定宽，表格内容在中央区内横向滚动）
        // v0.28.4：真实窗口（macOS 26 WindowGroup 宿主）下双轴 ScrollView 会把
        // 小于视口的内容垂直居中——用外层 GeometryReader 量视口高，内容
        // minHeight ≥ 视口高并顶部对齐根治（内容不小于视口 → 居中数学上不可能）。
        // v0.28.7：双轴拆为「垂直滚动（外）+ 横向滚动（内，前 12 列）+ 固定操作列（右）」
        // ——操作列不随横向滚动移动（Excel 冻结列式），任意窗口宽度下连接按钮始终
        // 可见；左右两块同在垂直滚动内容里 → 垂直天然同步；行高/表头高两侧一致对齐。
        // v0.28.8：宽窗「分割感」根治（用户截图反馈备注与操作列间大段空白带）——
        // 两种弹性方案实测均无效/治标：横向 ScrollView 沿滚动轴给内容无界提案，
        // maxWidth ∞ 弹性列不拉伸；即便定值 frame 强制拉伸，左对齐文字后仍是
        // 空白（弹性列无可见边界，视觉与空白带无异）。改为纯算术等比伸缩
        // （Finder 原生表格行为）：放得下时 11 列按富余等比变宽恰好铺满到
        // 操作列，空白分散各列；放不下时保持基准宽参与横滚。
        GeometryReader { geo in
            let widths = columnWidths(viewport: geo.size.width)
            ScrollView(.vertical) {
                HStack(spacing: 0) {
                    ScrollView(.horizontal) {
                        VStack(spacing: 0) {
                            headerScrollCells(widths: widths)
                            LazyVStack(spacing: 0) {
                                ForEach(displayList) { config in
                                    rowScrollCells(config, widths: widths)
                                }
                            }
                        }
                        .padding(.bottom, 10)
                        .frame(minHeight: geo.size.height, alignment: .top)
                        .frame(minWidth: geo.size.width - 60, alignment: .leading)
                    }
                    actionColumn
                }
            }
        }
    }

    /// 操作列表头（吸右固定区顶部格，与 headerScrollCells 同底色/同高/同底部分隔线）
    private var headerActionCell: some View {
        Text("操作")
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(TermFlowPalette.textTertiary)
            .frame(width: 60, height: 26, alignment: .center)
            .background(TermFlowPalette.panelSubBackground)
            .overlay(alignment: .bottom) { Rectangle().fill(TermFlowPalette.divider).frame(height: 1) }
    }

    /// 吸右操作列（固定 60pt：表头格 + 各行操作格 + 末尾补白）
    private var actionColumn: some View {
        VStack(spacing: 0) {
            headerActionCell
            LazyVStack(spacing: 0) {
                ForEach(displayList) { config in
                    rowActionCell(config)
                }
            }
            Spacer(minLength: 0)
        }
        .frame(width: 60)
        .background(TermFlowPalette.terminalBackground)
    }

    // MARK: 表头

    /// 横向滚动区表头（前 12 列；操作列表头在吸右固定区）
    /// v0.28.8：列宽经 columnWidths(viewport:) 等比伸缩——宽窗铺满到操作列
    private func headerScrollCells(widths: ServerColumnWidths) -> some View {
        HStack(spacing: 0) {
            headerCheck
            headerCell("名称", width: widths.name)
            headerCell("分组", width: widths.group)
            headerCell("协议", width: widths.proto)
            headerCell("主机", width: widths.host)
            headerCell("端口", width: widths.port)
            headerCell("用户", width: widths.user)
            headerCell("状态", width: widths.status)
            headerCell("CPU", width: widths.cpu)
            headerCell("内存", width: widths.mem)
            headerCell("标签", width: widths.tags)
            headerCell("备注", width: widths.note)
        }
        .padding(.horizontal, 12)
        .frame(height: 26)
        .background(TermFlowPalette.panelSubBackground)
        .overlay(alignment: .bottom) { Rectangle().fill(TermFlowPalette.divider).frame(height: 1) }
    }

    /// 表头复选框：全选/全不选（部分选中画「-」）
    private var headerCheck: some View {
        let allPicked = !displayList.isEmpty && selectedIDs.isSuperset(of: displayList.map(\.id))
        let somePicked = !selectedIDs.isEmpty && !allPicked
        return Button {
            if allPicked {
                selectedIDs.subtract(displayList.map(\.id))
            } else {
                selectedIDs.formUnion(displayList.map(\.id))
            }
        } label: {
            ZStack {
                RoundedRectangle(cornerRadius: 4)
                    .strokeBorder(allPicked ? TermFlowPalette.accent : TermFlowPalette.divider, lineWidth: 1)
                    .background(RoundedRectangle(cornerRadius: 4).fill(allPicked ? TermFlowPalette.accent : Color.clear))
                    .frame(width: 14, height: 14)
                if allPicked {
                    Image(systemName: "checkmark")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(.white)
                } else if somePicked {
                    Image(systemName: "minus")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(TermFlowPalette.accent)
                }
            }
        }
        .buttonStyle(.plain)
        .frame(width: 34)
        .help("全选 / 取消全选")
    }

    private func headerCell(_ title: String, width: CGFloat, align: TextAlignment = .leading) -> some View {
        Text(title)
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(TermFlowPalette.textTertiary)
            .frame(width: width, alignment: align == .center ? .center : .leading)
    }

    // MARK: 行（v0.28.7 拆为滚动行 + 吸右操作格；背景规则两侧一致保持视觉连续）

    /// 横向滚动区行（前 12 列）：单击选中 / 双击连接 / 右键菜单
    /// v0.28.8：列宽由 columnWidths(viewport:) 计算传入（宽窗等比铺满）
    private func rowScrollCells(_ config: SessionConfig, widths: ServerColumnWidths) -> some View {
        ServerRowScrollCells(
            config: config,
            widths: widths,
            picked: selectedIDs.contains(config.id),
            selected: selectedRowID == config.id,
            isLive: isLive(config),
            reachability: reachability.results[config.id],
            onTogglePick: { togglePick(config) },
            onSelectRow: { selectedRowID = config.id },
            onConnect: { connect(config) },
            onEdit: { onEditSession(config) },
            onDuplicate: {
                if let copy = sessionStore.duplicate(config.id) { onEditSession(copy) }
            },
            onDelete: { sessionStore.delete(id: config.id) },
            onToggleFavorite: { sessionStore.toggleFavorite(config.id) }
        )
    }

    /// 吸右操作格（固定列，不随横向滚动移动）：连接按钮 / 连接中转圈
    private func rowActionCell(_ config: SessionConfig) -> some View {
        ServerRowActionCell(
            config: config,
            picked: selectedIDs.contains(config.id),
            selected: selectedRowID == config.id,
            connecting: connectingID == config.id,
            onConnect: { connect(config) },
            onSelectRow: { selectedRowID = config.id }
        )
    }

    /// 活跃终端（同配置已连接 → 直接判在线，优先于探活）
    private func isLive(_ config: SessionConfig) -> Bool {
        appState.openTabs.contains {
            if case .terminal(let t) = $0, t.config.id == config.id, t.phase == .connected { return true }
            return false
        }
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
        VStack(spacing: 12) {
            Image(systemName: "server.rack")
                .font(.system(size: 34, weight: .light))
                .foregroundStyle(TermFlowPalette.textTertiary)
            Text(searchText.isEmpty ? "还没有服务器" : "没有匹配的服务器")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(TermFlowPalette.textSecondary)
            Text(searchText.isEmpty
                 ? "新建一个会话：名称 / 主机 / 认证 / 跳板均可配置"
                 : "换个关键词，或清空搜索")
                .font(.system(size: 11))
                .foregroundStyle(TermFlowPalette.textTertiary)
            if searchText.isEmpty {
                Button("新建会话", action: onNewSession)
                    .buttonStyle(TermFlowPrimaryButtonStyle())
                    .padding(.top, 2)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - 表格行（v0.28.2：参照参考图——橙色服务器图标/蓝色分组/状态点/规格缓存）

// MARK: - 表格行（v0.28.2：参照参考图——橙色服务器图标/蓝色分组/状态点/规格缓存；
// v0.28.5：OS 品牌徽标；v0.28.7 拆为滚动行 + 吸右操作格，行背景规则两侧一致保持视觉连续）

/// v0.28.8 表格列宽：基准宽 + 视口等比伸缩（Finder 原生表格行为）——
/// 放得下时复选框列外 11 列按富余等比变宽恰好铺满到操作列，空白分散到
/// 各列文字后，不出现集中于末列与操作列间的大段空白带；放不下时保持
/// 基准宽参与横向滚动。纯算术计算传入定值 frame(width:)——规避横向
/// ScrollView 无界提案下 maxWidth ∞ 弹性视图不拉伸的 SwiftUI 行为。
private struct ServerColumnWidths {
    var check: CGFloat = 34
    var name: CGFloat = 150
    var group: CGFloat = 110
    var proto: CGFloat = 54
    var host: CGFloat = 132
    var port: CGFloat = 52
    var user: CGFloat = 92
    var status: CGFloat = 74
    var cpu: CGFloat = 58
    var mem: CGFloat = 84
    var tags: CGFloat = 44
    var note: CGFloat = 130

    /// 可伸缩列宽合计（复选框列固定不缩放；视图内硬编码 34 与之对应）
    var scalableTotal: CGFloat { name + group + proto + host + port + user + status + cpu + mem + tags + note }

    /// 全列宽合计（不含行/表头左右内边距 24）
    var total: CGFloat { check + scalableTotal }

    /// 等比伸缩（factor < 1 时保持基准宽——窄窗不压缩列宽以保证可读性）
    func scaled(factor: CGFloat) -> ServerColumnWidths {
        let f = max(1, factor)
        var w = self
        w.name *= f; w.group *= f; w.proto *= f; w.host *= f; w.port *= f
        w.user *= f; w.status *= f; w.cpu *= f; w.mem *= f; w.tags *= f; w.note *= f
        return w
    }
}

/// 行背景规则（复选选中 > 单击选中 > 悬停 > 透明；滚动行与吸右操作格共用）
private enum ServerRowStyles {
    static func background(picked: Bool, selected: Bool, hovering: Bool) -> Color {
        if picked { return TermFlowPalette.accent.opacity(0.10) }
        if selected { return TermFlowPalette.rowSelected }
        if hovering { return TermFlowPalette.rowHover }
        return Color.clear
    }
}

/// 横向滚动区行（前 12 列）：单击选中 / 双击连接 / 右键菜单
private struct ServerRowScrollCells: View {
    let config: SessionConfig
    /// v0.28.8：列宽（等比伸缩后，由 ServerHubView 按视口计算传入）
    let widths: ServerColumnWidths
    let picked: Bool
    let selected: Bool
    let isLive: Bool
    let reachability: Bool?
    var onTogglePick: () -> Void
    var onSelectRow: () -> Void
    var onConnect: () -> Void
    var onEdit: () -> Void
    var onDuplicate: () -> Void
    var onDelete: () -> Void
    var onToggleFavorite: () -> Void
    @State private var hovering = false

    /// 状态列：(颜色, 文字)——活跃连接 > 探活结果 > 探测中
    private var status: (color: Color, text: String) {
        if isLive { return (TermFlowPalette.statusOK, "在线") }
        if let reachable = reachability {
            return reachable ? (TermFlowPalette.statusOK, "在线")
                             : (TermFlowPalette.textTertiary, "不可达")
        }
        return (TermFlowPalette.statusWarn, "探测中")
    }

    var body: some View {
        HStack(spacing: 0) {
            checkBox
            cell(nameCell, width: widths.name)
            cell(groupCell, width: widths.group)
            cell(
                Text(config.proto.label)
                    .foregroundStyle(TermFlowPalette.textPrimary), width: widths.proto
            )
            cell(
                Text(config.host)
                    .foregroundStyle(TermFlowPalette.textPrimary), width: widths.host
            )
            cell(
                Text(String(config.port))
                    .foregroundStyle(TermFlowPalette.textPrimary), width: widths.port
            )
            cell(
                HStack(spacing: 3) {
                    Image(systemName: "person.crop.circle")
                        .font(.system(size: 9))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                    Text(config.username.isEmpty ? "—" : config.username)
                        .foregroundStyle(TermFlowPalette.textPrimary)
                }, width: widths.user
            )
            cell(statusCell, width: widths.status)
            cell(
                Text(config.cpuCores.map { "\($0) 核" } ?? "—")
                    .foregroundStyle(config.cpuCores == nil ? TermFlowPalette.textTertiary : TermFlowPalette.textPrimary), width: widths.cpu
            )
            cell(
                Text(config.memTotalBytes.map { MonitorFormatting.bytesText($0) } ?? "—")
                    .foregroundStyle(config.memTotalBytes == nil ? TermFlowPalette.textTertiary : TermFlowPalette.textPrimary), width: widths.mem
            )
            cell(
                Text("—")
                    .foregroundStyle(TermFlowPalette.textTertiary), width: widths.tags
            )
            cell(
                Text(config.note.isEmpty ? "—" : config.note)
                    .foregroundStyle(config.note.isEmpty ? TermFlowPalette.textTertiary : TermFlowPalette.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.tail), width: widths.note
            )
        }
        .padding(.horizontal, 12)
        .frame(height: 40)
        .background(ServerRowStyles.background(picked: picked, selected: selected, hovering: hovering))
        .contentShape(Rectangle())
        // v0.28.7：双击手势在前、单击在后（SwiftUI 官方模式：双击不误触单击）——
        // 单击 = 选中高亮；双击 = 连接
        .onTapGesture(count: 2) { onConnect() }
        .onTapGesture { onSelectRow() }
        .onHover { hovering = $0 }
        .contextMenu {
            Button("连接") { onConnect() }
            Button("编辑…") { onEdit() }
            Button(config.isFavorite ? "取消收藏" : "收藏") { onToggleFavorite() }
            Button("复制会话…") { onDuplicate() }
            Divider()
            Button("删除", role: .destructive) { onDelete() }
        }
        .help("单击选中，双击连接；右侧操作列可直接连接；右键编辑/收藏/复制/删除")
    }

    private var checkBox: some View {
        Button(action: onTogglePick) {
            ZStack {
                RoundedRectangle(cornerRadius: 4)
                    .strokeBorder(picked ? TermFlowPalette.accent : TermFlowPalette.divider, lineWidth: 1)
                    .background(RoundedRectangle(cornerRadius: 4).fill(picked ? TermFlowPalette.accent : Color.clear))
                    .frame(width: 14, height: 14)
                if picked {
                    Image(systemName: "checkmark")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(.white)
                }
            }
        }
        .buttonStyle(.plain)
        .frame(width: 34)
        .help("勾选加入批量连接")
    }

    /// 名称列：OS 品牌徽标 + 名称（收藏星标）
    /// v0.28.5：按操作系统展示对应图标（监控采集 osName 回写；RDP 无采集按协议推断 Windows；
    /// 未连接过且非 RDP → 橙色 server.rack）
    private var nameCell: some View {
        HStack(spacing: 6) {
            OSBrandBadge(kind: OSBrand.detect(osName: config.osName, proto: config.proto))
                .help(config.osName ?? OSBrand.detect(osName: config.osName, proto: config.proto).label)
            Text(config.displayName)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(TermFlowPalette.textPrimary)
                .lineLimit(1)
            if config.isFavorite {
                Image(systemName: "star.fill")
                    .font(.system(size: 8))
                    .foregroundStyle(TermFlowPalette.statusWarn)
            }
        }
    }

    /// 分组列：蓝色文件夹图标 + 蓝字
    private var groupCell: some View {
        HStack(spacing: 3) {
            Image(systemName: "folder")
                .font(.system(size: 9))
                .foregroundStyle(TermFlowPalette.accent)
            Text(config.group.trimmingCharacters(in: .whitespaces).isEmpty
                 ? ConnectionsPane.ungroupedLabel : config.group)
                .foregroundStyle(TermFlowPalette.accent)
                .lineLimit(1)
        }
    }

    private var statusCell: some View {
        HStack(spacing: 4) {
            if isLive || reachability != nil {
                Circle().fill(status.color).frame(width: 6, height: 6)
            } else {
                ProgressView().controlSize(.mini).frame(width: 6)
            }
            Text(status.text)
                .foregroundStyle(status.color == TermFlowPalette.textTertiary
                                 ? TermFlowPalette.textTertiary : status.color)
        }
    }

    private func cell<Content: View>(_ content: Content, width: CGFloat) -> some View {
        content
            .font(.system(size: 10))
            .frame(width: width, alignment: .leading)
            .lineLimit(1)
    }
}

/// 吸右操作格（固定列，不随横向滚动移动）：连接按钮 / 连接中转圈。
/// 单击选中、双击连接与滚动行一致；行背景同规则保持视觉连续
private struct ServerRowActionCell: View {
    let config: SessionConfig
    let picked: Bool
    let selected: Bool
    let connecting: Bool
    var onConnect: () -> Void
    var onSelectRow: () -> Void
    @State private var hovering = false

    var body: some View {
        Group {
            if connecting {
                HStack(spacing: 4) {
                    ProgressView().controlSize(.small)
                    Text("连接中")
                        .font(.system(size: 9))
                        .foregroundStyle(TermFlowPalette.accent)
                }
            } else {
                Button("连接", action: onConnect)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(TermFlowPalette.accent)
                    .buttonStyle(.plain)
            }
        }
        .frame(width: 60, height: 40)
        .background(ServerRowStyles.background(picked: picked, selected: selected, hovering: hovering))
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { onConnect() }
        .onTapGesture { onSelectRow() }
        .onHover { hovering = $0 }
        .help(connecting ? "连接中…" : "连接「\(config.displayName)」（双击行同样可连）")
    }
}

// MARK: - 真实会话一级标签（状态色点 + 标题 + 独立关闭按钮）
// v0.10.1 修正：xmark 关闭按钮独立于切换按钮（原嵌套实现点击只会切换标签）。
// v0.11.0：激活标签常显关闭钮；非激活标签悬停显隐。

private struct RealSessionTab: View {
    @ObservedObject var session: TerminalSession
    let isActive: Bool
    let onSelect: () -> Void
    let onClose: () -> Void
    let onNewSameLevel: () -> Void
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 4) {
            Button(action: onSelect) {
                HStack(spacing: 6) {
                    Circle().fill(dotColor).frame(width: 6, height: 6)
                    Text(session.title)
                        .font(.system(size: 11, weight: isActive ? .semibold : .regular))
                        .lineLimit(1)
                    Text(session.config.host)
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                        .lineLimit(1)
                }
                .foregroundStyle(TermFlowPalette.textPrimary)
                .padding(.leading, 10)
                .frame(height: 26)
            }
            .buttonStyle(.plain)

            // 独立关闭按钮：激活常显、非激活悬停显（点击即关，与切换互不吞事件）
            Button(action: onClose) {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                    .frame(width: 20, height: 20)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .opacity(isActive || hovering ? 1 : 0)
            .disabled(!(isActive || hovering))
            .padding(.trailing, 6)
            .help("关闭会话")
        }
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(isActive ? TermFlowPalette.panelBackground : (hovering ? TermFlowPalette.rowHover : Color.clear))
        )
        .overlay(alignment: .top) {
            if isActive {
                RoundedRectangle(cornerRadius: 1).fill(TermFlowPalette.accent).frame(height: 2)
                    .padding(.horizontal, 6)
            }
        }
        .onHover { hovering = $0 }
        .help("\(statusText) · \(session.config.displayName)")
        .contextMenu {
            Button("新开同级会话", action: onNewSameLevel)
            Divider()
            Button("关闭会话", role: .destructive, action: onClose)
        }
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
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 4) {
            Button(action: onSelect) {
                HStack(spacing: 6) {
                    Image(systemName: "externaldrive.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(iconTint)
                    Text(session.config.name.isEmpty ? "文件" : "文件 · \(session.config.name)")
                        .font(.system(size: 11, weight: isActive ? .semibold : .regular))
                        .lineLimit(1)
                    Text(session.config.host)
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                        .lineLimit(1)
                }
                .foregroundStyle(TermFlowPalette.textPrimary)
                .padding(.leading, 10)
                .frame(height: 26)
            }
            .buttonStyle(.plain)

            Button(action: onClose) {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                    .frame(width: 20, height: 20)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .opacity(isActive || hovering ? 1 : 0)
            .disabled(!(isActive || hovering))
            .padding(.trailing, 6)
            .help("关闭文件会话")
        }
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(isActive ? TermFlowPalette.panelBackground : (hovering ? TermFlowPalette.rowHover : Color.clear))
        )
        .overlay(alignment: .top) {
            if isActive {
                RoundedRectangle(cornerRadius: 1).fill(TermFlowPalette.accent).frame(height: 2)
                    .padding(.horizontal, 6)
            }
        }
        .onHover { hovering = $0 }
        .help("SFTP 文件管理 · \(session.config.displayName) · \(statusText)")
        .contextMenu {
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
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 4) {
            Button(action: onSelect) {
                HStack(spacing: 6) {
                    Image(systemName: "rectangle.on.rectangle")
                        .font(.system(size: 10))
                        .foregroundStyle(iconTint)
                    Text(session.config.name.isEmpty ? "远程桌面" : "远程桌面 · \(session.config.name)")
                        .font(.system(size: 11, weight: isActive ? .semibold : .regular))
                        .lineLimit(1)
                    Text(session.config.host)
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                        .lineLimit(1)
                }
                .foregroundStyle(TermFlowPalette.textPrimary)
                .padding(.leading, 10)
                .frame(height: 26)
            }
            .buttonStyle(.plain)

            Button(action: onClose) {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                    .frame(width: 20, height: 20)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .opacity(isActive || hovering ? 1 : 0)
            .disabled(!(isActive || hovering))
            .padding(.trailing, 6)
            .help("关闭远程桌面会话")
        }
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(isActive ? TermFlowPalette.panelBackground : (hovering ? TermFlowPalette.rowHover : Color.clear))
        )
        .overlay(alignment: .top) {
            if isActive {
                RoundedRectangle(cornerRadius: 1).fill(TermFlowPalette.accent).frame(height: 2)
                    .padding(.horizontal, 6)
            }
        }
        .onHover { hovering = $0 }
        .help("RDP 远程桌面 · \(session.config.displayName) · \(statusText)")
        .contextMenu {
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

// MARK: - 终端会话标签（点击切换会话；右键菜单：新开/关闭）
// v0.8.1 修正沿用：Menu+onTapGesture 会进入菜单跟踪态吞点击，故 Button 切换 + contextMenu 右键。
// v0.10.1 修正：关闭按钮从选择按钮 label 内部移出（嵌套 Button 命中不可靠），独立成按钮。

private struct TerminalTab<MenuContent: View>: View {
    let title: String
    let isActive: Bool
    let onSelect: () -> Void
    let onClose: (() -> Void)?
    @ViewBuilder let menu: () -> MenuContent
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 2) {
            Button(action: onSelect) {
                Text(title)
                    .font(.system(size: 11, weight: isActive ? .semibold : .regular))
                    .lineLimit(1)
                    .foregroundStyle(isActive ? TermFlowPalette.textPrimary : TermFlowPalette.textSecondary)
                    .padding(.leading, 10)
                    .frame(height: 24)
            }
            .buttonStyle(.plain)

            if let onClose {
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 7, weight: .bold))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                }
                .buttonStyle(.plain)
                .opacity(isActive || hovering ? 1 : 0)
                .disabled(!(isActive || hovering))
                .padding(.trailing, 6)
                .help("关闭")
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(isActive ? TermFlowPalette.rowSelected : (hovering ? TermFlowPalette.rowHover : Color.clear))
        )
        .contextMenu { menu() }
        .onHover { hovering = $0 }
        .help(title)
    }
}
