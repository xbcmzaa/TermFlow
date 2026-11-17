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
    @State private var showModeMenu = false
    @State private var showServerPicker = false
    @State private var showContextInfo = false
    /// 任务面板收起状态：收起后只保留一行标题，消息区自动回收空间
    @State private var taskPanelCollapsed = false
    @State private var collapsedServerGroups: Set<String> = []
    @State private var showSkills = false
    @State private var attachmentError: String?
    /// 任务卡片复制反馈（token 用于区分不同复制项）
    @State private var taskCopyToken: String?
    @State private var taskCopyReset: Task<Void, Never>?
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
            taskPanel
            // Phase 11：轻量服务器状态条（目标 / 连接 / 权限），不要求用户确认
            contextStatusBar
            composer
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(TermFlowPalette.panelBackground)
        .termFlowOverlayScrollers()
        .onAppear {
            if store.activePlanningMode { store.setPlanningMode(false) }
        }
        .onChange(of: store.activeConversationID) { _, _ in
            // 计划模式入口已移除；历史会话若仍为打开状态，切换时复位，避免无法关闭
            if store.activePlanningMode { store.setPlanningMode(false) }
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
#endif
        }
    }

    /// 持久化失败提示：明确告知用户，不静默丢失
    private func persistenceBanner(_ message: String) -> some View {
        HStack(alignment: .top, spacing: 6) {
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

    private var isConfigured: Bool {
        guard let provider = providers.activeProvider else { return false }
        if provider.requiresAPIKey { return providers.hasAPIKey(for: provider.id) }
        return true
    }

    private var header: some View {
        HStack(spacing: 6) {
            iconButton("clock.arrow.circlepath", help: "历史会话") {
                showHistory.toggle()
            }
            .popover(isPresented: $showHistory, arrowEdge: .top) {
                AIConversationHistoryPopover(store: store) { showHistory = false }
            }

            statusPill

            if let usage = store.contextUsage(for: store.activeConversationID) {
                Button {
                    showContextInfo.toggle()
                } label: {
                    Image(systemName: "rectangle.stack")
                        .font(.system(size: 9))
                        .foregroundStyle(usage.compressed
                                         ? TermFlowPalette.textSecondary
                                         : TermFlowPalette.textTertiary)
                        .frame(width: 18, height: 18)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .clickableCursor()
                .help("上下文使用情况（压缩风险与任务摘要）")
                .popover(isPresented: $showContextInfo, arrowEdge: .top) {
                    contextInfoPopover(usage)
                }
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

    private var statusPill: some View {
        // 会话显式选择的模型失效时优先展示「不可用」，不冒充全局默认模型
        let stale = isConversationSelectionStale
        let tint: Color = stale
            ? TermFlowPalette.statusWarn
            : (isConfigured ? TermFlowPalette.statusOK : TermFlowPalette.statusError)
        return HStack(spacing: 4) {
            Circle()
                .fill(tint)
                .frame(width: 5, height: 5)
            Text(stale ? "会话模型不可用" : (isConfigured ? providers.modelLabel : "未配置"))
                .font(.system(size: 9.5, weight: .medium))
                .lineLimit(1)
                .foregroundStyle(stale || !isConfigured ? tint : TermFlowPalette.textSecondary)
        }
        .padding(.horizontal, 8)
        .frame(height: 20)
        .background(Capsule().fill(tint.opacity(0.12)))
        .onTapGesture { openAISettings() }
        .help(stale
              ? "原会话模型已不可用，需重新选择；不会自动改用全局默认模型"
              : (isConfigured ? "当前模型：\(statusText)" : "点击配置 AI 服务"))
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

    /// Provider / 模型状态（只显示是否存在密钥，绝不显示密钥内容）
    private var statusText: String {
        guard let provider = providers.activeProvider else {
            return "未配置 · 未选择模型"
        }
        var parts = [providers.providerLabel, providers.modelLabel]
        if provider.requiresAPIKey, !providers.hasAPIKey(for: provider.id) {
            parts.append("未配置密钥")
        }
        return parts.joined(separator: " · ")
    }

    // MARK: 上下文使用情况（Phase 12-C）

    /// 按需查看，不在主界面常驻 Token 统计
    private func contextInfoPopover(_ usage: AIContextUsage) -> some View {
        let ratio = usage.budgetTokens > 0
            ? min(1, Double(usage.usedTokens) / Double(usage.budgetTokens))
            : 0
        return VStack(alignment: .leading, spacing: 8) {
            Text("模型上下文")
                .font(.system(size: 11.5, weight: .semibold))
            Text("\(usage.usedTokens) / \(usage.budgetTokens) tokens（估算）")
                .font(.system(size: 9.5, design: .monospaced))
                .foregroundStyle(TermFlowPalette.textSecondary)
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(TermFlowPalette.segmentTrack)
                    Capsule()
                        .fill(ratio > 0.85 ? TermFlowPalette.statusWarn : TermFlowPalette.accent)
                        .frame(width: max(2, geo.size.width * ratio))
                }
            }
            .frame(height: 5)
            contextInfoRow("最近完整消息", "\(usage.recentMessageCount) 条")
            contextInfoRow("较早内容摘要", usage.compressed
                           ? "已压缩 \(usage.coveredMessageCount) 条 · \(usage.summaryCharacters) 字"
                           : "尚未压缩")
            contextInfoRow("任务摘要", usage.hasTaskDigest
                           ? "已注入（运行中任务 / 待审批 / 未知状态）"
                           : "无任务记录")
            contextInfoRow("更新时间", usage.updatedAt.formatted(date: .omitted, time: .shortened))
            Text("压缩只影响本次发送给模型的内容；原始消息与任务记录完整保存在本地。")
                .font(.system(size: 9))
                .foregroundStyle(TermFlowPalette.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .frame(width: 286)
    }

    private func contextInfoRow(_ title: String, _ value: String) -> some View {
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

    // MARK: 消息区

    private var messageList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    if isConversationSelectionStale {
                        staleModelBanner
                    }
                    if let conversation = store.activeConversation, conversation.messages.isEmpty {
                        emptyState
                    } else if let conversation = store.activeConversation {
                        ForEach(conversation.messages) { message in
                            messageRow(message)
                                .id(message.id)
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 14)
            }
            .onChange(of: store.activeConversation?.messages.count ?? 0) { _, _ in
                scrollToBottom(proxy)
            }
            .onChange(of: store.activeConversation?.messages.last?.content) { _, _ in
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

    @ViewBuilder
    private func messageRow(_ message: AIAssistantStore.Message) -> some View {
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
                    if message.content.isEmpty, message.state == .streaming {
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
                                if let newest = ops.taskHistory(
                                    conversationID: store.activeConversationID
                                ).first {
                                    taskExpansion[newest.id] = true
                                }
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

    /// 上下文准备状态（仅展示，不要求用户确认）
    private var preparationPhase: AIServerContextCoordinator.Phase {
        contextCoordinator.phase(for: store.activeConversationID)
    }

    private var contextState: ServerContextState? {
        context.state(for: store.activeConversationID)
    }

    /// 自动解析出的目标（未显式选择时也能展示「AI 正在操作哪台服务器」）
    private var autoResolvedTarget: AIResolvedTarget? {
        if let config = targetConfig {
            return AIResolvedTarget(configID: config.id,
                                    runtimeSessionID: targetTerminal?.id ?? config.id,
                                    displayName: config.displayName,
                                    source: .conversation)
        }
        switch appState.resolveAITarget(conversationID: store.activeConversationID) {
        case .resolved(let target): return target
        default: return nil
        }
    }

    private var requiresTargetChoice: Bool {
        if case .needsChoice = appState.resolveAITarget(conversationID: store.activeConversationID) {
            return true
        }
        return false
    }

    /// 已选服务器中有未连接项（多服务器诊断会因缺少连接而无法开始）
    private var disconnectedSelectedTargetNames: [String] {
        store.activeTargetConfigIDs.compactMap { id in
            guard let config = appState.store.sessions.first(where: { $0.id == id }) else { return nil }
            return appState.aiSSHTerminal(for: id) == nil ? config.displayName : nil
        }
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
    private var unresolvedUnknownBanner: some View {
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

    @ViewBuilder
    private var taskPanel: some View {
        if !unresolvedUnknownBlocks.isEmpty {
            unresolvedUnknownBanner
        }
        let history = conversationTasks
        if !history.isEmpty {
            VStack(spacing: 0) {
                Divider().overlay(TermFlowPalette.divider)
                taskPanelHeader(history)
                if !taskPanelCollapsed {
                    ScrollView {
                        VStack(spacing: 4) {
                            ForEach(Array(history.enumerated()), id: \.element.id) { index, task in
                                taskCard(task, isNewest: index == 0)
                            }
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 6)
                    }
                    .frame(maxHeight: 240)
                    .termFlowOverlayScrollers()
                }
            }
            .background(TermFlowPalette.panelSubBackground)
        }
    }

    /// 任务面板标题栏：可收起 / 展开，收起后仍能看到任务数与运行状态
    private func taskPanelHeader(_ history: [AITask]) -> some View {
        let running = ops.isRunning(conversationID: store.activeConversationID)
        let newest = history.first
        return HStack(spacing: 4) {
            Button {
                taskPanelCollapsed.toggle()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: taskPanelCollapsed ? "chevron.right" : "chevron.down")
                        .font(.system(size: 8, weight: .semibold))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                    Text("AI 任务")
                        .font(.system(size: 9, weight: .medium))
                        .foregroundStyle(TermFlowPalette.textSecondary)
                    Text("\(history.count)")
                        .font(.system(size: 8.5, design: .monospaced))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                    if taskPanelCollapsed, let newest {
                        Text(newest.state.label)
                            .font(.system(size: 8.5))
                            .foregroundStyle(taskStateColor(newest))
                            .lineLimit(1)
                        Text(taskTitleText(newest))
                            .font(.system(size: 8.5))
                            .foregroundStyle(TermFlowPalette.textTertiary)
                            .lineLimit(1)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .clickableCursor()
            .help(taskPanelCollapsed ? "展开任务列表" : "收起任务列表（任务照常执行）")

            Spacer(minLength: 4)
            if running {
                ProgressView()
                    .controlSize(.mini)
                    .scaleEffect(0.6)
                    .frame(width: 12, height: 10)
            }
            Button {
                taskPanelCollapsed.toggle()
            } label: {
                Text(taskPanelCollapsed ? "展开" : "收起")
                    .font(.system(size: 8.5))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                    .padding(.horizontal, 4)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .clickableCursor()
            .help(taskPanelCollapsed ? "展开任务列表" : "收起任务列表（任务照常执行）")
        }
        .padding(.horizontal, 10)
        .frame(height: 24)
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

    /// 轻量服务器状态条：目标、SSH 连接、权限模式；不要求用户确认
    private var contextStatusBar: some View {
        Group {
            if autoResolvedTarget != nil || requiresTargetChoice || contextState != nil {
                HStack(spacing: 5) {
                    Circle()
                        .fill(statusColor)
                        .frame(width: 5, height: 5)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(statusTitle)
                            .font(.system(size: 9.5, weight: .medium))
                            .foregroundStyle(TermFlowPalette.textSecondary)
                        Text(statusDetail)
                            .font(.system(size: 8.5))
                            .foregroundStyle(TermFlowPalette.textTertiary)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 4)
                    if store.isGenerating {
                        ProgressView()
                            .controlSize(.mini)
                            .scaleEffect(0.7)
                            .frame(width: 20)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(TermFlowPalette.panelSubBackground)
                .overlay(alignment: .top) {
                    Rectangle().fill(TermFlowPalette.divider).frame(height: 1)
                }
            }
        }
    }

    private var statusTitle: String {
        switch preparationPhase {
        case .preparing:
            return "正在识别服务器并获取诊断上下文…"
        case .failed:
            return "服务器上下文不可用"
        case .ready, .idle:
            break
        }
        if requiresTargetChoice { return "多台服务器 · 需要选择目标" }
        if let target = autoResolvedTarget {
            let online = appState.aiSSHTerminal(for: target.configID) != nil
            return "AI 操作目标：\(target.displayName)\(online ? "" : "（未连接）")"
        }
        if case .identityConflict(let conflict)? = contextState {
            return "服务器身份异常：\(conflictText(conflict))"
        }
        return "未检测到可操作的服务器"
    }

    private var statusDetail: String {
        switch preparationPhase {
        case .preparing:
            return "自动校验连接与服务器身份；不需要手动附加"
        case .failed(let message):
            return message
        case .ready, .idle:
            break
        }
        if requiresTargetChoice {
            return "已连接多台服务器，请先在输入框上方选择目标；AI 不会自行选择"
        }
        if !disconnectedSelectedTargetNames.isEmpty {
            let names = disconnectedSelectedTargetNames.prefix(3).joined(separator: "、")
            return "「\(names)」未连接 · 多服务器诊断需要全部连接；可先在输入框上方取消选择"
        }
        if case .identityDegraded(let reasons)? = contextState {
            return "身份降级：\(degradedText(reasons)) · 权限：\(approvalMode.label)"
        }
        if let target = autoResolvedTarget,
           appState.aiSSHTerminal(for: target.configID) != nil {
            return "SSH 已连接 · 权限：\(approvalMode.label) · \(capabilitySummary)"
        }
        return "权限：\(approvalMode.label) · 连接服务器后 AI 会自动读取必要信息"
    }

    private var statusColor: Color {
        switch preparationPhase {
        case .preparing:
            return TermFlowPalette.accent
        case .failed:
            return TermFlowPalette.statusError
        case .ready:
            return TermFlowPalette.statusOK
        case .idle:
            break
        }
        if requiresTargetChoice { return TermFlowPalette.statusWarn }
        if !disconnectedSelectedTargetNames.isEmpty { return TermFlowPalette.statusWarn }
        if case .identityConflict? = contextState { return TermFlowPalette.statusError }
        if let target = autoResolvedTarget,
           appState.aiSSHTerminal(for: target.configID) != nil {
            return TermFlowPalette.statusOK
        }
        return TermFlowPalette.textTertiary
    }

    private func degradedText(_ reasons: Set<ServerIdentityDegradedReason>) -> String {
        reasons.map { reason in
            switch reason {
            case .hostKeyUnavailable: return "Host Key 不可用"
            case .machineIDUnavailable: return "machine-id 不可用"
            case .auxiliaryIncomplete: return "辅助身份信息不完整"
            case .lowConfidence: return "Host Key 与 machine-id 同时缺失"
            }
        }.sorted().joined(separator: "、")
    }

    private func conflictText(_ conflict: ServerIdentityConflict) -> String {
        switch conflict {
        case .hostKeyChanged: return "Host Key 与绑定时不一致"
        case .machineIDChanged: return "machine-id 与绑定时不一致"
        case .hostnameChanged: return "主机名与绑定时不一致"
        case .osChanged: return "操作系统信息与绑定时不一致"
        case .kernelChanged: return "内核版本与绑定时不一致"
        case .bootTimeChanged: return "启动时间与绑定时不一致"
        case .untrustedHostKey: return "本次握手指纹与已信任指纹不一致"
        }
    }

    // MARK: 访问模式与计划模式

    private var approvalMode: AIApprovalMode {
        store.activeConversation?.approvalMode ?? .readOnly
    }

    private var planningMode: Bool {
        store.activePlanningMode
    }

    /// 当前模式下可执行的范围（状态条用，不夸大能力）
    private var capabilitySummary: String {
        switch approvalMode {
        case .readOnly: return "可执行：服务器信息查询与诊断"
        case .manual: return "可执行：经批准的文件/软件包/服务变更"
        case .fullAccess: return "可执行：授权范围内自主变更（高风险仍需确认）"
        }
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
    }

    // MARK: 输入区

    private var composer: some View {
        VStack(spacing: 0) {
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
            .padding(.top, 8)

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

    private var modelMenu: some View {
        Menu {
            if providers.models.isEmpty {
                Button("打开 AI 服务…") { openAISettings() }
            } else {
                if isConversationSelectionStale {
                    Text("原会话模型已失效，当前使用全局默认")
                }
                ForEach(providers.providers) { provider in
                    let models = providers.models.filter { $0.providerID == provider.id }
                    if !models.isEmpty {
                        Section(provider.name) {
                            ForEach(models) { model in
                                Button {
                                    store.setModelSelection(providerID: provider.id,
                                                            modelID: model.modelID)
                                } label: {
                                    if isCurrentSelection(provider: provider, model: model) {
                                        Label(model.displayName, systemImage: "checkmark")
                                    } else {
                                        Text(model.displayName)
                                    }
                                }
                            }
                        }
                    }
                }
                Divider()
                Button("打开 AI 服务…") { openAISettings() }
            }
        } label: {
            HStack(spacing: 4) {
                Text(resolvedModelSelection?.model.displayName ?? "选择模型")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                    .lineLimit(1)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 7.5, weight: .semibold))
                    .foregroundStyle(TermFlowPalette.textTertiary)
            }
            .padding(.horizontal, 8)
            .frame(height: 24)
            .frame(maxWidth: 140)
            .background(
                Capsule().fill(TermFlowPalette.segmentTrack)
            )
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .disabled(store.isGenerating)
        .help(isConversationSelectionStale
              ? "会话选择的模型已失效，当前使用全局默认"
              : "选择本会话使用的模型")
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
        return "选择服务器"
    }
}
