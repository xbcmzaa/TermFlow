import SwiftUI
import SwiftTerm

// MARK: - 真实终端宿主（Phase 3 / v0.10.0）
// SwiftTerm TerminalView ⇄ TerminalSession（v0.7 服务层复用）：
// - 输出：session.attachOutputSink(token:) → terminalView.feed（连接先于视图挂载时由 backlog 一次性 flush）
// - Surface 复用：dismantle 后 NSView 进入 TerminalSurfaceRegistry，切回原会话时原位接管
//   （保留 VT 网格/滚动历史）；每个 Surface 独立订阅 token，多窗口互不干扰
// - 输入：TerminalViewDelegate.send → session.send
// - 广播（v0.11.0；TF-BROADCAST-MULTISHELL 收敛为 Shell 级目标）：
//   键盘输入走同一个 `send(source:data:)` 入口 → 先写本 Shell，再按「已选广播目标」分发；
//   目标身份是 ShellID，不是标签/布局序号；来源 Shell 不会二次接收。
// - 尺寸：delegate.sizeChanged → session.resize（PTY 侧同步）
// - OSC 0/2：SwiftTerm 解析 → setTerminalTitle → session.setTitle（标签标题随远端变化）
// - OSC 7：SwiftTerm 解析 → hostCurrentDirectoryUpdate → session.setCurrentDirectory（SFTP/文件栏跟随）

    /// 真实终端格：SwiftTerm 宿主 + 连接状态浮层 + 补全弹窗。
    /// v0.27.2：移除原格内状态栏行（色点/标题/OSC7 目录/尺寸/主题菜单）——信息已由
    /// 二级标签（远端标题）与右键菜单（主题）承载，重复展示去掉。
struct RealTerminalPane: View {
    @ObservedObject var session: TerminalSession
    /// 广播调度（v0.11.0：输入同步）
    @ObservedObject var appState: AppState
    /// 恢复态主会话点击“连接”（startRestoredTerminal 原位重连；pane 不需要）
    var onConnectRestored: (() -> Void)?
    /// 终端获得键盘焦点时回调（多视图反向聚焦；标签路径不传）
    var onViewFocusGained: (() -> Void)? = nil
    @ObservedObject private var settings = TerminalSettings.shared
    /// 高亮规则变化时触发 updateNSView（桥内部按 revision 重建快照）
    @ObservedObject private var highlightRules = HighlightRulesStore.shared
    /// 跟随 macOS 系统外观时，系统切换需要重算终端主题
    @Environment(\.colorScheme) private var colorScheme
    /// 本格独立的补全控制器（P2：分屏/多服务器上下文隔离）
    @StateObject private var suggestion: SuggestionController
    /// 命令块引擎归属 Shell（同一 Shell 多视图共享）
    @ObservedObject private var commandBlocks: CommandBlockEngine
    /// 本地多行编辑器与折叠状态属于视图
    @StateObject private var editor = LocalCommandEditorModel()
    @StateObject private var fold = CommandBlockFoldController()
    @State private var showsCommandBlocks = false

    init(session: TerminalSession, appState: AppState, onConnectRestored: (() -> Void)? = nil,
         onViewFocusGained: (() -> Void)? = nil,
         suggestion: SuggestionController? = nil) {
        self.session = session
        self.appState = appState
        self.onConnectRestored = onConnectRestored
        self.onViewFocusGained = onViewFocusGained
        _commandBlocks = ObservedObject(wrappedValue: session.commandBlocks)
        // StateObject wrappedValue 为 autoclosure：首次 body 访问时才建控制器；
        // 测试可注入已呈现候选的实例（v0.27.3 弹窗挂载层级渲染回归测试），生产不传
        _suggestion = StateObject(wrappedValue: suggestion ?? SuggestionController(engine: .shared))
    }

    /// 生效主题：会话临时 > 服务器 > 全局
    private var effectiveTheme: TerminalTheme {
        settings.effectiveTheme(serverThemeID: session.config.themeID,
                                sessionOverrideID: session.themeOverrideID)
    }

    var body: some View {
        // 读取 colorScheme 触发系统外观变化时的重算（followSystem 模式）
        let _ = colorScheme
        ZStack {
            if showsCommandBlocks {
                CommandBlocksPaneView(
                    engine: commandBlocks,
                    fold: fold,
                    theme: effectiveTheme,
                    onShowTerminal: { showsCommandBlocks = false }
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                VStack(spacing: 0) {
                    // SwiftTerm 从视图左上角起笔，默认文本紧贴 pane 边缘。
                    // 内边距加在宿主上（而非外层 ZStack）：背景用当前主题色铺满避免色带，
                    // 补全弹窗与状态浮层仍以整个 pane 为锚点，不受内边距影响。
                    ZStack {
                        RealTerminalSurface(
                            session: session,
                            appState: appState,
                            settings: settings,
                            theme: effectiveTheme,
                            suggestionController: suggestion,
                            onViewFocusGained: onViewFocusGained
                        )
                        .padding(.horizontal, 14)
                        .background(Color(nsColor: effectiveTheme.nsBackgroundColor))
                        stateOverlay
                    }
                    if editorVisible {
                        CommandEditorBar(
                            model: editor,
                            theme: effectiveTheme,
                            isConnected: session.phase == .connected,
                            send: { bytes in session.send(bytes) },
                            onInterrupt: {
                                session.send([0x03])
                                editor.cancel()
                            },
                            onEndOfFile: { session.send([0x04]) },
                            onClearScreen: { session.send([0x0C]) }
                        )
                        .transition(.opacity)
                    }
                }
            }
        }
        // P2：补全弹窗（左上原点 overlay，不抢焦点；终端保持 first responder）。
        // v0.27.3 修复：overlay 必须挂在 ZStack（pane 全域坐标系）上——v0.27.2 删状态栏
        // 行重构时误把它挪进 ZStack 内部、挂在 stateOverlay 之后（.connected 时是
        // EmptyView，零尺寸宿主），锚点坐标系随之失效：控制器 isVisible=true、候选
        // 就绪，弹窗却不可见（用户实机 v0.27.2 仍不弹的根因；端到端测试只断言控制器
        // 状态，视图层挂载回归漏检——已补整格渲染差分回归测试）。
        .overlay(alignment: .topLeading) {
            if suggestion.isVisible, !showsCommandBlocks {
                CommandSuggestionPopup(controller: suggestion)
            }
        }
        .overlay(alignment: .topTrailing) {
            paneModeControls
        }
        .frame(minWidth: 240, minHeight: 120)
        .background(TermFlowPalette.terminalBackground)
        .onChange(of: editorVisible) { visible in
            if !visible { focusTerminalView() }
        }
        .onChange(of: showsCommandBlocks) { showing in
            if !showing {
                DispatchQueue.main.async { focusTerminalView() }
            }
        }
        .onAppear {
            let model = editor
            session.commandEditorInsertHandler = { [weak model] text in
                guard session.commandEditorEnabled, let model else { return false }
                model.insert(text)
                return true
            }
        }
        .onDisappear {
            session.commandEditorInsertHandler = nil
        }
    }

    /// 多行编辑器可见条件：连接中、用户已开启、Shell 不在执行命令、未进入备用屏
    private var editorVisible: Bool {
        !showsCommandBlocks
            && session.phase == .connected
            && session.commandEditorEnabled
            && !commandBlocks.isAlternateScreen
            && !commandBlocks.isCommandRunning
    }

    /// 右上角最小控件：终端/命令块切换、命令编辑开关（不占用终端布局）
    private var paneModeControls: some View {
        HStack(spacing: 4) {
            Button {
                showsCommandBlocks.toggle()
            } label: {
                Image(systemName: showsCommandBlocks ? "terminal" : "square.stack.3d.up")
                    .font(.system(size: 9.5, weight: .medium))
                    .frame(width: 18, height: 18)
            }
            .buttonStyle(.plain)
            .help(showsCommandBlocks ? "返回终端" : "查看命令块")
            .clickableCursor()

            Button {
                session.commandEditorEnabled.toggle()
            } label: {
                Image(systemName: session.commandEditorEnabled ? "text.append" : "text.alignleft")
                    .font(.system(size: 9.5, weight: .medium))
                    .frame(width: 18, height: 18)
            }
            .buttonStyle(.plain)
            .disabled(session.phase != .connected || showsCommandBlocks)
            .help(session.commandEditorEnabled
                  ? "关闭多行命令编辑（输入直接进入终端）"
                  : "开启多行命令编辑（Enter 执行整段，⇧Enter 换行）")
            .clickableCursor()
        }
        .foregroundStyle(session.commandEditorEnabled && !showsCommandBlocks
                         ? TermFlowPalette.accent : TermFlowPalette.textTertiary)
        .padding(.horizontal, 4)
        .padding(.vertical, 3)
        .background(Color(nsColor: effectiveTheme.nsBackgroundColor).opacity(0.85))
        .clipShape(RoundedRectangle(cornerRadius: 5))
        .overlay(
            RoundedRectangle(cornerRadius: 5)
                .stroke(TermFlowPalette.divider, lineWidth: 1)
        )
        .padding(6)
    }

    private func focusTerminalView() {
        guard !showsCommandBlocks,
              let view = TerminalSurfaceRegistry.shared.attachedView(for: session.id) else { return }
        view.window?.makeFirstResponder(view)
    }


    // MARK: 连接状态浮层（连接中/失败/恢复待连/已结束）

    @ViewBuilder
    private var stateOverlay: some View {
        switch session.phase {
        case .connected:
            // TF-CODE-QUALITY Phase 2：空闲自动断开预警（任意用户输入即取消）
            if let warning = session.idleWarningMessage {
                TermFlowStateCard(icon: "clock.badge.exclamationmark", tint: TermFlowPalette.statusWarn,
                          title: "空闲即将断开", detail: warning)
            } else {
                EmptyView()
            }
        case .connecting:
            TermFlowStateCard(icon: "hourglass", tint: TermFlowPalette.statusWarn,
                      title: "连接中", detail: "\(session.config.host):\(String(session.config.port))")
        case .reconnecting(let attempt):
            VStack(spacing: 10) {
                TermFlowStateCard(icon: "arrow.triangle.2.circlepath", tint: TermFlowPalette.statusWarn,
                          title: "重连中（第 \(attempt) 次）", detail: "\(session.config.host):\(String(session.config.port))")
                // TF-CODE-QUALITY Phase 2：用户可主动停止自动重连（之后可手动重连）
                TermFlowPrimaryButton("停止重连", controlSize: .small) {
                    session.stopReconnecting()
                }
            }
        case .failed(let message):
            VStack(spacing: 10) {
                TermFlowStateCard(icon: "exclamationmark.triangle", tint: TermFlowPalette.statusError,
                          title: "连接失败", detail: message)
                TermFlowPrimaryButton("重连", controlSize: .small) {
                    session.restart()
                }
            }
        case .idle:
            if session.isRestored {
                VStack(spacing: 10) {
                    TermFlowStateCard(icon: "clock.arrow.circlepath", tint: TermFlowPalette.textTertiary,
                              title: "会话已恢复（未连接）", detail: "点击连接重新建立 SSH 通道")
                    if let onConnectRestored {
                        TermFlowPrimaryButton("连接", controlSize: .small, action: onConnectRestored)
                    }
                }
            } else {
                EmptyView()
            }
        case .closed:
            // 空闲超时自动断开：给出明确原因与恢复入口；普通退出保持原样
            if let idleMessage = session.idleDisconnectedMessage {
                VStack(spacing: 10) {
                    TermFlowStateCard(icon: "moon.zzz", tint: TermFlowPalette.textTertiary,
                              title: "已自动断开", detail: idleMessage)
                    TermFlowPrimaryButton("重连", controlSize: .small) {
                        session.restart()
                    }
                }
            } else {
                TermFlowStateCard(icon: "checkmark.circle", tint: TermFlowPalette.textTertiary,
                          title: "会话已结束", detail: "远端 shell 已退出")
            }
        }
    }
}

// MARK: - SwiftTerm NSView 桥

struct RealTerminalSurface: NSViewRepresentable {
    let session: TerminalSession
    let appState: AppState
    @ObservedObject var settings: TerminalSettings
    let theme: TerminalTheme
    let suggestionController: SuggestionController
    /// 终端成为 first responder 时回调（多视图反向聚焦；single/标签路径不传）
    var onViewFocusGained: (() -> Void)? = nil

    func makeCoordinator() -> Coordinator {
        Coordinator(session: session, appState: appState, settings: settings,
                     theme: theme, suggestionController: suggestionController)
    }

    func makeNSView(context: Context) -> TerminalView {
        // Surface 复用（方案 A / A1）：同会话、未挂载、window == nil 的 NSView 原位接管，
        // 保留 VT 网格/滚动历史/备用屏状态；无可用 Surface 时才新建。
        let acquired = TerminalSurfaceRegistry.shared.acquire(session: session) {
            var options = TerminalOptions.default
            options.cursorStyle = CursorStyle(tagName: settings.swiftTermCursorStyle()) ?? .blinkBlock
            options.scrollback = settings.scrollbackLines   // v0.28.14：设置「终端 › 滚动」回滚行数
            // 以会话现有尺寸起步（减少新建 Surface 从 80×25 到实际尺寸的瞬时跳变）
            options.cols = max(1, session.columns)
            options.rows = max(1, session.rows)
            // TermFlowTerminalView：语义右键菜单（IP/URL/路径等）+ 命令补全键盘分流
            return TermFlowTerminalView(frame: .zero, font: settings.font, options: options)
        }
        let view = acquired.view
        context.coordinator.view = view
        context.coordinator.surfaceToken = acquired.token
        // 多视图反向聚焦：重绑统一刷新闭包（Surface 复用时闭包可能指向旧 Workspace）
        view.onFocusGained = onViewFocusGained
        // 复用/新建统一重绑：旧 Coordinator、Delegate、补全会话可能已随上次拆卸释放
        view.terminalDelegate = context.coordinator
        applyAppearance(to: view, coordinator: context.coordinator)
        // 补全接线（P2）：控制器拿到 view/session；buffer 变化驱动 refresh；输出打点驱动降级判活
        view.suggestionController = suggestionController
        suggestionController.attach(view: view, session: session)
        view.notifyUpdateChanges = true
        // 输出桥：按 Surface token 订阅（复用沿用原 token，只更新闭包；
        // backlog flush 由 TerminalSession 对首个订阅者负责）
        session.attachOutputSink(token: acquired.token) { [weak view, weak suggestionController] bytes in
            view?.feed(byteArray: bytes)
            // 补全判活打点：传包大小（小包=击键回显不重置空闲计时，大包=命令输出）
            suggestionController?.noteOutput(byteCount: bytes.count)
        }
        if acquired.reused {
            // 重绑后整屏重绘（颜色/字体/语义 provider 可能已变化）
            view.requestRedraw()
        }
        return view
    }

    func updateNSView(_ view: TerminalView, context: Context) {
        applyAppearance(to: view, coordinator: context.coordinator)
    }

    static func dismantleNSView(_ view: TerminalView, coordinator: Coordinator) {
        coordinator.view = nil
        // 挂起的 PTY resize 必须撤销：视图已拆卸，迟到的 changeSize 会改错远端尺寸
        coordinator.cancelPendingResize()
        // 关键（方案 A / A2）：这里不再 detach 输出订阅——Surface 进入 detached 池后
        // 仍持续接收输出以保活屏幕；订阅只在 Registry LRU 淘汰或会话关闭 purge 时移除。
        if let token = coordinator.surfaceToken {
            TerminalSurfaceRegistry.shared.markDetached(token: token)
        }
    }

    private func applyAppearance(to view: TerminalView, coordinator: Coordinator) {
        let font = NSFont(name: settings.fontName, size: settings.fontSize)
            ?? NSFont.monospacedSystemFont(ofSize: settings.fontSize, weight: .regular)
        view.font = font

        // ANSI 16 色 → SwiftTerm 自动生成 256 色扩展；TrueColor 由 SGR 38;2/48;2 直接处理
        view.installColors(theme.ansi.map {
            SwiftTerm.Color(red8: UInt16($0.r), green8: UInt16($0.g), blue8: UInt16($0.b))
        })

        view.nativeBackgroundColor = theme.nsBackgroundColor
        view.nativeForegroundColor = theme.nsForegroundColor
        view.caretColor = theme.nsCursorColor
        view.caretTextColor = theme.nsCursorTextColor
        view.selectedTextBackgroundColor = theme.nsSelectionColor
        view.selectedTextForegroundColor = theme.nsSelectionForegroundColor
        view.lineSpacing = max(0.9, min(1.8, settings.lineHeight))
        // URL 交互：悬停即高亮、单击打开（http/https 经 SwiftTerm 安全校验后直接放行）
        view.linkHighlightMode = .hover

        // 语义高亮桥：设置/主题变化时刷新识别快照；挂接/摘除 provider 由
        // TerminalView didSet 触发整屏重绘，配置变化时手动补一次重绘
        let bridge = coordinator.semanticBridge
        let configChanged = bridge.update(settings: settings, theme: theme)
        // 内置语义类别或用户规则任一启用时都挂接 provider
        let hasRules = !HighlightRulesStore.shared.enabledRules.isEmpty
        let provider: (any TerminalSemanticHighlightProvider)? =
            (settings.semanticHighlightEnabled || hasRules) ? bridge : nil
        if view.semanticHighlightProvider !== provider {
            view.semanticHighlightProvider = provider
        } else if configChanged {
            view.requestRedraw()
        }
    }

    // MARK: 委托桥

    @MainActor
    final class Coordinator: NSObject, TerminalViewDelegate {
        weak var view: TerminalView?
        /// 本 Surface 的输出订阅 token（makeNSView 分配；dismantle/purge 用）
        var surfaceToken: UUID?
        /// PTY 尺寸合并状态（见 scheduleResize）
        var pendingSize: (cols: Int, rows: Int)?
        var resizeTask: Task<Void, Never>?
        let session: TerminalSession
        let appState: AppState
        /// 补全控制器（rangeChanged → refresh 的桥）
        let suggestionController: SuggestionController
        /// 语义高亮桥（每格一份：开关/主题快照独立，缓存按配置版本隔离）
        let semanticBridge: SemanticHighlightBridge

        init(session: TerminalSession, appState: AppState,
             settings: TerminalSettings, theme: TerminalTheme,
             suggestionController: SuggestionController) {
            self.session = session
            self.appState = appState
            self.suggestionController = suggestionController
            self.semanticBridge = SemanticHighlightBridge(settings: settings, theme: theme)
        }

        nonisolated func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
            Task { @MainActor in
                self.scheduleResize(cols: newCols, rows: newRows)
            }
        }

        /// PTY 尺寸合并窗口（TF-SSH-MULTIVIEW Phase 3）
        ///
        /// 多视图下拖动分割线会连续产生几十次 layout 变化；每次都发 changeSize 会让远端
        /// shell 反复重排（卡顿 + 输出错位）。这里做 120ms 合并，只把最终尺寸推给 PTY。
        /// 0/负尺寸一律丢弃：某格被压到 0 宽时不能把远端 shell resize 成 0×0（会让
        /// readline/vi 进入异常状态，且无法自愈）。
        @MainActor
        private func scheduleResize(cols: Int, rows: Int) {
            guard cols > 0, rows > 0 else { return }
            guard pendingSize != nil || cols != session.columns || rows != session.rows else { return }
            pendingSize = (cols, rows)
            resizeTask?.cancel()
            resizeTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(120))
                guard !Task.isCancelled, let self, let size = self.pendingSize else { return }
                self.pendingSize = nil
                self.session.resize(cols: size.cols, rows: size.rows)
            }
        }

        /// Surface 拆卸时取消挂起的 resize：避免视图已离开却把尺寸推给 PTY（迟到回调）
        @MainActor
        func cancelPendingResize() {
            resizeTask?.cancel()
            resizeTask = nil
            pendingSize = nil
        }

        nonisolated func setTerminalTitle(source: TerminalView, title: String) {
            Task { @MainActor in
                self.session.setTitle(title)
            }
        }

        nonisolated func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {
            Task { @MainActor in
                self.session.setCurrentDirectory(directory)
            }
        }

        nonisolated func send(source: TerminalView, data: ArraySlice<UInt8>) {
            let bytes = Array(data)
            Task { @MainActor in
                self.session.send(bytes)
                // 广播（TF-CODE-QUALITY Phase 1）：来源 Shell → 所属 Workspace →
                // 该 Workspace 的广播分发（isEnabled / 目标判定在 manager 内部）
                if !bytes.isEmpty {
                    self.appState.broadcastInput(bytes, from: self.session.id)
                }
            }
        }

        nonisolated func scrolled(source: TerminalView, position: Double) {}

        nonisolated func rangeChanged(source: TerminalView, startY: Int, endY: Int) {
            // P2：buffer 变化（含键盘回显）驱动补全重建（控制器内部有频控/守卫）
            Task { @MainActor in
                self.suggestionController.refresh()
            }
        }
    }
}
