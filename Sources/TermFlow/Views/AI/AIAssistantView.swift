import SwiftUI
import AppKit

// MARK: - AI 助手页面
//
// 结构（对齐产品截图）：顶部工具条（历史 / 状态胶囊 / 新建 / 展开 / 关闭）
// → 消息区（空状态为问候 + 快捷提问）→ 任务执行面板 → 上下文状态条 → 输入卡片。
// 对话状态来自 AppState.aiAssistant（应用级）；工具执行经 AIOpsCoordinator 网关。

struct AIAssistantView: View {
    @ObservedObject var store: AIAssistantStore
    @ObservedObject var providers: AIProviderStore
    /// 只用于读取会话库与在线状态；不因活动标签变化自动改变目标服务器
    @ObservedObject var appState: AppState
    @ObservedObject var context: AIServerContextController
    @ObservedObject var contextCoordinator: AIServerContextCoordinator
    @ObservedObject var ops: AIOpsCoordinator
    /// 用于「展开」按钮调整右侧面板宽度
    @ObservedObject var workspace: WorkspaceContextModel

    @Environment(\.openWindow) private var openWindow
    @State private var showHistory = false
    @State private var showTaskPopover = false
    @State private var showModeMenu = false
    @State private var showServerPicker = false
    @State private var showModelMenu = false
    @State private var showContextManager = false
    @State private var collapsedServerGroups: Set<String> = []
    @State private var showSkills = false
    @State private var attachmentError: String?
    /// 任务卡片复制反馈（token 用于区分不同复制项）
    @State private var taskCopyToken: String?
    @State private var taskCopyReset: Task<Void, Never>?
    /// 会话滚动内容实测高度：收缩时重新锚定到底部（见 messageList 内注释）
    @State private var messageContentHeight: CGFloat = 0
    @ObservedObject private var skillStore = AISkillStore.shared

    var body: some View {
        VStack(spacing: 0) {
            header
            if let message = store.persistenceFailureMessage {
                persistenceBanner(message)
            }
            Divider().overlay(TermFlowPalette.divider)
            messageList
            backgroundTasksBar
            // 安全横幅独立保留（远端状态未知阻断）；任务明细改由顶栏「任务」入口查看（TF-AI-TASKS-INLINE：
            // 常驻任务面板占对话空间，用户要求收进会话记录入口）
            unresolvedUnknownBanner
            composer
            // 风险提示（常驻，样式对齐截图：细分割线 + 居中小字）
            disclaimerFooter
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(TermFlowPalette.panelBackground)
        .termFlowOverlayScrollers()
        .onAppear {
            if store.activePlanningMode { store.setPlanningMode(false) }
            followActiveServer()
        }
        .onChange(of: store.activeConversationID) { _, _ in
            // 计划模式入口已移除；历史会话若仍为打开状态，切换时复位，避免无法关闭
            if store.activePlanningMode { store.setPlanningMode(false) }
        }
        .onChange(of: appState.activeTabID) { _, _ in
            // TF-AI-CONV-PER-SERVER：切到另一台服务器的页面时，AI 会话内容同步跟随
            followActiveServer()
        }
        .sheet(isPresented: $showSkills) {
            AISkillsSettingsPane()
                .padding(20)
                .frame(width: 720, height: 560)
                .background(TermFlowPalette.panelBackground)
        }
        .onChange(of: store.targetSelectionPrompt) { _, newValue in
            // 目标不明确时引导用户选择，不自行猜测服务器
            guard newValue != nil else { return }
            showServerPicker = true
            store.targetSelectionPrompt = nil
        }
        .alert("无法上传附件", isPresented: Binding(
            get: { attachmentError != nil },
            set: { if !$0 { attachmentError = nil } }
        )) {
            Button("好") { attachmentError = nil }
        } message: {
            Text(attachmentError ?? "")
        }
        .sheet(item: pendingApprovalBinding) { request in
            AIApprovalSheet(
                request: request,
                onApprove: { ops.approve(requestID: request.id) },
                onReject: { ops.reject(requestID: request.id) }
            )
        }
        .task {
#if DEBUG
            if ProcessInfo.processInfo.environment["TERMFLOW_AI_SETTINGS"] == "1" {
                try? await Task.sleep(for: .seconds(0.8))
                openAISettings()
            }
            if ProcessInfo.processInfo.environment["TERMFLOW_AI_HISTORY"] == "1" {
                try? await Task.sleep(for: .seconds(0.8))
                showHistory = true
            }
            if ProcessInfo.processInfo.environment["TERMFLOW_SCROLL_DUMP"] == "1" {
                try? await Task.sleep(for: .seconds(3))
                Self.dumpScrollHierarchy()
            }
            if ProcessInfo.processInfo.environment["TERMFLOW_AI_GEOMPROBE"] == "1" {
                // 几何诊断：强制展开 AI 页 → 注入种子会话（流式态）→ 模拟收尾收缩 →
                // 转储滚动几何 + 文档子树帧 → 自动退出（实弹复现「底部残留空白」）
                appState.rightSidebar.userShow(.assistant)
                try? await Task.sleep(for: .seconds(1.0))
                store.geomProbeSeed()
                try? await Task.sleep(for: .seconds(2.0))
                print("[GEOMPROBE] === 思考中（reasoning 展开）===")
                Self.dumpScrollHierarchy()
                AIAssistantStore.geomProbeUseShortContent = true  // 净收缩场景
                store.geomProbeFlowContent()
                print("[GEOMPROBE] flow 后 reasoning=\(store.activeConversation?.messages.last?.reasoning.isEmpty ?? true) contentLen=\(store.activeConversation?.messages.last?.content.count ?? 0)")
                try? await Task.sleep(for: .seconds(1.5))
                print("[GEOMPROBE] === 正文到达（reasoning 收起，骤缩）===")
                Self.dumpScrollHierarchy()
                store.geomProbeCollapse()
                try? await Task.sleep(for: .seconds(1.5))
                print("[GEOMPROBE] === complete 收尾 ===")
                Self.dumpScrollHierarchy()
                try? await Task.sleep(for: .seconds(0.5))
                await MainActor.run { NSApp.terminate(nil) }
            }
#endif
        }
    }

#if DEBUG
    /// 诊断钩子（TERMFLOW_SCROLL_DUMP=1）：转储窗口内全部 NSScrollView 的
    /// 文档视图 / 弹性 / 内容尺寸，定位 AI 会话滚动区的真实宿主结构。
    static func dumpScrollHierarchy() {
        guard let window = NSApp.keyWindow ?? NSApp.windows.first,
              let root = window.contentView else {
            print("[SCROLLDUMP] no window")
            return
        }
        print("[SCROLLDUMP] window=\(window.frame)")
        func walk(_ view: NSView, depth: Int) {
            let cls = String(describing: type(of: view))
            var line = "[SCROLLDUMP] \(String(repeating: ".", count: depth))\(cls) frame=\(Int(view.frame.minX)),\(Int(view.frame.minY)) \(Int(view.frame.width))x\(Int(view.frame.height))"
            if let scroll = view as? NSScrollView {
                let doc = scroll.documentView
                // 祖先链：确认这个滚动视图属于面板的哪个部位
                var chain: [String] = []
                var ancestor = view.superview
                while let node = ancestor, node !== root {
                    chain.append(String(describing: type(of: node)).prefix(28).description)
                    ancestor = node.superview
                }
                // 有效可见性：opacity 0 的常驻页面（监控页 vs AI 页同 ZStack）frame 仍会重叠
                var alpha: CGFloat = 1
                var node: NSView? = view
                while let n = node {
                    alpha *= n.alphaValue
                    node = n.superview
                }
                line += " | DOC=\(String(describing: type(of: doc))) docFrame=\(doc?.frame.size ?? .zero) vElastic=\(scroll.verticalScrollElasticity == .none ? "none" : "auto") visible=\(doc?.visibleRect ?? .zero) alpha=\(String(format: "%.2f", alpha)) ancestors=[\(chain.joined(separator: "<"))]"
            }
            print(line)
            for sub in view.subviews { walk(sub, depth: depth + 1) }
            // GEOMPROBE：对可滚动的视图额外转储文档子树帧（定位「底部空白」归属）
            if ProcessInfo.processInfo.environment["TERMFLOW_AI_GEOMPROBE"] == "1",
               let scroll = view as? NSScrollView,
               let doc = scroll.documentView,
               doc.frame.height > scroll.contentSize.height + 4 {
                print("[GEOMPROBE]   ── doc 子树帧（docH=\(Int(doc.frame.height)) viewport=\(Int(scroll.contentSize.height))）──")
                func walkDoc(_ node: NSView, depth: Int) {
                    guard depth <= 7 else { return }
                    let indent = String(repeating: "  ", count: depth + 2)
                    print("[GEOMPROBE]   \(indent)\(String(describing: type(of: node)).prefix(40)) frame=\(Int(node.frame.minX)),\(Int(node.frame.minY)) \(Int(node.frame.width))x\(Int(node.frame.height))")
                    node.subviews.forEach { walkDoc($0, depth: depth + 1) }
                }
                walkDoc(doc, depth: 0)
            }
        }
        walk(root, depth: 0)
    }
#endif

    /// 活动标签是 SSH 终端时，让 AI 会话跟随该服务器（TF-AI-CONV-PER-SERVER）。
    /// 非 SSH / 文件 / RDP 标签不干预，保持用户当前会话。
    private func followActiveServer() {
        guard let tab = appState.activeTab,
              case .terminal(let session) = tab,
              session.config.proto == .ssh else { return }
        store.activateConversation(forServer: session.config.id)
    }

    /// 持久化失败提示：明确告知用户，不静默丢失
    private func persistenceBanner(_ message: String) -> some View {        HStack(alignment: .top, spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 9))
                .foregroundStyle(TermFlowPalette.statusWarn)
                .padding(.top, 1)
            Text(message)
                .font(.system(size: 9))
                .foregroundStyle(TermFlowPalette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            Button {
                store.dismissPersistenceFailure()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 8, weight: .medium))
                    .foregroundStyle(TermFlowPalette.textTertiary)
            }
            .buttonStyle(.plain)
            .clickableCursor()
            .help("关闭提示")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(TermFlowPalette.statusWarn.opacity(0.10))
    }

    // MARK: 头部

    private var header: some View {
        HStack(spacing: 6) {
            iconButton("clock.arrow.circlepath", help: "历史会话") {
                showHistory.toggle()
            }
            .popover(isPresented: $showHistory, arrowEdge: .top) {
                AIConversationHistoryPopover(store: store) { showHistory = false }
            }

            // 任务入口（TF-AI-TASKS-INLINE）：任务明细收进这里，不再常驻对话流
            taskPanelEntry
                .popover(isPresented: $showTaskPopover, arrowEdge: .top) {
                    taskListPopover
                }

            Spacer(minLength: 4)

            iconButton("plus", help: "新建对话") {
                store.newConversation()
            }
            iconButton("arrow.up.left.and.arrow.down.right", help: "展开 / 还原面板") {
                togglePanelWidth()
            }
            iconButton("xmark", help: "关闭 AI 面板") {
                appState.rightSidebar.userCollapse()
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 44)
        // v0.28.97：头部不再铺灰底，与面板白色底连成一片
    }

    private func iconButton(_ systemName: String,
                            help: String,
                            action: @escaping () -> Void) -> some View {
        TermFlowIconButton(systemImage: systemName,
                           size: .compact,
                           help: help,
                           action: action)
    }

    /// 展开 = 右栏拉到最大舒适宽度；再次点击还原
    private func togglePanelWidth() {
        appState.rightSidebar.userShow(.assistant)
        let current = workspace.layout.rightPanelWidth
        let target = current >= Double(TermFlowPalette.rightPanelMax) - 1
            ? Double(TermFlowPalette.rightPanelIdeal)
            : Double(TermFlowPalette.rightPanelMax)
        workspace.setRightPanelWidth(target)
    }

    // MARK: 消息区

    private var messageList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                // 用 VStack（精确布局）而非 LazyVStack：懒加载容器按估算行高计算滚动
                // 范围，估算偏大时滚到「估算底部」真实内容提前结束，底部残留一段
                // 无法消除的空白（用户反复反馈的「拉出空白」即此，非橡皮筋回弹）。
                VStack(alignment: .leading, spacing: 10) {
                    if isConversationSelectionStale {
                        staleModelBanner
                    }
                    if let conversation = store.activeConversation, conversation.messages.isEmpty {
                        emptyState
                    } else if let conversation = store.activeConversation {
                        let taskByMessage = taskAssociations(for: conversation)
                        ForEach(conversation.messages) { message in
                            messageRow(message, task: taskByMessage[message.id])
                                .id(message.id)
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.top, 12)
                .padding(.bottom, 8)
                .background(
                    // 内容高度收缩自愈：章节自动折叠 / 思考块收起会让内容整体变矮，
                    // SwiftUI 不会把越界的滚动偏移夹回文档范围，底部残留一段滚不回去
                    // 的空白（用户反复反馈的「拉出空白」第二根源）。高度一收缩就重新
                    // 锚定到底部，把偏移拉回合法范围。
                    GeometryReader { geo in
                        Color.clear
                            .onAppear { messageContentHeight = geo.size.height }
                            .onChange(of: geo.size.height) { _, new in
                                let old = messageContentHeight
                                messageContentHeight = new
                                if new < old - 1 {
                                    scrollToBottom(proxy)
                                }
                            }
                    }
                )
            }
            // 到顶/到底即停：锚点挂在 ScrollView 本体（铺满其 frame），
            // 窗口级帧匹配命中包裹它的 NSScrollView，关闭纵向橡皮筋
            // （representable 与 NSScrollView 平级，向上遍历不可达，见 TermFlowNoBounceAnchor）
            .termFlowScrollViewNoBounce()
            .onChange(of: store.activeConversation?.messages.count ?? 0) { _, _ in
                scrollToBottom(proxy)
            }
            .onChange(of: store.activeConversation?.messages.last?.content) { _, _ in
                scrollToBottom(proxy)
            }
            .onChange(of: store.activeConversation?.messages.last?.reasoning) { _, _ in
                // 思考过程流式增长时同样跟随到底
                scrollToBottom(proxy)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// 会话模型失效提示：常驻在对话内，明确告知不会自动切换模型
    private var staleModelBanner: some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 10))
                .foregroundStyle(TermFlowPalette.statusWarn)
            VStack(alignment: .leading, spacing: 2) {
                Text("原会话模型已不可用")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(TermFlowPalette.textPrimary)
                Text("该服务提供方或模型已被删除。发送已暂停，请从右上角模型菜单重新选择；不会自动改用全局默认模型。")
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(TermFlowPalette.statusWarn.opacity(0.10))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(TermFlowPalette.statusWarn.opacity(0.35), lineWidth: 1)
        )
    }

    private var suggestions: [(String, String)] {
        [
            ("分析当前服务器负载", "chart.bar.xaxis"),
            ("生成部署脚本", "doc.plaintext"),
            ("解释这条命令", "terminal"),
            ("批量诊断多台服务器", "server.rack")
        ]
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            VStack(spacing: 5) {
                Text("你好，我是 AI 助手")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(TermFlowPalette.textPrimary)
                Text("选择服务器后，我可以帮你分析负载、生成部署脚本、诊断故障。")
                    .font(.system(size: 10.5))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Text("试试问我")
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(TermFlowPalette.textTertiary)
                .padding(.top, 14)

            LazyVGrid(columns: [GridItem(.flexible(), spacing: 8),
                                GridItem(.flexible(), spacing: 8)],
                      spacing: 8) {
                ForEach(suggestions, id: \.0) { text, icon in
                    Button {
                        store.draft = text
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: icon)
                                .font(.system(size: 10))
                                .foregroundStyle(TermFlowPalette.textTertiary)
                            Text(text)
                                .font(.system(size: 10.5))
                                .foregroundStyle(TermFlowPalette.textSecondary)
                                .lineLimit(1)
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 10)
                        .frame(height: 32)
                        .background(
                            RoundedRectangle(cornerRadius: 8)
                                .fill(TermFlowPalette.cardBackground)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 8)
                                        .strokeBorder(TermFlowPalette.divider)
                                )
                        )
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .clickableCursor()
                }
            }
            .padding(.top, 2)

            if providers.activeProvider == nil {
                TermFlowSecondaryButton("配置 AI 服务",
                                        systemImage: "slider.horizontal.3",
                                        controlSize: .small) {
                    openAISettings()
                }
                .padding(.top, 8)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 44)
    }

    private func scrollToBottom(_ proxy: ScrollViewProxy) {
        guard let last = store.activeConversation?.messages.last else { return }
        withAnimation(.easeOut(duration: 0.12)) {
            proxy.scrollTo(last.id, anchor: .bottom)
        }
    }

    /// 任务 ↔ 助手消息关联（把命令执行过程融进「思考过程」块，TF-AI-REASONING-TASKS）：
    /// 任务归属其创建时间之后的第一条助手消息；多个任务取最近一个；
    /// 晚于全部消息的任务（执行中、回复未开始）归属最后一条助手消息。
    private func taskAssociations(for conversation: AIAssistantStore.Conversation) -> [UUID: AITask] {
        let tasks = ops.taskHistory(conversationID: conversation.id)
        guard !tasks.isEmpty, !conversation.messages.isEmpty else { return [:] }
        var result: [UUID: AITask] = [:]
        for task in tasks.sorted(by: { $0.createdAt < $1.createdAt }) {
            let target = conversation.messages.first(where: {
                $0.role == .assistant && $0.createdAt >= task.createdAt
            }) ?? conversation.messages.last(where: { $0.role == .assistant })
            guard let target else { continue }
            if let existing = result[target.id], existing.createdAt >= task.createdAt { continue }
            result[target.id] = task
        }
        return result
    }

    @ViewBuilder
    private func messageRow(_ message: AIAssistantStore.Message, task: AITask?) -> some View {
        switch message.role {
        case .user:
            HStack {
                Spacer(minLength: 24)
                Text(message.content)
                    .font(.system(size: 11))
                    .foregroundStyle(TermFlowPalette.textPrimary)
                    .textSelection(.enabled)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 7)
                    .background(
                        RoundedRectangle(cornerRadius: 9)
                            .fill(TermFlowPalette.accent.opacity(0.16))
                    )
            }
        case .assistant:
            HStack(alignment: .top, spacing: 6) {
                Image(systemName: "sparkles")
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.accent)
                    .padding(.top, 2)
                VStack(alignment: .leading, spacing: 3) {
                    // 思考与执行过程（reasoning_content + 工具调用步骤）：
                    // 思考中/执行中自动展开，出正文且任务结束后自动折叠
                    let thinking = message.state == .streaming && message.content.isEmpty
                    if !message.reasoning.isEmpty || thinking || task != nil {
                        AIReasoningBlock(reasoning: message.reasoning,
                                         thinking: thinking,
                                         steps: task?.steps ?? [],
                                         taskRunning: task.map { !$0.state.isTerminal } ?? false)
                    }
                    if message.content.isEmpty, message.reasoning.isEmpty, message.state == .streaming {
                        Text("正在生成…")
                            .font(.system(size: 11))
                            .foregroundStyle(TermFlowPalette.textTertiary)
                    } else if message.content.isEmpty, message.state == .interrupted {
                        Text("未收到任何内容")
                            .font(.system(size: 11))
                            .foregroundStyle(TermFlowPalette.textTertiary)
                    } else {
                        // Phase 12-A：分层渲染（章节 / 列表 / 代码块 / 表格）+ 折叠 + 复制
                        AIMessageContentView(
                            message: message,
                            isStreaming: message.state == .streaming,
                            hasExecutionEvidence: !ops.taskHistory(
                                conversationID: store.activeConversationID
                            ).isEmpty,
                            onShowEvidence: {
                                // 任务明细已收进顶栏任务入口（TF-AI-TASKS-INLINE）
                                showTaskPopover = true
                            }
                        )
                    }
                    if message.state == .cancelled {
                        Text("已停止生成 · 已保留已接收内容")
                            .font(.system(size: 9))
                            .foregroundStyle(TermFlowPalette.textTertiary)
                    } else if message.state == .interrupted {
                        Text("已中断 · 连接未正常结束，已保留已接收内容")
                            .font(.system(size: 9))
                            .foregroundStyle(TermFlowPalette.statusWarn)
                    } else if message.state == .failed {
                        Text("生成失败 · 没有可用响应")
                            .font(.system(size: 9))
                            .foregroundStyle(TermFlowPalette.statusError)
                    }
                }
                Spacer(minLength: 0)
            }
        case .system:
            HStack(alignment: .top, spacing: 5) {
                Image(systemName: "info.circle")
                    .font(.system(size: 9))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                    .padding(.top, 1)
                Text(message.content)
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(TermFlowPalette.cardBackground)
            )
        }
    }

    // MARK: 目标服务器与上下文状态

    /// 主执行目标（选择列表首项）
    private var targetConfigID: UUID? {
        store.activeTargetConfigID
    }

    private var targetConfig: SessionConfig? {
        guard let id = targetConfigID else { return nil }
        return appState.store.sessions.first { $0.id == id }
    }

    /// 目标服务器自己的已连接 SSH 终端（与左侧活动标签无关）
    private var targetTerminal: TerminalSession? {
        guard let targetConfig else { return nil }
        return appState.aiSSHTerminal(for: targetConfig.id)
    }

    /// 在线状态以目标 SSH 的实际连接为准，而不是其他类型的标签
    private var targetIsOnline: Bool {
        targetTerminal != nil
    }

    private var pendingApprovalBinding: Binding<AIApprovalRequest?> {
        Binding(
            get: { ops.pendingApprovals(conversationID: store.activeConversationID).first },
            set: { _ in }
        )
    }

    // MARK: 任务执行面板（Phase 12-B：多任务独立卡片）

    @State private var taskExpansion: [UUID: Bool] = [:]

    /// 当前对话的任务（最新在前）
    private var conversationTasks: [AITask] {
        ops.taskHistory(conversationID: store.activeConversationID)
    }

    private func taskStateColor(_ task: AITask) -> Color {
        switch task.state {
        case .completed: return TermFlowPalette.statusOK
        case .partiallyCompleted: return TermFlowPalette.statusWarn
        case .failed, .rejected: return TermFlowPalette.statusError
        case .cancelled, .interrupted: return TermFlowPalette.textTertiary
        case .awaitingApproval: return TermFlowPalette.statusWarn
        default: return TermFlowPalette.statusInfo
        }
    }

    /// 展开状态：最新任务默认展开，历史任务默认折叠（可逐个展开）
    private func isTaskExpanded(_ task: AITask, isNewest: Bool) -> Bool {
        if let explicit = taskExpansion[task.id] { return explicit }
        return isNewest
    }

    private func taskPhaseText(_ task: AITask) -> String {
        let current = task.steps.last {
            $0.state == .running || $0.state == .awaitingApproval
        }
        switch task.state {
        case .pending: return "正在识别目标服务器"
        case .planning:
            return current.map { "正在执行：\($0.title)" } ?? "正在采集服务器信息"
        case .awaitingApproval:
            return current.map { "等待审批：\($0.title)" } ?? "等待审批"
        case .approved, .running:
            return current.map { "正在执行：\($0.title)" } ?? "正在执行"
        case .verifying: return "正在验证结果"
        case .completed: return "已完成"
        case .partiallyCompleted: return "部分成功 · 有步骤未成功"
        case .failed: return "执行失败"
        case .cancelled: return "已取消"
        case .interrupted: return "已中断 · 存在状态未知步骤"
        case .rejected: return "已拒绝"
        }
    }

    private func taskOutcomeText(_ task: AITask) -> String {
        let unknown = task.steps.filter { $0.state.isUnknown }.count
        var parts = ["成功 \(task.succeededSteps)", "失败 \(task.failedSteps)"]
        if unknown > 0 { parts.append("状态未知 \(unknown)") }
        let notExecuted = task.steps.count - task.succeededSteps - task.failedSteps - unknown
        if notExecuted > 0 { parts.append("未执行 \(notExecuted)") }
        return parts.joined(separator: " · ")
    }

    // MARK: 其他对话的后台任务（关闭面板不取消，但必须可发现）

    private struct BackgroundTaskEntry: Identifiable {
        let id: UUID
        let conversationID: UUID
        let conversationTitle: String
        let stateLabel: String
        let targetName: String
        let isRunning: Bool
        let awaitingApproval: Bool
    }

    private var backgroundTaskEntries: [BackgroundTaskEntry] {
        var result: [BackgroundTaskEntry] = []
        for (conversationID, list) in ops.tasks {
            guard conversationID != store.activeConversationID else { continue }
            let title = store.conversations.first { $0.id == conversationID }?.title ?? "未命名对话"
            for task in list {
                let running = ops.isRunning(conversationID: conversationID)
                let awaiting = task.state == .awaitingApproval
                // 只展示需要用户关注的任务：运行中 / 等待审批 / 未终结（失败、中断、unknown）
                guard running || awaiting || !task.state.isTerminal else { continue }
                result.append(BackgroundTaskEntry(
                    id: task.id,
                    conversationID: conversationID,
                    conversationTitle: title,
                    stateLabel: task.state.label,
                    targetName: task.primaryTarget?.name ?? "",
                    isRunning: running,
                    awaitingApproval: awaiting
                ))
            }
        }
        return result.sorted { lhs, rhs in
            if lhs.awaitingApproval != rhs.awaitingApproval { return lhs.awaitingApproval }
            if lhs.isRunning != rhs.isRunning { return lhs.isRunning }
            return lhs.conversationTitle < rhs.conversationTitle
        }
    }

    @ViewBuilder
    private var backgroundTasksBar: some View {
        let entries = backgroundTaskEntries
        if !entries.isEmpty {
            Divider().overlay(TermFlowPalette.divider)
            HStack(spacing: 6) {
                Image(systemName: "square.stack.3d.up.fill")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(entries.contains(where: { $0.awaitingApproval })
                                     ? TermFlowPalette.statusWarn
                                     : TermFlowPalette.statusInfo)
                Text("其他对话的后台任务（\(entries.count)）")
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                Spacer(minLength: 4)
                Menu {
                    ForEach(entries) { entry in
                        Button {
                            store.activateConversation(entry.conversationID)
                        } label: {
                            Text("\(entry.conversationTitle) · \(entry.stateLabel)\(entry.targetName.isEmpty ? "" : " · \(entry.targetName)")")
                        }
                    }
                } label: {
                    Text("查看")
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundStyle(TermFlowPalette.accent)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("切回对应对话查看步骤、审批状态或取消任务")
            }
            .padding(.horizontal, 10)
            .frame(height: 26)
            .background(TermFlowPalette.panelSubBackground)
            .help("关闭 AI 面板不会取消后台任务；这里列出其他对话中仍在运行或等待处理的任务")
        }
    }

    private var unresolvedUnknownBlocks: [AIOpsCoordinator.AIUnknownServerBlock] {
        ops.unknownServerBlocks(conversationID: store.activeConversationID)
    }

    /// 历史任务存在「远端状态未知」时，按服务器逐台提供人工核对入口（含重启后的历史记录）。
    /// 一台服务器的未知状态不会解除另一台的限制。
    /// 无阻断时不渲染任何占位（此前空态会留下「分割线 + 12pt 空白条」，挤占会话底部空间）。
    @ViewBuilder
    private var unresolvedUnknownBanner: some View {
        if !unresolvedUnknownBlocks.isEmpty {
            VStack(spacing: 0) {
                Divider().overlay(TermFlowPalette.divider)
                VStack(spacing: 4) {
                    ForEach(unresolvedUnknownBlocks) { block in
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 9))
                            .foregroundStyle(TermFlowPalette.statusWarn)
                        Text("「\(block.name)」有 \(block.taskCount) 个任务远端状态未知，已阻止该服务器的新变更")
                            .font(.system(size: 8.5))
                            .foregroundStyle(TermFlowPalette.statusWarn)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 4)
                        TermFlowSecondaryButton("标记已核对", controlSize: .small) {
                            ops.acknowledgeAllUnknown(conversationID: store.activeConversationID,
                                                      configID: block.configID)
                        }
                        .help("在这台服务器上确认实际状态后点击；只解除该服务器的重复执行限制，不会把未知改成成功")
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(TermFlowPalette.panelSubBackground)
            }
        }
    }

    /// 顶栏任务入口：图标 + 任务数徽章 + 运行指示（不占对话流空间）
    private var taskPanelEntry: some View {
        let history = conversationTasks
        let running = ops.isRunning(conversationID: store.activeConversationID)
        return ZStack(alignment: .topTrailing) {
            iconButton("list.bullet.rectangle", help: "本对话的 AI 任务记录") {
                showTaskPopover.toggle()
            }
            if !history.isEmpty {
                Text("\(history.count)")
                    .font(.system(size: 7.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(running ? TermFlowPalette.statusInfo : TermFlowPalette.textSecondary)
                    .padding(.horizontal, 3)
                    .padding(.vertical, 0.5)
                    .background(Capsule().fill(TermFlowPalette.controlBackground))
                    .offset(x: 6, y: -3)
            }
        }
        .help(history.isEmpty ? "尚无任务记录" : "\(history.count) 个任务 · 点击查看明细")
    }

    /// 任务明细列表（原对话流常驻面板收进 popover；展开状态沿用 taskExpansion）
    private var taskListPopover: some View {
        let history = conversationTasks
        return Group {
            if history.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "list.bullet.rectangle")
                        .font(.system(size: 14))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                    Text("本次对话还没有 AI 任务")
                        .font(.system(size: 10))
                        .foregroundStyle(TermFlowPalette.textSecondary)
                    Text("AI 执行的工具调用与结果会记录在这里")
                        .font(.system(size: 8.5))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                }
                .padding(20)
                .frame(width: 320)
            } else {
                ScrollView {
                    VStack(spacing: 4) {
                        ForEach(Array(history.enumerated()), id: \.element.id) { index, task in
                            taskCard(task, isNewest: index == 0)
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                }
                .frame(width: 380, height: 320)
                .termFlowOverlayScrollers()
            }
        }
        .background(TermFlowPalette.panelBackground)
    }

    /// 独立任务卡片：每个任务有独立标题、状态、结果与步骤；历史任务默认折叠
    private func taskCard(_ task: AITask, isNewest: Bool) -> some View {
        let expanded = isTaskExpanded(task, isNewest: isNewest)
        let running = isNewest && ops.isRunning(conversationID: store.activeConversationID)
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 5) {
                Image(systemName: taskIcon(task.state))
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(taskStateColor(task))
                Text(task.state.label)
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                Text(taskTitleText(task))
                    .font(.system(size: 9))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text("\(task.succeededSteps)/\(task.steps.count)")
                    .font(.system(size: 8.5, design: .monospaced))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                taskCopyMenu(task)
                if running {
                    TermFlowIconButton(systemImage: "stop.circle",
                                       size: .compact,
                                       help: "停止当前任务") {
                        store.stopGenerating()
                    }
                }
                TermFlowIconButton(systemImage: expanded ? "chevron.down" : "chevron.right",
                                   size: .compact,
                                   help: expanded ? "收起步骤" : "展开步骤") {
                    taskExpansion[task.id] = !expanded
                }
            }
            if !task.state.isTerminal {
                HStack(spacing: 5) {
                    if task.state == .awaitingApproval {
                        Image(systemName: "hand.raised.fill")
                            .font(.system(size: 8))
                            .foregroundStyle(TermFlowPalette.statusWarn)
                    } else {
                        ProgressView()
                            .controlSize(.mini)
                            .scaleEffect(0.6)
                            .frame(width: 12, height: 10)
                    }
                    Text(taskPhaseText(task))
                        .font(.system(size: 8.5))
                        .foregroundStyle(task.state == .awaitingApproval
                                         ? TermFlowPalette.statusWarn
                                         : TermFlowPalette.textTertiary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                }
            }
            if expanded {
                // 任务头部：权限模式 / 开始时间 / 耗时
                HStack(spacing: 4) {
                    Text(taskMetaText(task))
                        .font(.system(size: 8, design: .monospaced))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    if task.state.isTerminal {
                        Text(taskOutcomeText(task))
                            .font(.system(size: 8, design: .monospaced))
                            .foregroundStyle(task.state == .completed
                                             ? TermFlowPalette.statusOK
                                             : TermFlowPalette.textTertiary)
                            .lineLimit(1)
                    }
                }
                if let notice = taskCopyToken, notice.hasPrefix("task-") {
                    Text("已复制到剪贴板")
                        .font(.system(size: 8))
                        .foregroundStyle(TermFlowPalette.statusOK)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                if !task.planSummary.isEmpty {
                    Text(task.planSummary)
                        .font(.system(size: 8.5))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                if !task.cancelReason.isEmpty,
                   task.state == .cancelled || task.state == .interrupted {
                    Text(task.cancelReason)
                        .font(.system(size: 8.5))
                        .foregroundStyle(TermFlowPalette.statusWarn)
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                taskSteps(task)
            }
        }
        .padding(6)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(isNewest ? TermFlowPalette.cardBackground : Color.clear)
        )
        .overlay(alignment: .leading) {
            // 运行中 / 等待审批的任务在左侧高亮，便于区分多个任务
            if running || task.state == .awaitingApproval {
                RoundedRectangle(cornerRadius: 1)
                    .fill(task.state == .awaitingApproval
                          ? TermFlowPalette.statusWarn
                          : TermFlowPalette.accent)
                    .frame(width: 2)
                    .padding(.vertical, 4)
            }
        }
    }

    private func taskSteps(_ task: AITask) -> some View {
            VStack(alignment: .leading, spacing: 6) {
                if task.steps.isEmpty {
                    Text("尚未执行工具步骤")
                        .font(.system(size: 8.5))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                }
                ForEach(task.steps) { step in
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 4) {
                            Image(systemName: stepIcon(step.state))
                                .font(.system(size: 8))
                                .foregroundStyle(stepColor(step.state))
                            Text(step.title)
                                .font(.system(size: 8.5, weight: .medium))
                                .foregroundStyle(TermFlowPalette.textSecondary)
                            if step.risk >= .high {
                                Text(step.risk.label)
                                    .font(.system(size: 7.5))
                                    .padding(.horizontal, 3)
                                    .padding(.vertical, 1)
                                    .background(TermFlowPalette.statusWarn.opacity(0.15))
                                    .foregroundStyle(TermFlowPalette.statusWarn)
                                    .clipShape(RoundedRectangle(cornerRadius: 3))
                            }
                            Spacer(minLength: 2)
                            if let code = step.exitCode {
                                Text("exit \(code)")
                                    .font(.system(size: 7.5, design: .monospaced))
                                    .foregroundStyle(code == 0 ? TermFlowPalette.textTertiary : TermFlowPalette.statusError)
                            }
                            if let duration = step.duration {
                                Text(String(format: "%.1fs", duration))
                                    .font(.system(size: 7.5, design: .monospaced))
                                    .foregroundStyle(TermFlowPalette.textTertiary)
                            }
                        }
                        // Phase 12-A：步骤详情补充工具名 / 目标服务器 / 审批状态 / 执行时间，并支持单独复制
                        HStack(spacing: 3) {
                            Text(stepMetaText(step, task: task))
                                .font(.system(size: 7.5))
                                .foregroundStyle(TermFlowPalette.textTertiary)
                                .lineLimit(1)
                            Spacer(minLength: 2)
                            if !step.commandText.isEmpty {
                                stepCopyButton(token: "step-cmd-\(step.id)") {
                                    copyTask(step.commandText, token: "step-cmd-\(step.id)")
                                }
                                .help("复制该步骤命令")
                            }
                        }
                        if !step.commandText.isEmpty {
                            Text(step.commandText)
                                .font(.system(size: 8, design: .monospaced))
                                .foregroundStyle(TermFlowPalette.textTertiary)
                                .lineLimit(3)
                                .textSelection(.enabled)
                        }
                        if !step.errorMessage.isEmpty {
                            Text(step.errorMessage)
                                .font(.system(size: 8))
                                .foregroundStyle(step.state == .rejected
                                                 ? TermFlowPalette.statusWarn
                                                 : TermFlowPalette.statusError)
                                .lineLimit(3)
                        }
                        if !step.stdout.isEmpty || !step.stderr.isEmpty {
                            DisclosureGroup("输出") {
                                HStack(spacing: 4) {
                                    if step.stdoutTruncated || step.stderrTruncated {
                                        Text("输出已截断")
                                            .font(.system(size: 7.5))
                                            .foregroundStyle(TermFlowPalette.textTertiary)
                                    }
                                    Spacer(minLength: 0)
                                    stepCopyButton(token: "step-out-\(step.id)") {
                                        copyTask(stepOutputText(step), token: "step-out-\(step.id)")
                                    }
                                    .help("复制该步骤完整输出")
                                }
                                ScrollView {
                                    Text((step.stdout.isEmpty ? step.stderr : step.stdout).prefix(4_000))
                                        .font(.system(size: 8, design: .monospaced))
                                        .foregroundStyle(TermFlowPalette.textSecondary)
                                        .textSelection(.enabled)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }
                                .frame(maxHeight: 90)
                            }
                            .font(.system(size: 8))
                        }
                    }
                    .padding(5)
                    .background(TermFlowPalette.cardBackground)
                    .clipShape(RoundedRectangle(cornerRadius: 4))
                }
            }
    }

    // MARK: 任务卡片复制（真实执行记录，与 AI 消息复制区分）

    private func taskCopyMenu(_ task: AITask) -> some View {
        Menu {
            Button("复制任务摘要") { copyTask(taskSummaryText(task), token: "task-summary") }
            Button("复制全部命令") { copyTask(taskCommandsText(task), token: "task-commands") }
            Button("复制执行结果") { copyTask(taskResultText(task), token: "task-result") }
            if !taskFailureText(task).isEmpty {
                Button("复制失败原因") { copyTask(taskFailureText(task), token: "task-failure") }
            }
        } label: {
            Image(systemName: "doc.on.doc")
                .font(.system(size: 9))
                .foregroundStyle(TermFlowPalette.textTertiary)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("复制任务摘要 / 命令 / 执行结果（来自真实执行记录）")
    }

    private func stepCopyButton(token: String, action: @escaping () -> Void) -> some View {
        let copied = taskCopyToken == token
        return Button(action: action) {
            Image(systemName: copied ? "checkmark" : "doc.on.doc")
                .font(.system(size: 8))
                .foregroundStyle(copied ? TermFlowPalette.statusOK : TermFlowPalette.textTertiary)
                .frame(width: 16, height: 14)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .clickableCursor()
    }

    private func copyTask(_ text: String, token: String) {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        AIClipboard.copy(text)
        taskCopyToken = token
        taskCopyReset?.cancel()
        taskCopyReset = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(1_400))
            guard !Task.isCancelled else { return }
            if taskCopyToken == token { taskCopyToken = nil }
        }
    }

    private func taskTitleText(_ task: AITask) -> String {
        let request = task.userRequest.trimmingCharacters(in: .whitespacesAndNewlines)
        if request.isEmpty { return task.primaryTarget?.name ?? "AI 任务" }
        return String(request.prefix(28))
    }

    private func taskMetaText(_ task: AITask) -> String {
        var parts: [String] = [task.approvalMode.label]
        if let started = task.startedAt {
            parts.append(started.formatted(date: .omitted, time: .shortened))
        }
        if let elapsed = taskElapsed(task) { parts.append(elapsed) }
        return parts.joined(separator: " · ")
    }

    private func taskElapsed(_ task: AITask) -> String? {
        guard let started = task.startedAt else { return nil }
        let end = task.finishedAt ?? Date()
        let seconds = max(0, end.timeIntervalSince(started))
        if seconds < 60 { return String(format: "%.0fs", seconds) }
        return "\(Int(seconds) / 60)m\(Int(seconds) % 60)s"
    }

    private func stepMetaText(_ step: AITaskStep, task: AITask) -> String {
        var parts: [String] = [step.toolName]
        if let targetID = step.targetConfigID,
           let name = task.targets.first(where: { $0.configID == targetID })?.name {
            parts.append(name)
        }
        parts.append(approvalLabel(step.approvalState))
        if let started = step.startedAt {
            parts.append(started.formatted(date: .omitted, time: .shortened))
        }
        return parts.joined(separator: " · ")
    }

    private func approvalLabel(_ state: AIApprovalState) -> String {
        switch state {
        case .notRequired: return "无需审批"
        case .pending: return "等待审批"
        case .approved: return "已批准"
        case .rejected: return "已拒绝"
        case .expired: return "审批过期"
        }
    }

    private func stepOutputText(_ step: AITaskStep) -> String {
        var parts: [String] = []
        if !step.stdout.isEmpty { parts.append(step.stdout) }
        if !step.stderr.isEmpty {
            parts.append("--- stderr ---\n" + step.stderr)
        }
        return parts.joined(separator: "\n")
    }

    private func taskSummaryText(_ task: AITask) -> String {
        let targets = task.targets.map(\.name).joined(separator: "、")
        let unknown = task.steps.filter { $0.state.isUnknown }.count
        var lines: [String] = []
        lines.append("任务：\(task.userRequest)")
        if !targets.isEmpty { lines.append("目标服务器：\(targets)") }
        lines.append("状态：\(task.state.label)")
        lines.append("权限：\(task.approvalMode.label)")
        let started = task.startedAt?.formatted(date: .abbreviated, time: .shortened) ?? "-"
        lines.append("开始：\(started) · 耗时：\(taskElapsed(task) ?? "-")")
        lines.append("步骤：成功 \(task.succeededSteps) / 失败 \(task.failedSteps) / 未知 \(unknown) / 共 \(task.steps.count)")
        if !task.cancelReason.isEmpty { lines.append("说明：\(task.cancelReason)") }
        return lines.joined(separator: "\n")
    }

    private func taskCommandsText(_ task: AITask) -> String {
        guard !task.steps.isEmpty else { return "" }
        var lines = ["# 任务命令记录（\(task.state.label)）"]
        for (index, step) in task.steps.enumerated() {
            lines.append("\(index + 1). [\(step.state.rawValue)] \(step.title)")
            if !step.commandText.isEmpty { lines.append(step.commandText) }
        }
        return lines.joined(separator: "\n")
    }

    private func taskResultText(_ task: AITask) -> String {
        guard !task.steps.isEmpty else { return "" }
        var lines = ["任务结果：\(task.state.label)"]
        for (index, step) in task.steps.enumerated() {
            var head = "\(index + 1). \(step.title) [\(step.state.rawValue)]"
            if let code = step.exitCode { head += " exit=\(code)" }
            lines.append(head)
            if !step.errorMessage.isEmpty { lines.append("错误：\(step.errorMessage)") }
            let output = stepOutputText(step)
            if !output.isEmpty { lines.append(output) }
        }
        return lines.joined(separator: "\n")
    }

    private func taskFailureText(_ task: AITask) -> String {
        let failed = task.steps.filter { $0.state.isFailure || $0.state.isUnknown }
        guard !failed.isEmpty else { return "" }
        let lines = failed.map { step -> String in
            let reason = step.errorMessage.isEmpty ? step.state.rawValue : step.errorMessage
            return "- \(step.title) [\(step.state.rawValue)]：\(reason)"
        }
        return (["失败与未知步骤："] + lines).joined(separator: "\n")
    }

    private func taskIcon(_ state: AITaskState) -> String {
        switch state {
        case .completed: return "checkmark.circle.fill"
        case .partiallyCompleted: return "exclamationmark.circle.fill"
        case .failed, .rejected: return "xmark.circle.fill"
        case .cancelled, .interrupted: return "slash.circle.fill"
        case .awaitingApproval: return "hand.raised.fill"
        default: return "gearshape.2.fill"
        }
    }

    private func stepIcon(_ state: AITaskStepState) -> String {
        switch state {
        case .succeeded: return "checkmark.circle.fill"
        case .failed: return "xmark.circle.fill"
        case .rejected: return "hand.raised.fill"
        case .cancelled: return "slash.circle.fill"
        case .awaitingApproval: return "clock.fill"
        case .running: return "arrow.triangle.2.circlepath"
        case .unknown: return "questionmark.circle.fill"
        case .pending, .skipped: return "circle"
        }
    }

    private func stepColor(_ state: AITaskStepState) -> Color {
        switch state {
        case .succeeded: return TermFlowPalette.statusOK
        case .failed: return TermFlowPalette.statusError
        case .rejected: return TermFlowPalette.statusWarn
        case .unknown: return TermFlowPalette.statusWarn
        case .running, .awaitingApproval: return TermFlowPalette.statusInfo
        default: return TermFlowPalette.textTertiary
        }
    }

    // MARK: 访问模式与计划模式

    private var approvalMode: AIApprovalMode {
        store.activeConversation?.approvalMode ?? .readOnly
    }

    private var planningMode: Bool {
        store.activePlanningMode
    }

    /// 输入区中的模式胶囊（点击弹出模式菜单）
    private var modeButton: some View {
        Button {
            showModeMenu.toggle()
        } label: {
            HStack(spacing: 4) {
                Image(systemName: approvalMode.systemImage)
                    .font(.system(size: 10))
                Text(approvalMode.label)
                    .font(.system(size: 10, weight: .medium))
                Image(systemName: "chevron.up")
                    .font(.system(size: 7, weight: .semibold))
            }
            .foregroundStyle(TermFlowPalette.textSecondary)
            .padding(.horizontal, 9)
            .frame(height: 24)
            .background(
                RoundedRectangle(cornerRadius: 7)
                    .fill(TermFlowPalette.segmentTrack)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .clickableCursor()
        .help("\(approvalMode.label)：\(approvalMode.detail)")
        .popover(isPresented: $showModeMenu, arrowEdge: .bottom) {
            modePopover
        }
    }

    private var modePopover: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(AIApprovalMode.allCases) { mode in
                Button {
                    store.setApprovalMode(mode)
                } label: {
                    HStack(spacing: 9) {
                        Image(systemName: mode.systemImage)
                            .font(.system(size: 13))
                            .frame(width: 18)
                            .foregroundStyle(TermFlowPalette.textSecondary)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(mode.label)
                                .font(.system(size: 12.5, weight: mode == approvalMode ? .semibold : .regular))
                                .foregroundStyle(TermFlowPalette.textPrimary)
                            Text(mode.permissionSummary)
                                .font(.system(size: 9))
                                .foregroundStyle(TermFlowPalette.textTertiary)
                        }
                        Spacer(minLength: 8)
                        if mode == approvalMode {
                            Image(systemName: "checkmark")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(TermFlowPalette.textPrimary)
                        }
                    }
                    .padding(.horizontal, 8)
                    .frame(height: 38)
                    .background(
                        RoundedRectangle(cornerRadius: 7)
                            .fill(mode == approvalMode
                                  ? TermFlowPalette.rowSelected.opacity(0.7)
                                  : Color.clear)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .clickableCursor()
            }
        }
        .padding(8)
        .frame(width: 244)
        .background(TermFlowPalette.panelBackground)
    }

    // MARK: 输入区

    /// 风险提示脚注（常驻）：细分割线 + 居中小字，不占过多空间
    private var disclaimerFooter: some View {
        VStack(spacing: 0) {
            Divider().overlay(TermFlowPalette.divider)
            Text("AI操作存在风险，请核实重要信息及审慎操作")
                .font(.system(size: 9))
                .foregroundStyle(TermFlowPalette.textTertiary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 5)
                .background(TermFlowPalette.panelBackground)
        }
    }

    private var composer: some View {
        VStack(spacing: 0) {
            // 会话区与输入区的严格分界：细分割线，上方留白属于会话滚动视口
            Divider().overlay(TermFlowPalette.divider)
            // 服务器选择（v0.28.75：参照设计稿的紧凑触发器）
            HStack {
                Button {
                    showServerPicker.toggle()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "server.rack")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(TermFlowPalette.textSecondary)
                        Text(serverTriggerTitle)
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(TermFlowPalette.textPrimary)
                            .lineLimit(1)
                        if store.activeTargetConfigIDs.count > 1 {
                            Text("\(store.activeTargetConfigIDs.count)")
                                .font(.system(size: 8.5, weight: .semibold, design: .monospaced))
                                .foregroundStyle(TermFlowPalette.textSecondary)
                                .padding(.horizontal, 4)
                                .padding(.vertical, 1)
                                .background(Capsule().fill(TermFlowPalette.controlBackground))
                        }
                        if targetConfig != nil {
                            Circle()
                                .fill(targetIsOnline
                                      ? TermFlowPalette.statusOK
                                      : TermFlowPalette.textTertiary.opacity(0.5))
                                .frame(width: 5, height: 5)
                        }
                        Image(systemName: showServerPicker ? "chevron.up" : "chevron.up.chevron.down")
                            .font(.system(size: 8, weight: .semibold))
                            .foregroundStyle(TermFlowPalette.textTertiary)
                    }
                    .padding(.horizontal, 10)
                    .frame(height: 30)
                    .background(
                        RoundedRectangle(cornerRadius: 8)
                            .fill(TermFlowPalette.segmentTrack)
                    )
                    .contentShape(RoundedRectangle(cornerRadius: 8))
                }
                .buttonStyle(.plain)
                .clickableCursor()
                .help("选择本次对话要分析的服务器；仅 SSH 会话可选，工具执行作用于首个选中的服务器")
                .accessibilityIdentifier("ai.serverSelector")
                .popover(isPresented: $showServerPicker, arrowEdge: .top) {
                    serverPickerPopover
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.top, 6)

            // 输入卡片
            VStack(spacing: 6) {
                ZStack(alignment: .topLeading) {
                    if store.draft.isEmpty {
                        Text("描述任务，变更前会请求你批准…")
                            .font(.system(size: 11))
                            .foregroundStyle(TermFlowPalette.textTertiary)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 6)
                            .allowsHitTesting(false)
                    }
                    TextEditor(text: $store.draft)
                        .font(.system(size: 11))
                        .foregroundStyle(TermFlowPalette.textPrimary)
                        .scrollContentBackground(.hidden)
                        .background(Color.clear)
                        .frame(minHeight: 46, maxHeight: 92)
                        .padding(.horizontal, 0)
                }

                HStack(spacing: 6) {
                    attachMenuButton
                    modeButton
                    Spacer(minLength: 4)
                    contextUsagePill
                    modelMenu
                    sendButton
                }
            }
            .padding(10)
            .background(
                RoundedRectangle(cornerRadius: 12)
                    .fill(TermFlowPalette.cardBackground)
                    .overlay(
                        RoundedRectangle(cornerRadius: 12)
                            .strokeBorder(TermFlowPalette.divider)
                    )
            )
            .padding(.horizontal, 10)
            .padding(.top, 8)
            .padding(.bottom, 10)
        }
        // v0.28.100：输入区不再铺灰底，与 AI 面板白色底连成一片
        .background(TermFlowPalette.panelBackground)
    }

    private var attachMenuButton: some View {
        Menu {
            Button {
                uploadAttachment()
            } label: {
                Label("上传附件", systemImage: "paperclip")
            }
            Menu {
                if skillStore.skills.isEmpty {
                    Button("暂无技能") {}
                        .disabled(true)
                } else {
                    ForEach(skillStore.skills) { skill in
                        Button {
                            skillStore.setEnabled(!skill.enabled, id: skill.id)
                        } label: {
                            if skill.enabled {
                                Label(skill.name, systemImage: "checkmark")
                            } else {
                                Text(skill.name)
                            }
                        }
                    }
                }
                Divider()
                Button("管理技能…") { showSkills = true }
            } label: {
                Label("技能", systemImage: "sparkles")
            }
        } label: {
            Image(systemName: "plus")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(TermFlowPalette.textSecondary)
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("上传附件 / 技能")
    }

    /// 上传文本附件：读取 UTF-8 内容并插入输入框，随消息一并发送。
    /// 限制 128 KB，二进制或超大文件直接提示，不静默截断。
    private func uploadAttachment() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.message = "选择要发送给 AI 的文本文件（上限 128 KB）"
        panel.prompt = "上传"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let data = try Data(contentsOf: url)
            guard data.count <= 128 * 1_024 else {
                attachmentError = "文件超过 128 KB，请改用更小的文本片段。"
                return
            }
            guard let text = String(data: data, encoding: .utf8) else {
                attachmentError = "仅支持 UTF-8 文本文件。"
                return
            }
            store.draft += "\n\n【附件：\(url.lastPathComponent)】\n```\n\(text)\n```"
        } catch {
            attachmentError = error.localizedDescription
        }
    }

    private var sendButton: some View {
        Group {
            if store.isGenerating {
                Button {
                    store.stopGenerating()
                } label: {
                    sendCircle(icon: "stop.fill", active: true)
                }
                .buttonStyle(.plain)
                .clickableCursor()
                .help("停止生成")
            } else {
                Button {
                    if let selection = resolvedModelSelection {
                        store.send(provider: selection.provider, model: selection.model)
                    } else if isConversationSelectionStale {
                        // 会话曾显式选择模型且已失效：阻止发送，留在原对话提示重新选择
                        store.reportConversationModelUnavailable()
                    } else {
                        // 无可用模型：沿用既有未配置处理（本地提示，不构造空请求）
                        store.send(provider: nil, model: nil)
                    }
                } label: {
                    sendCircle(icon: "arrow.up", active: store.canSend)
                }
                .buttonStyle(.plain)
                .disabled(!store.canSend)
                .clickableCursor()
                .help("发送")
            }
        }
    }

    // MARK: 模型选择（按会话）

    /// 解析优先级：会话显式选择（必须仍存在）→ 全局默认（仅当会话从未选择）→ 无可用模型
    /// 会话曾显式选择但服务提供方/模型已删除时返回 nil，**不回落全局默认**，
    /// 由发送按钮改为提示用户重新选择，避免静默换模型。
    private var resolvedModelSelection: (provider: AIProviderConfig, model: AIModelConfig)? {
        if let providerID = store.activeProviderID,
           let modelID = store.activeModelID {
            if let provider = providers.providers.first(where: { $0.id == providerID }),
               let model = providers.models.first(where: {
                   $0.providerID == providerID && $0.modelID == modelID
               }) {
                return (provider, model)
            }
            return nil
        }
        if let provider = providers.activeProvider, let model = providers.activeModel {
            return (provider, model)
        }
        return nil
    }

    /// 会话有选择但对应服务提供方/模型已删除：运行时回落全局默认，不改写数据库
    private var isConversationSelectionStale: Bool {
        guard let providerID = store.activeProviderID,
              let modelID = store.activeModelID else { return false }
        return !(providers.providers.contains { $0.id == providerID } &&
                 providers.models.contains {
                     $0.providerID == providerID && $0.modelID == modelID
                 })
    }

    /// 模型选择：Button + popover（不用 Menu——macOS borderlessButton Menu 会丢弃
    /// 复杂 label（离屏渲染实测只剩 chevron，徽标/文字/胶囊背景全被吞掉），
    /// 与服务器选择器、模式按钮统一走 Button + popover 模式。
    private var modelMenu: some View {
        Button {
            showModelMenu.toggle()
        } label: {
            HStack(spacing: 5) {
                modelBadge
                Text(modelShortName)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                    .lineLimit(1)
                    .layoutPriority(1) // 面板较窄时模型名优先于留白，不得压缩为空
                Image(systemName: showModelMenu ? "chevron.up" : "chevron.up.chevron.down")
                    .font(.system(size: 7.5, weight: .semibold))
                    .foregroundStyle(TermFlowPalette.textTertiary)
            }
            .padding(.horizontal, 8)
            .frame(height: 24)
            .frame(maxWidth: 160)
            .background(
                Capsule().fill(TermFlowPalette.segmentTrack)
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .clickableCursor()
        .disabled(store.isGenerating)
        .help(isConversationSelectionStale
              ? "会话选择的模型已失效，当前使用全局默认"
              : "选择本会话使用的模型（完整名称：\(resolvedModelSelection?.model.displayName ?? "未选择")）")
        .popover(isPresented: $showModelMenu, arrowEdge: .top) {
            modelPickerPopover
        }
    }

    /// 模型选择弹层：按 Provider 分组列出模型，当前选择打勾；底部入口进设置
    private var modelPickerPopover: some View {
        VStack(alignment: .leading, spacing: 0) {
            if providers.models.isEmpty {
                Text("未配置模型")
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                    .padding(.horizontal, 12)
                    .padding(.top, 8)
            }
            if isConversationSelectionStale {
                Text("原会话模型已失效，当前使用全局默认")
                    .font(.system(size: 9.5))
                    .foregroundStyle(TermFlowPalette.statusWarn)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
            }
            if !providers.models.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(providers.providers) { provider in
                            let models = providers.models.filter { $0.providerID == provider.id }
                            if !models.isEmpty {
                                HStack(spacing: 5) {
                                    if let preset = AIProviderPreset.preset(matching: provider) {
                                        ProviderMark(preset: preset, size: 13)
                                    }
                                    Text(provider.name)
                                        .font(.system(size: 8.5, weight: .semibold))
                                        .foregroundStyle(TermFlowPalette.textTertiary)
                                }
                                .padding(.horizontal, 12)
                                .padding(.top, 8)
                                .padding(.bottom, 2)
                                ForEach(models) { model in
                                    Button {
                                        store.setModelSelection(providerID: provider.id,
                                                                modelID: model.modelID)
                                        showModelMenu = false
                                    } label: {
                                        HStack(spacing: 6) {
                                            Image(systemName: isCurrentSelection(provider: provider,
                                                                                 model: model)
                                                  ? "checkmark" : "")
                                                .font(.system(size: 8.5, weight: .semibold))
                                                .foregroundStyle(TermFlowPalette.accent)
                                                .frame(width: 10)
                                            Text(model.displayName)
                                                .font(.system(size: 10.5))
                                                .foregroundStyle(TermFlowPalette.textPrimary)
                                                .lineLimit(1)
                                            Spacer(minLength: 0)
                                        }
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 5)
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .clickableCursor()
                                }
                            }
                        }
                    }
                }
                .frame(maxHeight: 280)
                .padding(.bottom, 4)
            }
            Divider().overlay(TermFlowPalette.divider)
            Button {
                showModelMenu = false
                openAISettings()
            } label: {
                Label("打开 AI 服务…", systemImage: "gearshape")
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .clickableCursor()
        }
        .frame(width: 240)
        .background(TermFlowPalette.panelBackground)
    }

    // MARK: 模型按钮视觉（厂商徽标 + 模型简称）

    /// 按钮内徽标：优先用模型管理页同款官方厂商 logo（Resources/ProviderLogos），
    /// 预设未匹配（自定义服务商）时退回字母方块
    private var modelBadge: some View {
        Group {
            if let provider = resolvedModelSelection?.provider,
               let preset = AIProviderPreset.preset(matching: provider) {
                ProviderMark(preset: preset, size: 14)
            } else {
                letterBadge
            }
        }
    }

    /// 兜底徽标：深色圆角方块 + 白色厂商字母
    private var letterBadge: some View {
        let letter = AIModelNaming.providerBadgeLetter(
            provider: resolvedModelSelection?.provider,
            modelID: resolvedModelSelection?.model.modelID ?? "")
        return Text(letter)
            .font(.system(size: 8, weight: .bold, design: .rounded))
            .foregroundStyle(.white)
            .frame(width: 13, height: 13)
            .background(
                RoundedRectangle(cornerRadius: 3.5)
                    .fill(TermFlowPalette.textPrimary.opacity(letter.isEmpty ? 0 : 0.85))
            )
    }

    /// 模型简称：剥离日期快照 / 版本后缀（完整名称仍在菜单里展示）
    private var modelShortName: String {
        guard let selection = resolvedModelSelection else { return "选择模型" }
        let raw = selection.model.displayName.isEmpty
            ? selection.model.modelID
            : selection.model.displayName
        let short = AIModelNaming.shortModelName(displayName: raw,
                                                 modelID: selection.model.modelID)
        return short.isEmpty ? raw : short
    }

    // MARK: 上下文用量管理区（模型按钮左侧）

    /// 环形进度图标：环弧填充比例 = 当前上下文用量占比；点击弹「用量详情 + 大小调整」。
    /// 无会话用量数据时显示空环（不再显示「—」占位文本）。
    private var contextUsagePill: some View {
        let usage = store.contextUsage(for: store.activeConversationID)
        let ratio = usage.map { usage in
            usage.budgetTokens > 0
                ? min(1, Double(usage.usedTokens) / Double(usage.budgetTokens))
                : 0
        } ?? 0
        let tint: Color = ratio > 0.85 ? TermFlowPalette.statusWarn : TermFlowPalette.accent
        return ZStack {
            Circle()
                .stroke(TermFlowPalette.segmentTrack, style: StrokeStyle(lineWidth: 2.4))
            Circle()
                .trim(from: 0, to: ratio > 0 ? max(ratio, 0.04) : 0)
                .stroke(tint, style: StrokeStyle(lineWidth: 2.4, lineCap: .round))
                .rotationEffect(.degrees(-90))
        }
        .frame(width: 14, height: 14)
        .padding(5) // 24pt 命中区，与其他控件对齐
        .contentShape(Circle())
        .onTapGesture { showContextManager = true }
        .clickableCursor()
        .help(usage != nil
              ? "上下文用量 \(Int((ratio * 100).rounded()))%——点击查看详情与调整大小"
              : "上下文用量与大小调整")
        .popover(isPresented: $showContextManager, arrowEdge: .top) {
            ContextUsageManagerPopover(usage: usage,
                                       modelInputLimit: resolvedModelSelection?.model.contextInputTokens)
        }
    }

    private func isCurrentSelection(provider: AIProviderConfig,
                                    model: AIModelConfig) -> Bool {
        if let providerID = store.activeProviderID,
           let modelID = store.activeModelID {
            return providerID == provider.id && modelID == model.modelID
        }
        return providers.activeProvider?.id == provider.id
            && providers.activeModel?.modelID == model.modelID
    }

    /// 统一跳转：设置窗口未开启时先暂存目标页，再打开设置
    private func openAISettings() {
        SettingsView.pendingSection = .aiService
        NotificationCenter.default.post(name: .termFlowShowAIService, object: nil)
        openWindow(id: TermFlowAppDelegate.settingsWindowID)
    }

    private func sendCircle(icon: String, active: Bool) -> some View {
        Image(systemName: icon)
            .font(.system(size: 11, weight: .bold))
            .foregroundStyle(.white)
            .frame(width: 26, height: 26)
            .background(
                Circle().fill(active
                              ? TermFlowPalette.accent
                              : TermFlowPalette.textTertiary.opacity(0.35))
            )
    }

    // MARK: 服务器选择弹窗（多选，仅 SSH）

    private var sshSessions: [SessionConfig] {
        appState.store.sessions.filter { $0.proto == .ssh }
    }

    /// 已选中的 SSH 服务器数量（RDP / VNC 等协议不计入）
    private var selectedSSHCount: Int {
        let sshIDs = Set(sshSessions.map(\.id))
        return store.activeTargetConfigIDs.filter { sshIDs.contains($0) }.count
    }

    private var groupedSessions: [(String, [SessionConfig])] {
        let groups = Dictionary(grouping: appState.store.sessions) { config -> String in
            config.group.trimmingCharacters(in: .whitespaces).isEmpty ? "未分组" : config.group
        }
        return groups
            .map { ($0.key, $0.value.sorted { $0.displayName < $1.displayName }) }
            .sorted { lhs, rhs in
                if lhs.0 == "未分组" { return false }
                if rhs.0 == "未分组" { return true }
                return lhs.0 < rhs.0
            }
    }

    private var serverPickerPopover: some View {
        VStack(spacing: 0) {
            HStack(alignment: .top, spacing: 10) {
                RoundedRectangle(cornerRadius: 9)
                    .fill(TermFlowPalette.accent.opacity(0.10))
                    .frame(width: 34, height: 34)
                    .overlay(
                        Image(systemName: "server.rack")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(TermFlowPalette.accent)
                    )
                VStack(alignment: .leading, spacing: 2) {
                    Text("选择服务器")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(TermFlowPalette.textPrimary)
                    Text("已选 \(selectedSSHCount) / \(sshSessions.count) 台 SSH 服务器")
                        .font(.system(size: 11))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                }
                Spacer(minLength: 8)
                Button {
                    showServerPicker = false
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                        .frame(width: 20, height: 20)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .clickableCursor()
                .help("关闭")
            }
            .padding(.horizontal, 16)
            .padding(.top, 16)
            .padding(.bottom, 12)

            HStack {
                Button("全选") {
                    appState.setAITargetServers(sshSessions.map(\.id))
                }
                .buttonStyle(.plain)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(sshSessions.isEmpty
                                 ? TermFlowPalette.textTertiary
                                 : TermFlowPalette.textPrimary)
                .disabled(sshSessions.isEmpty)
                .clickableCursor()
                Spacer(minLength: 4)
                Button("清空") {
                    appState.setAITargetServers([])
                }
                .buttonStyle(.plain)
                .font(.system(size: 11.5))
                .foregroundStyle(TermFlowPalette.textTertiary)
                .disabled(selectedSSHCount == 0)
                .clickableCursor()
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 10)

            Divider().overlay(TermFlowPalette.divider)

            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(groupedSessions, id: \.0) { name, configs in
                        serverGroupHeader(name: name, count: configs.count)
                        if !collapsedServerGroups.contains(name) {
                            ForEach(configs) { config in
                                serverRow(config)
                            }
                        }
                    }
                    if appState.store.sessions.isEmpty {
                        Text("暂无服务器配置")
                            .font(.system(size: 10.5))
                            .foregroundStyle(TermFlowPalette.textTertiary)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 16)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
            }
            .frame(maxHeight: 330)

            Divider().overlay(TermFlowPalette.divider)

            Text("仅支持选择 SSH 会话")
                .font(.system(size: 10.5))
                .foregroundStyle(TermFlowPalette.textTertiary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
        }
        .frame(width: 340)
        .background(TermFlowPalette.panelBackground)
    }

    private func serverGroupHeader(name: String, count: Int) -> some View {
        let collapsed = collapsedServerGroups.contains(name)
        return Button {
            if collapsed {
                collapsedServerGroups.remove(name)
            } else {
                collapsedServerGroups.insert(name)
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: collapsed ? "chevron.right" : "chevron.down")
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                    .frame(width: 10)
                Image(systemName: "folder")
                    .font(.system(size: 11))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                Text(name)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text("\(count)")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(TermFlowPalette.textTertiary)
            }
            .padding(.horizontal, 6)
            .frame(height: 28)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .clickableCursor()
        .padding(.top, 2)
    }

    private func serverRow(_ config: SessionConfig) -> some View {
        let isSSH = config.proto == .ssh
        let selected = store.activeTargetConfigIDs.contains(config.id)
        let isPrimary = targetConfigID == config.id
        return Button {
            guard isSSH else { return }
            var ids = store.activeTargetConfigIDs
            if let index = ids.firstIndex(of: config.id) {
                ids.remove(at: index)
            } else {
                ids.append(config.id)
            }
            appState.setAITargetServers(ids)
        } label: {
            HStack(spacing: 10) {
                RoundedRectangle(cornerRadius: 8)
                    .fill(TermFlowPalette.panelSubBackground)
                    .frame(width: 30, height: 30)
                    .overlay(
                        Image(systemName: "server.rack")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(TermFlowPalette.textTertiary)
                    )

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 5) {
                        Text(config.displayName)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(TermFlowPalette.textPrimary)
                            .lineLimit(1)
                        if !isSSH {
                            Text(config.proto.label)
                                .font(.system(size: 8.5, weight: .medium))
                                .foregroundStyle(TermFlowPalette.textTertiary)
                                .padding(.horizontal, 4)
                                .padding(.vertical, 1)
                                .background(Capsule().fill(TermFlowPalette.panelSubBackground))
                        }
                        if isPrimary, selected {
                            Text("执行")
                                .font(.system(size: 8, weight: .medium))
                                .foregroundStyle(TermFlowPalette.accent)
                                .padding(.horizontal, 4)
                                .padding(.vertical, 1)
                                .background(Capsule().fill(TermFlowPalette.accent.opacity(0.12)))
                        }
                    }
                    Text("\(config.username)@\(config.host):\(String(config.port))")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                serverCheckbox(selected: selected)
            }
            .padding(.horizontal, 6)
            .frame(height: 52)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(selected ? TermFlowPalette.rowSelected.opacity(0.55) : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!isSSH)
        .opacity(isSSH ? 1 : 0.5)
        .clickableCursor()
        .help(isSSH ? "选择 / 取消选择该服务器" : "仅支持选择 SSH 会话")
    }

    private func serverCheckbox(selected: Bool) -> some View {
        RoundedRectangle(cornerRadius: 5)
            .fill(selected ? TermFlowPalette.accent : TermFlowPalette.controlBackground)
            .frame(width: 17, height: 17)
            .overlay(
                RoundedRectangle(cornerRadius: 5)
                    .strokeBorder(selected ? TermFlowPalette.accent : TermFlowPalette.divider,
                                  lineWidth: 1.2)
            )
            .overlay(
                Image(systemName: "checkmark")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(Color.white)
                    .opacity(selected ? 1 : 0)
            )
    }

    private var serverTriggerTitle: String {
        if let config = targetConfig { return config.displayName }
        if targetConfigID != nil { return "目标服务器已删除" }
        // TF-AI-STATUS-BAR：状态条正常态已隐藏，未选择语义由选择器自身表达
        return "未选择目标"
    }
}

// MARK: - 思考过程区块（reasoning_content 展示）
//
/// 对齐主流 AI 产品交互：思考中自动展开流式文本；正文开始后自动折叠，
/// 用户可手动展开/收起（手动操作优先于自动行为）。
/// 思考与执行过程块：思考中/任务执行中自动展开流式文本，结束后自动折叠（可手动展开）。
/// steps 非空时把命令执行过程（工具调用、退出码、耗时、命令、输出）融进同一块内
/// （TF-AI-REASONING-TASKS）；internal：供离屏渲染 / 生命周期复现测试直接构造。
struct AIReasoningBlock: View {
    let reasoning: String
    /// true = 正文尚未开始输出（正在思考）
    let thinking: Bool
    /// 关联任务的执行步骤（融合展示，空 = 纯思考块）
    var steps: [AITaskStep] = []
    /// 关联任务是否仍在执行（执行中保持展开）
    var taskRunning: Bool = false

    @State private var userToggled = false
    @State private var userExpanded = false

    private var expanded: Bool { userToggled ? userExpanded : (thinking || taskRunning) }

    private var headerText: String {
        if thinking { return "思考中…" }
        return steps.isEmpty ? "思考过程" : "思考与执行过程"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Button {
                userToggled = true
                userExpanded.toggle()
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 7.5, weight: .semibold))
                    Text(headerText)
                        .font(.system(size: 9.5, weight: .medium))
                    if thinking || taskRunning {
                        // 轻量动态指示（省略号循环）
                        Text("···")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(TermFlowPalette.accent)
                            .opacity(0.7)
                    }
                    if !steps.isEmpty {
                        Text("\(steps.filter { $0.state == .succeeded }.count)/\(steps.count)")
                            .font(.system(size: 8, design: .monospaced))
                            .foregroundStyle(TermFlowPalette.textTertiary)
                    }
                }
                .foregroundStyle(TermFlowPalette.textTertiary)
                .padding(.horizontal, 5)
                .padding(.vertical, 2)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .clickableCursor()
            .help("模型的思考过程与命令执行记录；思考内容不作为对话历史发给模型")

            if expanded {
                if !reasoning.isEmpty {
                    Text(reasoning)
                        .font(.system(size: 9.5))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                        .padding(7)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            RoundedRectangle(cornerRadius: 7)
                                .fill(TermFlowPalette.panelSubBackground)
                        )
                }
                ForEach(steps) { step in
                    AIReasoningStepRow(step: step)
                }
            }
        }
    }
}

/// 融进思考过程块的执行步骤行：状态 + 标题 + 退出码/耗时 + 命令 + 可折叠输出
private struct AIReasoningStepRow: View {
    let step: AITaskStep

    @State private var showOutput = false

    private var hasOutput: Bool { !step.stdout.isEmpty || !step.stderr.isEmpty }

    private var stateIcon: String {
        switch step.state {
        case .succeeded: return "checkmark.circle.fill"
        case .failed, .rejected: return "xmark.circle.fill"
        case .cancelled: return "stop.circle"
        case .skipped: return "arrow.uturn.forward.circle"
        case .unknown: return "exclamationmark.triangle.fill"
        case .awaitingApproval: return "hand.raised.fill"
        case .pending: return "circle"
        case .running: return "circle.dotted"
        }
    }

    private var stateColor: Color {
        switch step.state {
        case .succeeded: return TermFlowPalette.statusOK
        case .failed, .rejected, .cancelled: return TermFlowPalette.statusError
        case .awaitingApproval, .unknown: return TermFlowPalette.statusWarn
        case .running: return TermFlowPalette.accent
        case .pending, .skipped: return TermFlowPalette.textTertiary
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 4) {
                Image(systemName: stateIcon)
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(stateColor)
                Text(step.title)
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if let exit = step.exitCode {
                    Text("exit \(exit)")
                        .font(.system(size: 8, design: .monospaced))
                        .foregroundStyle(exit == 0 ? TermFlowPalette.statusOK
                                                   : TermFlowPalette.statusError)
                }
                if let duration = step.duration {
                    Text(String(format: "%.1fs", duration))
                        .font(.system(size: 8, design: .monospaced))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                }
                if step.state == .running {
                    ProgressView()
                        .controlSize(.mini)
                        .scaleEffect(0.55)
                        .frame(width: 10, height: 10)
                }
            }
            if !step.commandText.isEmpty {
                Text(step.commandText)
                    .font(.system(size: 8.5, design: .monospaced))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                    .lineLimit(4)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !step.errorMessage.isEmpty {
                Text(step.errorMessage)
                    .font(.system(size: 8.5))
                    .foregroundStyle(TermFlowPalette.statusError)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if showOutput, hasOutput {
                Text(step.stderr.isEmpty ? step.stdout
                                            : "\(step.stdout)\n[stderr] \(step.stderr)")
                    .font(.system(size: 8, design: .monospaced))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                    .lineLimit(12)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 6)
                            .fill(TermFlowPalette.panelBackground.opacity(0.6))
                    )
            }
            if hasOutput {
                Button {
                    showOutput.toggle()
                } label: {
                    HStack(spacing: 2) {
                        Image(systemName: showOutput ? "chevron.down" : "chevron.right")
                            .font(.system(size: 6.5, weight: .semibold))
                        Text(showOutput ? "收起输出" : "输出")
                            .font(.system(size: 8.5))
                    }
                    .foregroundStyle(TermFlowPalette.textTertiary)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .clickableCursor()
                .help("查看该步骤的命令输出（截断上限与执行记录一致）")
            }
        }
        .padding(6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 7)
                .fill(TermFlowPalette.panelSubBackground.opacity(0.7))
        )
    }
}

// MARK: - 上下文用量管理弹层（模型按钮左侧胶囊点击）
//
/// 用量详情（已用/总量、比例、分层明细）+ 上下文大小调整（分段档位按钮）。
/// 调整写入 TerminalSettings.aiContextWindowTokens，下次发送即按新预算组织输入；
/// 原始消息始终完整保存在本地，预算只影响本次发送的历史窗口。
/// internal：供离屏渲染验证直接构造。
struct ContextUsageManagerPopover: View {
    let usage: AIContextUsage?
    /// 所选模型的输入上限（contextInputTokens）；nil = 未配置，用通用档位
    var modelInputLimit: Int? = nil

    /// 档位本地镜像：保证点选后实时重渲染（TerminalSettings 不在本视图观察链上）
    @State private var budgetTokens: Int = TerminalSettings.shared.aiContextWindowTokens

    private var budget: Int { usage?.budgetTokens ?? budgetTokens }
    private var used: Int { usage?.usedTokens ?? 0 }
    private var ratio: Double {
        budget > 0 ? min(1, Double(used) / Double(budget)) : 0
    }
    /// 档位随所选模型动态变化：已知上限三档（1/4、1/2、满额），小上限两档
    private var steps: [Int] { AIModelNaming.contextBudgetTiers(modelInputLimit: modelInputLimit) }
    private var stepIndex: Int { AIModelNaming.contextBudgetIndex(for: budgetTokens, in: steps) }
    private var usageTint: Color { ratio > 0.85 ? TermFlowPalette.statusWarn : TermFlowPalette.accent }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            // 头部：标题 + 比例（右侧对齐，比例色随用量升高转警示）
            HStack(alignment: .firstTextBaseline) {
                Text("上下文用量")
                    .font(.system(size: 11.5, weight: .semibold))
                Spacer(minLength: 0)
                Text(String(format: "%.0f%%", ratio * 100))
                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(usageTint)
            }
            // 数值行 + 用量条
            VStack(alignment: .leading, spacing: 6) {
                Text("已使用 \(AIModelNaming.formatTokenCount(used)) / \(AIModelNaming.formatTokenCount(budget)) tokens（估算）")
                    .font(.system(size: 9.5))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(TermFlowPalette.segmentTrack)
                        Capsule()
                            .fill(usageTint)
                            .frame(width: geo.size.width * ratio)
                    }
                }
                .frame(height: 5)
            }

            usageRow("最近完整消息", usage.map { "\($0.recentMessageCount) 条" } ?? "尚无记录")
            usageRow("较早内容摘要",
                     usage.map { $0.compressed
                         ? "已压缩 \($0.coveredMessageCount) 条 · \($0.summaryCharacters) 字"
                         : "尚未压缩" } ?? "尚无记录")
            usageRow("任务摘要",
                     usage.map { $0.hasTaskDigest ? "已注入（运行中任务 / 待审批 / 未知状态）"
                                                  : "无任务记录" } ?? "尚无记录")

            Divider()

            // 大小调整：分段档位按钮（2-3 档，等宽胶囊，选中态强调色填充）
            VStack(alignment: .leading, spacing: 7) {
                HStack(alignment: .firstTextBaseline) {
                    Text("上下文大小")
                        .font(.system(size: 9.5))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                    Spacer(minLength: 0)
                    Text(tierCaption)
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundStyle(TermFlowPalette.textSecondary)
                }
                HStack(spacing: 6) {
                    ForEach(steps.indices, id: \.self) { index in
                        tierButton(index)
                    }
                }
            }
            Text(footerHint)
                .font(.system(size: 9))
                .foregroundStyle(TermFlowPalette.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .frame(width: 300)
        .background(TermFlowPalette.panelBackground)
        .onAppear {
            let setting = TerminalSettings.shared.aiContextWindowTokens
            if let limit = modelInputLimit, setting > limit {
                // 当前预算超出所选模型上限：钳回上限并落盘，避免下次发送超限
                budgetTokens = limit
                TerminalSettings.shared.aiContextWindowTokens = limit
            } else {
                // 旧设置值可能不在当前模型的档位序列里（如旧默认 8K vs 档位 250K 起）：
                // 吸附到最近档位并落盘，保证选中高亮与实际发送预算一致
                let snapped = steps[AIModelNaming.contextBudgetIndex(for: setting, in: steps)]
                budgetTokens = snapped
                if snapped != setting {
                    TerminalSettings.shared.aiContextWindowTokens = snapped
                }
            }
        }
    }

    /// 右侧档位说明：默认档标「默认」，顶档且模型有上限时标「最大」
    private var tierCaption: String {
        if stepIndex == 0 { return "当前 \(AIModelNaming.formatTokenCount(budgetTokens)) · 默认" }
        if steps.last == steps[stepIndex], modelInputLimit != nil {
            return "当前 \(AIModelNaming.formatTokenCount(budgetTokens)) · 最大"
        }
        return "当前 \(AIModelNaming.formatTokenCount(budgetTokens))"
    }

    private func tierButton(_ index: Int) -> some View {
        let selected = index == stepIndex
        return Button {
            let tokens = steps[index]
            budgetTokens = tokens
            TerminalSettings.shared.aiContextWindowTokens = tokens
        } label: {
            Text(AIModelNaming.formatTokenCount(steps[index]))
                .font(.system(size: 10.5, weight: selected ? .semibold : .medium))
                .monospacedDigit()
                .foregroundStyle(selected ? usageTint : TermFlowPalette.textSecondary)
                .frame(maxWidth: .infinity)
                .frame(height: 26)
                .background(
                    RoundedRectangle(cornerRadius: 7)
                        .fill(selected ? usageTint.opacity(0.12) : TermFlowPalette.segmentTrack)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7)
                        .strokeBorder(selected ? usageTint.opacity(0.45) : .clear, lineWidth: 1)
                )
        }
        .buttonStyle(.plain)
        .clickableCursor()
        .help("发送时保留 \(AIModelNaming.formatTokenCount(steps[index])) tokens 的历史窗口")
    }

    private var footerHint: String {
        var hint = "上下文越大，发送时保留的完整历史越多；原始消息始终完整保存在本地，预算只影响本次发送给模型的内容。"
        if let limit = modelInputLimit {
            hint += "档位已按当前模型上限（\(AIModelNaming.formatTokenCount(limit))）约束。"
        }
        return hint
    }

    private func usageRow(_ title: String, _ value: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(title)
                .font(.system(size: 9.5))
                .foregroundStyle(TermFlowPalette.textTertiary)
                .frame(width: 78, alignment: .leading)
            Text(value)
                .font(.system(size: 9.5))
                .foregroundStyle(TermFlowPalette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
    }
}
