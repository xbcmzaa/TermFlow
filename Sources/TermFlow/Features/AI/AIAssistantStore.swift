import SwiftUI

// MARK: - AI 助手应用级状态（Phase 4 流式 + Phase 5 持久化）
// 对话、草稿与生成任务挂在 AppState 上，页面切换/视图重建不丢失。
// 流式数据由注入的 AIChatStreaming 提供（生产为 AIProviderService，测试可注入假流）。
// 生成任务按对话隔离：切换对话不会取消其他对话的生成，也不会串写消息。

@MainActor
final class AIAssistantStore: ObservableObject {

    typealias Conversation = AIConversation
    typealias Message = AIConversationMessage
    typealias Role = AIChatRole
    typealias MessageState = AIChatMessageState

    private static let activeConversationKey = "termflow.ai.activeConversation.v1"
    private static let persistThrottle: TimeInterval = 0.5

    @Published private(set) var conversations: [Conversation]
    @Published private(set) var activeConversationID: UUID
    @Published var draft: String = ""
    /// RDP 截图待发送上下文：仅在内存中，发送时随本轮消息一起交给模型。
    @Published private(set) var pendingVisionImage: Data?
    /// 截图来源（按对话记忆）：用于右侧面板的「重新截屏」入口。
    @Published private(set) var visionSources: [UUID: VisionCaptureSource] = [:]

    struct VisionCaptureSource: Equatable, Sendable {
        let sessionID: UUID
        let title: String
    }

    var activeVisionSource: VisionCaptureSource? {
        visionSources[activeConversationID]
    }

    /// 当前对话是否已经带过读屏截图（用于继续追问时保留视觉上下文）。
    var activeConversationHasVisionImage: Bool {
        guard let conversation = conversations.first(where: { $0.id == activeConversationID }) else {
            return false
        }
        return conversation.messages.contains { $0.imagePNG != nil }
    }
    /// 数据库读写失败提示（不静默丢失）；不包含聊天内容
    @Published private(set) var persistenceFailureMessage: String?
    /// 仅用于驱动 UI 重绘；具体生成上下文按 conversationID 隔离
    @Published private var generatingConversationIDs: Set<UUID> = []

    private let streamer: any AIChatStreaming
    private let repository: AIConversationRepository?
    private let defaults: UserDefaults

    /// 已授权服务器上下文的来源；未设置时普通对话照常工作
    weak var contextProvider: (any AIContextProviding)?
    /// 工具执行来源（Phase 7）；未设置或不可用时按普通对话处理
    weak var taskRunner: (any AITaskRunning)?
    /// Phase 12-C：真实任务摘要（由 AppState 从 AIOpsCoordinator 读取），单独注入、不参与压缩
    var taskDigestProvider: ((UUID) -> String?)?
    /// 上下文使用情况（按对话）；仅在用户展开「上下文」时展示
    @Published private(set) var contextUsages: [UUID: AIContextUsage] = [:]
    /// Phase 11：自动目标解析（由 AppState 注入）
    var resolveTarget: ((UUID) -> AITargetResolution)?
    /// 需要用户明确目标服务器时触发（视图据此打开服务器选择器）
    @Published var targetSelectionPrompt: UUID?
    /// Phase 10：工具执行不可用的具体原因（由 AppState 按绑定/连接状态给出）
    var toolBlockingReason: ((UUID) -> String?)?
    /// 对话被删除时通知执行协调器清理任务记录
    var onConversationDeleted: ((UUID) -> Void)?
    /// 访问模式变化时通知协调器（切回只读需要终止进行中的工具任务）
    var onApprovalModeChanged: ((UUID, AIApprovalMode) -> Void)?

    /// 已写入 ai_conversation 的对话（空对话只在内存，首条消息才落库）
    private var persistedConversationIDs: Set<UUID> = []
    private var generationIDs: [UUID: UUID] = [:]
    private var generationTasks: [UUID: Task<Void, Never>] = [:]
    private var streamingMessageIDs: [UUID: UUID] = [:]
    private var lastPersistAt: [UUID: Date] = [:]
    /// 本次生成实际注入的服务器上下文（按对话隔离；结束/失效即清除）
    private var injectedPayloads: [UUID: AIContextPayload] = [:]

    init(streamer: any AIChatStreaming = AIProviderService(),
         repository: AIConversationRepository? = nil,
         defaults: UserDefaults = .standard) {
        self.streamer = streamer
        self.repository = repository
        self.defaults = defaults

        var loaded: [Conversation] = []
        var persisted: Set<UUID> = []
        var loadFailed = false
        if let repository {
            do {
                // 重启恢复：遗留 streaming → interrupted，保留部分响应，不自动重试
                _ = try repository.repairUnfinishedMessages()
                for var conversation in try repository.loadConversationsOrThrow() {
                    conversation.messages = try repository.loadMessagesOrThrow(
                        conversationID: conversation.id
                    )
                    loaded.append(conversation)
                    persisted.insert(conversation.id)
                }
            } catch {
                loadFailed = true
            }
        }
        if loaded.isEmpty { loaded = [Conversation()] }

        self.conversations = loaded
        self.persistedConversationIDs = persisted
        let stored = defaults.string(forKey: Self.activeConversationKey)
            .flatMap(UUID.init(uuidString:))
        self.activeConversationID = loaded.first(where: { $0.id == stored })?.id
            ?? loaded[0].id
        defaults.set(self.activeConversationID.uuidString,
                     forKey: Self.activeConversationKey)
        if loadFailed {
            self.persistenceFailureMessage = "历史记录读取失败。当前可以继续对话，但历史可能无法恢复。"
        }
    }

    /// 生产实例：数据库不可用时退化为内存会话，不阻塞应用启动
    static let shared: AIAssistantStore = {
        if let db = try? AppDatabase.shared() {
            return AIAssistantStore(repository: AIConversationRepository(database: db))
        }
        return AIAssistantStore()
    }()

    var activeConversation: Conversation? {
        conversations.first { $0.id == activeConversationID }
    }

    /// 历史列表数据源：空对话不展示，按最近活动时间倒序
    var historyConversations: [Conversation] {
        conversations
            .filter { !$0.messages.isEmpty }
            .sorted {
                if $0.updatedAt == $1.updatedAt { return $0.createdAt > $1.createdAt }
                return $0.updatedAt > $1.updatedAt
            }
    }

    var isGenerating: Bool {
        generatingConversationIDs.contains(activeConversationID)
    }

    /// 当前对话选择的目标服务器（仅选择，不代表已授权读取或已附加）。
    var activeTargetConfigID: UUID? {
        activeConversation?.targetConfigID
    }

    /// 设置当前对话的目标服务器；每个对话独立保存。
    /// 该操作只改选择，不触发探针、不建立身份绑定、不影响活动标签。
    func setTargetServer(_ configID: UUID?) {
        setTargetServers([configID].compactMap { $0 })
    }

    /// 多服务器选择（首项为主执行目标）。仅保存选择，不代表授权读取或已附加。
    func setTargetServers(_ configIDs: [UUID]) {
        guard let index = conversations.firstIndex(where: { $0.id == activeConversationID }),
              conversations[index].targetConfigIDs != configIDs else { return }
        let conversationID = conversations[index].id

        if let repository, persistedConversationIDs.contains(conversationID) {
            do {
                try repository.updateConversationTargets(id: conversationID,
                                                         targetConfigIDs: configIDs)
            } catch {
                debugLogPersistenceFailure(error, conversationID: conversationID)
                reportPersistenceFailure("保存目标服务器失败")
                return
            }
        }
        conversations[index].targetConfigIDs = configIDs
    }

    /// 当前对话已选择的服务器（按选择顺序，首项为主执行目标）
    var activeTargetConfigIDs: [UUID] {
        activeConversation?.targetConfigIDs ?? []
    }

    /// 计划模式：只读分析 + 输出方案，禁止任何变更执行。
    func isPlanningMode(for conversationID: UUID) -> Bool {
        conversations.first { $0.id == conversationID }?.planningMode ?? false
    }

    var activePlanningMode: Bool {
        isPlanningMode(for: activeConversationID)
    }

    func setPlanningMode(_ enabled: Bool) {
        guard let index = conversations.firstIndex(where: { $0.id == activeConversationID }),
              conversations[index].planningMode != enabled else { return }
        let conversationID = conversations[index].id
        if let repository, persistedConversationIDs.contains(conversationID) {
            do {
                try repository.updateConversationPlanningMode(id: conversationID,
                                                              enabled: enabled)
            } catch {
                debugLogPersistenceFailure(error, conversationID: conversationID)
                reportPersistenceFailure("保存计划模式失败")
                return
            }
        }
        conversations[index].planningMode = enabled
    }

    /// 当前对话的访问模式（Phase 7）。
    var activeApprovalMode: AIApprovalMode {
        activeConversation?.approvalMode ?? .readOnly
    }

    func approvalMode(for conversationID: UUID) -> AIApprovalMode {
        conversations.first { $0.id == conversationID }?.approvalMode ?? .readOnly
    }

    func targetConfigID(for conversationID: UUID) -> UUID? {
        conversations.first { $0.id == conversationID }?.targetConfigID
    }

    func targetConfigIDs(for conversationID: UUID) -> [UUID] {
        conversations.first { $0.id == conversationID }?.targetConfigIDs ?? []
    }

    /// 切换当前对话的访问模式；只改权限配置，不自动附加/授权服务器上下文。
    func setApprovalMode(_ mode: AIApprovalMode) {
        guard let index = conversations.firstIndex(where: { $0.id == activeConversationID }),
              conversations[index].approvalMode != mode else { return }
        let conversationID = conversations[index].id
        let previous = conversations[index].approvalMode
        if let repository, persistedConversationIDs.contains(conversationID) {
            do {
                try repository.updateConversationApprovalMode(id: conversationID, mode: mode)
            } catch {
                debugLogPersistenceFailure(error, conversationID: conversationID)
                reportPersistenceFailure("保存访问模式失败")
                return
            }
        }
        conversations[index].approvalMode = mode
        AISecurityAuditLog.shared.record(
            type: .executionModeChanged,
            conversationID: conversationID,
            approvalMode: mode,
            result: "changed",
            metadata: "from=\(previous.rawValue); to=\(mode.rawValue)"
        )
        onApprovalModeChanged?(conversationID, mode)
    }

    func isGenerating(in conversationID: UUID) -> Bool {
        generatingConversationIDs.contains(conversationID)
    }

    // MARK: 会话模型选择（schema 16）

    /// 当前对话选择的模型；nil 表示跟随全局默认模型
    var activeProviderID: UUID? {
        activeConversation?.providerID
    }

    var activeModelID: String? {
        activeConversation?.modelID
    }

    /// 保存当前对话的模型选择。providerID 与 modelID 必须成对；
    /// 任一为空时成对清空（清除会话覆盖，回落全局默认）。
    func setModelSelection(providerID: UUID?, modelID: String?) {
        let normalizedModel = modelID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let pair: (UUID?, String?) = (providerID == nil || (normalizedModel ?? "").isEmpty)
            ? (nil, nil)
            : (providerID, normalizedModel)

        guard let index = conversations.firstIndex(where: { $0.id == activeConversationID }) else {
            return
        }
        if conversations[index].providerID == pair.0,
           conversations[index].modelID == pair.1 {
            return
        }
        let conversationID = conversations[index].id
        if let repository, persistedConversationIDs.contains(conversationID) {
            do {
                try repository.updateModelSelection(conversationID: conversationID,
                                                    providerID: pair.0,
                                                    modelID: pair.1)
            } catch {
                debugLogPersistenceFailure(error, conversationID: conversationID)
                reportPersistenceFailure("保存模型选择失败")
                return
            }
        }
        conversations[index].providerID = pair.0
        conversations[index].modelID = pair.1
    }

    var canSend: Bool {
        !isGenerating
            && (!draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || pendingVisionImage != nil)
    }

    // MARK: 右侧 AI 面板接入 RDP 读屏

    /// 视觉目标在发送前抓取画面的结果（RDP 由 AppState 注入）。
    enum TargetVisionCapture {
        case notApplicable
        case captured(imagePNG: Data, sessionID: UUID, sessionTitle: String)
        case failed(reason: String)
    }

    /// 发送前为目标服务器准备视觉输入；非视觉目标（如 SSH）返回 .notApplicable。
    var captureTargetVision: ((UUID) -> TargetVisionCapture)?

    /// 把截图挂到当前对话的下一轮输入。截图只驻留内存，不会写库。
    /// - Returns: 当前正在生成时返回 false，由调用方向用户提示。
    @discardableResult
    func attachVision(imagePNG: Data,
                      prompt: String,
                      sessionID: UUID,
                      sessionTitle: String) -> Bool {
        guard !isGenerating else { return false }
        pendingVisionImage = imagePNG
        visionSources[activeConversationID] = VisionCaptureSource(
            sessionID: sessionID,
            title: sessionTitle
        )
        draft = prompt
        return true
    }

    func clearPendingVision() {
        pendingVisionImage = nil
    }

    /// 由右侧面板发起重新截屏；真正的截图动作由对应 RDP 会话响应通知完成。
    func requestVisionRecapture(region: Bool) {
        guard let source = activeVisionSource else { return }
        NotificationCenter.default.post(
            name: .termFlowRDPVisionCaptureRequested,
            object: nil,
            userInfo: ["sessionID": source.sessionID, "region": region]
        )
    }

    // MARK: 对话管理

    func newConversation() {
        // 不取消其他对话的生成任务
        let conversation = Conversation()
        conversations.insert(conversation, at: 0)
        setActiveConversation(conversation.id)
        draft = ""
    }

    func selectConversation(_ id: UUID) {
        guard conversations.contains(where: { $0.id == id }) else { return }
        // 切换只改变活动对话；后台生成继续写回原对话
        setActiveConversation(id)
    }

    func deleteConversation(_ id: UUID) {
        guard conversations.count > 1 else {
            clearActiveConversation()
            return
        }
        // 先删库；失败时保留内存与生成任务，避免数据库/内存不一致
        if let repository, persistedConversationIDs.contains(id) {
            do {
                try repository.deleteConversation(id: id)
                persistedConversationIDs.remove(id)
            } catch {
                debugLogPersistenceFailure(error, conversationID: id)
                reportPersistenceFailure("删除对话失败")
                return
            }
        }
        // 正在生成的对话被删除：只取消该对话任务，且不再回写消息状态
        cancelGeneration(in: id, markCancelled: false)
        onConversationDeleted?(id)
        pruneServerConversationMap(for: id)
        visionSources.removeValue(forKey: id)
        conversations.removeAll { $0.id == id }
        if activeConversationID == id, let first = conversations.first {
            setActiveConversation(first.id)
        }
    }

    /// 删除全部历史：取消全部生成任务，清库成功后再重置内存，保证两端一致
    func deleteAllConversations() {
        if let repository {
            do {
                try repository.deleteAllConversations()
            } catch {
                reportPersistenceFailure("删除全部历史失败")
                return
            }
        }
        for conversationID in Array(generatingConversationIDs) {
            generationTasks[conversationID]?.cancel()
            clearGeneration(conversationID)
        }
        for conversation in conversations {
            onConversationDeleted?(conversation.id)
        }
        serverConversationMap.removeAll()
        persistedConversationIDs.removeAll()
        visionSources.removeAll()
        pendingVisionImage = nil
        conversations = [Conversation()]
        setActiveConversation(conversations[0].id)
        draft = ""
    }

    func clearActiveConversation() {
        let id = activeConversationID
        cancelGeneration(in: id, markCancelled: true)
        guard let index = conversations.firstIndex(where: { $0.id == id }) else { return }
        let now = Date()

        if let repository, persistedConversationIDs.contains(id) {
            do {
                try repository.deleteMessages(conversationID: id)
                try repository.renameConversation(id: id, title: "新对话", at: now)
                try repository.updateConversationTargets(id: id, targetConfigIDs: [])
                try repository.updateConversationContextSummary(id: id, summary: "",
                                                                at: nil, covered: 0)
            } catch {
                debugLogPersistenceFailure(error, conversationID: id)
                reportPersistenceFailure("清空对话失败")
                return
            }
        }

        conversations[index].messages.removeAll()
        conversations[index].title = "新对话"
        conversations[index].updatedAt = now
        conversations[index].targetConfigIDs = []
        // Phase 12-C：清空对话同时清空摘要，避免旧摘要污染新对话
        conversations[index].contextSummary = ""
        conversations[index].contextSummaryAt = nil
        conversations[index].contextSummaryCovered = 0
        contextUsages[id] = nil
    }

    /// 用户确认提示
    func dismissPersistenceFailure() {
        persistenceFailureMessage = nil
    }

    private func setActiveConversation(_ id: UUID) {
        activeConversationID = id
        defaults.set(id.uuidString, forKey: Self.activeConversationKey)
        // 截图上下文不跨对话携带，避免把上一台的画面误发到新对话
        pendingVisionImage = nil
    }

    /// 从后台任务入口切回指定对话（只切换激活对话，不取消任何运行中的任务）
    func activateConversation(_ id: UUID) {
        guard conversations.contains(where: { $0.id == id }) else { return }
        guard id != activeConversationID else { return }
        setActiveConversation(id)
    }

    // MARK: 会话跟随活动服务器（TF-AI-CONV-PER-SERVER）

    /// 服务器 → 对话映射（内存级；重启后按 targetConfigID 绑定关系重新发现）
    private var serverConversationMap: [UUID: UUID] = [:]

    /// 切到某服务器的页面时调用：激活与该服务器关联的对话，让会话内容跟随当前操作对象。
    /// - 映射命中的对话仍存在 → 直接激活；
    /// - 否则找主目标为该服务器的最近对话 → 激活并记入映射；
    /// - 都没有 → 新建对话（不默认绑定目标服务器，选择器保持「未选择目标」；空对话只在内存）。
    func activateConversation(forServer configID: UUID) {
        if let mapped = serverConversationMap[configID],
           conversations.contains(where: { $0.id == mapped }) {
            if mapped != activeConversationID { setActiveConversation(mapped) }
            return
        }
        serverConversationMap[configID] = nil
        // 优先按持久化归属恢复；旧数据没有 ownerConfigID 时回退到历史目标服务器
        let owned = conversations.filter { $0.ownerConfigID == configID }
        let legacy = conversations.filter {
            $0.ownerConfigID == nil && $0.targetConfigIDs.first == configID
        }
        if let match = (owned.isEmpty ? legacy : owned)
            .max(by: { $0.updatedAt < $1.updatedAt }) {
            serverConversationMap[configID] = match.id
            if match.id != activeConversationID { setActiveConversation(match.id) }
            return
        }
        // 归属与执行授权分离：新对话只记录归属，不自动填入 targetConfigIDs。
        // 归属可跨重启恢复；是否允许 AI 操作该服务器仍由用户显式选择授权目标。
        let conversation = Conversation(ownerConfigID: configID)
        conversations.insert(conversation, at: 0)
        if let repository {
            do {
                try repository.insertConversation(conversation)
                persistedConversationIDs.insert(conversation.id)
            } catch {
                debugLogPersistenceFailure(error, conversationID: conversation.id)
                reportPersistenceFailure("本地历史保存失败")
            }
        }
        serverConversationMap[configID] = conversation.id
        setActiveConversation(conversation.id)
        draft = ""
    }

    private func pruneServerConversationMap(for deletedID: UUID) {
        serverConversationMap = serverConversationMap.filter { $0.value != deletedID }
    }

    // MARK: 上下文窗口

    func contextUsage(for conversationID: UUID) -> AIContextUsage? {
        contextUsages[conversationID]
    }

    /// 把统一对话历史转换为视觉请求轮次。
    /// 只有本轮用户消息携带截图；历史文本保留，避免每轮重复上传旧图。
    private func makeVisionHistory(history: [AIChatMessage],
                                   userText: String,
                                   image: Data) -> [AIVisionTurn] {
        var turns: [AIVisionTurn] = history.compactMap { message in
            switch message.role {
            case .system:
                return nil
            case .user:
                return AIVisionTurn(role: .user, text: message.content, imagePNG: nil)
            case .assistant:
                guard !message.content.isEmpty else { return nil }
                return AIVisionTurn(role: .assistant, text: message.content, imagePNG: nil)
            }
        }
        turns.append(AIVisionTurn(role: .user, text: userText, imagePNG: image))
        return turns
    }

    /// Phase 12-C：按「最近完整消息 + 较早消息摘要 + 任务摘要」组织模型输入。
    /// 压缩只影响本次请求；原始消息与任务记录不做任何删改。
    private func makeContext(conversationID: UUID,
                             index: Int) -> [AIChatMessage] {
        let usable = conversations[index].messages.filter {
            $0.role != .system && !$0.content.isEmpty && $0.state != .streaming
        }
        let digest = taskDigestProvider?(conversationID)
        let plan = AIContextCompactor.plan(
            messages: usable,
            existingSummary: conversations[index].contextSummary,
            existingCovered: conversations[index].contextSummaryCovered,
            budget: TerminalSettings.shared.aiContextWindowTokens,
            taskDigest: digest
        )
        contextUsages[conversationID] = plan.usage
        persistContextSummary(plan, index: index, conversationID: conversationID)

        var history = plan.messages
        if !plan.summary.isEmpty {
            history.insert(
                AIChatMessage(
                    role: .system,
                    content: "以下是本对话较早内容的本地摘要（原文仍完整保存在本地历史中）：\n\(plan.summary)"
                ),
                at: 0
            )
        }
        if let digest, !digest.isEmpty {
            history.insert(AIChatMessage(role: .system, content: digest), at: 0)
        }
        return history
    }

    /// 摘要变化才写库；写失败明确提示，不静默丢失
    private func persistContextSummary(_ plan: AIContextPlan,
                                       index: Int,
                                       conversationID: UUID) {
        guard plan.summary != conversations[index].contextSummary
            || plan.coveredMessageCount != conversations[index].contextSummaryCovered else {
            return
        }
        let now = Date()
        conversations[index].contextSummary = plan.summary
        conversations[index].contextSummaryAt = now
        conversations[index].contextSummaryCovered = plan.coveredMessageCount
        guard let repository, persistedConversationIDs.contains(conversationID) else { return }
        do {
            try repository.updateConversationContextSummary(
                id: conversationID,
                summary: plan.summary,
                at: now,
                covered: plan.coveredMessageCount
            )
        } catch {
            debugLogPersistenceFailure(error, conversationID: conversationID)
            reportPersistenceFailure("保存上下文摘要失败")
        }
    }

    // MARK: 发送（流式）

    /// 会话曾显式选择的模型已被删除或 Provider 不存在：
    /// 阻止本次发送，并在对话内留下明确提示（不静默换用全局默认模型）。
    func reportConversationModelUnavailable() {
        let conversationID = activeConversationID
        guard let index = conversations.firstIndex(where: { $0.id == conversationID }) else { return }
        let text = "原会话模型已不可用（服务提供方或模型已被删除），本次未发送。请在右上角模型菜单中重新选择模型。"
        if conversations[index].messages.last?.role == .system,
           conversations[index].messages.last?.content == text {
            return
        }
        let notice = Message(role: .system, content: text)
        conversations[index].messages.append(notice)
        conversations[index].updatedAt = Date()
        persistNewMessages([notice], conversationID: conversationID)
    }

    /// 未配置服务提供方/模型时只做本地记录，并明确提示，不伪造模型输出。
    func send(provider: AIProviderConfig?, model: AIModelConfig?) {
        var text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (!text.isEmpty || pendingVisionImage != nil), !isGenerating else { return }
        if text.isEmpty, pendingVisionImage != nil {
            text = "请分析这张远程桌面截图，指出当前界面或报错的问题，并给出下一步操作建议。"
        }
        let conversationID = activeConversationID
        guard let index = conversations.firstIndex(where: { $0.id == conversationID }) else { return }

        // RDP 视觉目标：发送时抓取该会话当前画面，作为本轮视觉输入。
        if pendingVisionImage == nil,
           conversations[index].targetConfigIDs.count == 1,
           let onlyTarget = conversations[index].targetConfigIDs.first,
           let capture = captureTargetVision?(onlyTarget) {
            switch capture {
            case .captured(let imagePNG, let sessionID, let sessionTitle):
                pendingVisionImage = imagePNG
                visionSources[conversationID] = VisionCaptureSource(sessionID: sessionID,
                                                                    title: sessionTitle)
            case .failed(let reason):
                appendSystemMessage("未读取 RDP 画面：\(reason)。", to: conversationID)
                return
            case .notApplicable:
                break
            }
        }

        guard let provider, let model else {
            let user = Message(role: .user, content: text, imagePNG: pendingVisionImage)
            let notice = Message(
                role: .system,
                content: "尚未配置 AI 模型。请在「设置 › AI 服务」中添加服务提供方与模型后重试。"
            )
            conversations[index].messages.append(contentsOf: [user, notice])
            if conversations[index].title == "新对话" {
                let titleSource = text.isEmpty ? "RDP 截图" : text
                conversations[index].title = String(titleSource.prefix(18))
            }
            conversations[index].updatedAt = Date()
            draft = ""
            pendingVisionImage = nil
            persistNewMessages([user, notice], conversationID: conversationID)
            return
        }

        // RDP 读屏：本轮或本对话已有截图时走视觉请求，跳过服务器目标/工具链路。
        let pendingImage = pendingVisionImage
        let latestImage = pendingImage
            ?? conversations[index].messages.last(where: { $0.role == .user && $0.imagePNG != nil })?.imagePNG
        let usesVision = latestImage != nil

        // Phase 11：发送前自动识别目标服务器。
        // 多候选且用户未明确时只询问，不自行选择；无服务器时保持普通聊天。
        // 视觉轮次不解析目标：截图分析不需要远端上下文，也避免被迫先选服务器。
        var injected: AIContextPayload?
        var contextNotice: String?
        var usesTools = false
        let mode = conversations[index].approvalMode

        if !usesVision {
            if conversations[index].targetConfigIDs.isEmpty, let resolveTarget {
                switch resolveTarget(conversationID) {
                case .resolved(let target):
                    setTargetServer(target.configID)
                case .needsChoice(let candidates):
                    let names = candidates.prefix(3).map(\.displayName).joined(separator: "、")
                    appendSystemMessage(
                        "检测到 \(candidates.count) 台已连接的服务器（\(names)），请先明确要操作哪一台后再发送。",
                        to: conversationID
                    )
                    targetSelectionPrompt = conversationID
                    return
                case .conversationTargetUnavailable(let reason):
                    appendSystemMessage("无法执行服务器操作：\(reason)", to: conversationID)
                    return
                case .none:
                    break
                }
            }

            // 服务器上下文：只有已确认且仍有效的授权才注入；否则按普通对话发送
            if let payload = contextProvider?.contextPayload(conversationID: conversationID) {
                if payload.configID == conversations[index].targetConfigID,
                   contextProvider?.isContextPayloadValid(payload) == true {
                    injected = payload
                } else {
                    contextNotice = "服务器上下文在发送前已失效，本次请求未附带服务器数据。"
                }
            }

            // 工具执行：能自动解析目标 + Provider/模型支持工具调用
            let runner = taskRunner
            var hardBlockedReason: String?
            if let runner,
               runner.canHandleTools(conversationID: conversationID,
                                     provider: provider,
                                     model: model,
                                     mode: mode) {
                usesTools = true
            } else if let runner, !conversations[index].targetConfigIDs.isEmpty {
                // 已明确目标服务器但无法执行：不把问题交给模型自由发挥，
                // 直接说明失败原因并保留草稿（避免无服务器数据时产生臆测）。
                if !provider.kind.supportsToolCalling {
                    hardBlockedReason = "当前 AI 服务未实现工具调用"
                } else if !model.capabilities.toolCalls {
                    hardBlockedReason = "当前模型未启用工具调用能力"
                } else if let detail = runner.lastToolBlockedReason {
                    hardBlockedReason = detail
                } else if let detail = toolBlockingReason?(conversationID) {
                    hardBlockedReason = detail
                } else {
                    hardBlockedReason = "工具执行当前不可用"
                }
            }
            if let hardBlockedReason {
                appendSystemMessage("未执行服务器操作：\(hardBlockedReason)。请修正后重试。",
                                    to: conversationID)
                return
            }
        }

        // 上下文：最近消息完整保留，较早消息进入本地摘要；任务摘要单独注入（不参与压缩）
        let history = makeContext(conversationID: conversationID, index: index)

        let user = Message(role: .user, content: text, imagePNG: pendingImage)
        conversations[index].messages.append(user)
        if conversations[index].title == "新对话" {
            let titleSource = text.isEmpty ? "RDP 截图" : text
            conversations[index].title = String(titleSource.prefix(18))
        }
        pendingVisionImage = nil
        var toPersist: [Message] = [user]
        if let contextNotice {
            let notice = Message(role: .system, content: contextNotice)
            conversations[index].messages.append(notice)
            toPersist.append(notice)
        }
        // Provider / 模型快照跟随消息保存，不依赖当前设置恢复历史
        let assistant = Message(
            role: .assistant,
            content: "",
            state: .streaming,
            providerID: provider.id,
            providerName: provider.name,
            modelID: model.modelID,
            modelName: model.displayName
        )
        conversations[index].messages.append(assistant)
        conversations[index].updatedAt = Date()
        draft = ""
        toPersist.append(assistant)

        persistNewMessages(toPersist, conversationID: conversationID)

        let generation = UUID()
        generationIDs[conversationID] = generation
        streamingMessageIDs[conversationID] = assistant.id
        lastPersistAt[conversationID] = nil
        generatingConversationIDs.insert(conversationID)

        let stream: AsyncThrowingStream<AIStreamEvent, Error>
        if usesVision, let latestImage {
            // 视觉轮次：复用统一视觉请求（非流式），结果一次性写回右侧 AI 对话。
            // 截图只在本轮请求中携带，不进入持久化消息内容。
            injectedPayloads[conversationID] = nil
            let visionHistory = makeVisionHistory(history: history,
                                                  userText: text,
                                                  image: latestImage)
            stream = AsyncThrowingStream<AIStreamEvent, Error> { continuation in
                let visionTask = Task {
                    do {
                        let answer = try await AIVisionService().ask(
                            provider: provider,
                            model: model,
                            history: visionHistory
                        )
                        continuation.yield(.delta(answer))
                        continuation.yield(.completed(
                            AIChatResponse(text: answer,
                                           modelID: model.modelID,
                                           usage: nil,
                                           requestID: nil),
                            endReason: .normalEOF
                        ))
                        continuation.finish()
                    } catch {
                        continuation.finish(throwing: error)
                    }
                }
                continuation.onTermination = { @Sendable _ in
                    visionTask.cancel()
                }
            }
        } else if usesTools, let runner = taskRunner {
            // 工具执行路径：消息、上下文与工具循环由协调器负责；
            // 最终文本仍写回当前对话的占位消息。
            injectedPayloads[conversationID] = nil
            stream = runner.run(conversationID: conversationID,
                                assistantMessageID: assistant.id,
                                generationID: generation,
                                provider: provider,
                                model: model,
                                userText: text,
                                history: history,
                                mode: mode,
                                contextPayload: injected)
        } else {
            var messages = history + [AIChatMessage(role: .user, content: text)]
            // 启用的本地技能作为方法论补充注入（不授予任何执行权限）
            let skills = AISkillStore.shared.promptSection()
            if !skills.isEmpty {
                messages.insert(AIChatMessage(role: .system, content: skills), at: 0)
            }
            // 发送前最后一次校验：上下文在组装后失效则丢弃，不发送旧数据
            if let injected, contextProvider?.isContextPayloadValid(injected) == true {
                messages.insert(AIChatMessage(role: .system, content: injected.systemContent), at: 0)
                injectedPayloads[conversationID] = injected
            } else {
                injectedPayloads[conversationID] = nil
            }
            stream = streamer.stream(provider: provider, model: model, messages: messages)
        }

        let task = Task { [weak self] in
            var receivedCompletion = false
            var completedText: String?
            var completionReason: AIStreamEndReason?
            do {
                for try await event in stream {
                    guard let self, self.generationIDs[conversationID] == generation else { return }
                    switch event {
                    case .delta(let delta):
                        self.append(delta, to: assistant.id, in: conversationID)
                        self.flushStreamingContent(conversationID: conversationID, force: false)
                    case .reasoningDelta(let reasoning):
                        self.appendReasoning(reasoning, to: assistant.id, in: conversationID)
                    case .completed(let response, let endReason):
                        receivedCompletion = true
                        completedText = response.text
                        completionReason = endReason
                        if !response.reasoning.isEmpty {
                            self.updateMessage(assistant.id, in: conversationID) { message in
                                if message.reasoning.isEmpty {
                                    message.reasoning = response.reasoning
                                }
                            }
                        }
                    }
                }
                guard let self, self.generationIDs[conversationID] == generation else { return }
                if receivedCompletion {
                    if let completedText, !completedText.isEmpty,
                       self.content(of: assistant.id, in: conversationID)?.isEmpty == true {
                        self.setContent(completedText, of: assistant.id, in: conversationID)
                    }
                    self.setEndReason(completionReason, of: assistant.id, in: conversationID)
#if DEBUG
                    if let completionReason {
                        NSLog("AI_STREAM_END source=%@", completionReason.rawValue)
                    }
#endif
                    self.finishGeneration(conversationID: conversationID,
                                          messageID: assistant.id, state: .complete)
                } else {
                    self.finishGeneration(conversationID: conversationID,
                                          messageID: assistant.id, state: .interrupted)
                }
            } catch {
                guard let self, self.generationIDs[conversationID] == generation else { return }
                let state = self.state(for: error, messageID: assistant.id,
                                       conversationID: conversationID)
                self.finishGeneration(conversationID: conversationID,
                                      messageID: assistant.id, state: state)
                if state == .failed {
                    self.appendSystemMessage("生成失败：\(error.localizedDescription)",
                                             to: conversationID)
                } else if (error as? AIProviderError) == .timeout {
                    self.appendSystemMessage(
                        "生成超时：\(error.localizedDescription)（已保留已接收内容）",
                        to: conversationID
                    )
                }
            }
        }
        generationTasks[conversationID] = task
    }

    /// 停止当前活动对话的生成；其他对话的生成不受影响
    func stopGenerating() {
        cancelGeneration(in: activeConversationID, markCancelled: true)
    }

    /// 当前仍在使用服务器上下文的对话（供绑定失效时取消生成）
    var conversationsWithInjectedContext: [UUID] {
        Array(injectedPayloads.keys)
    }

    func hasInjectedContext(in conversationID: UUID) -> Bool {
        injectedPayloads[conversationID] != nil
    }

    /// 服务器上下文在流式期间失效：取消该对话生成并标记 cancelled。
    /// 已发送给 Provider 的数据无法撤回；这里只阻止继续生成与后续写入。
    func cancelGenerationForContextLoss(in conversationID: UUID) {
        guard generatingConversationIDs.contains(conversationID),
              injectedPayloads[conversationID] != nil else { return }
        generationTasks[conversationID]?.cancel()
        if let messageID = streamingMessageIDs[conversationID] {
            updateMessage(messageID, in: conversationID) { $0.state = .cancelled }
            persistMessage(messageID, in: conversationID)
        }
        clearGeneration(conversationID)
        appendSystemMessage("服务器上下文已失效，已停止本次生成；已接收内容保留。",
                            to: conversationID)
    }

    /// 正常退出前把节流窗口内的内容落库（由 AppState 终止观察者调用）
    func flushPendingWrites() {
        for conversationID in generatingConversationIDs {
            flushStreamingContent(conversationID: conversationID, force: true)
        }
    }

    /// 异常类型 → 消息终态：
    /// - 用户取消 → cancelled
    /// - 协议未正常结束 → interrupted
    /// - 连接/超时在已收到文本后 → interrupted；完全无可用响应 → failed
    /// - HTTP/限流/鉴权等 → failed（已收文本仍保留）
    private func state(for error: Error, messageID: UUID,
                       conversationID: UUID) -> MessageState {
        if error is CancellationError { return .cancelled }
        guard let providerError = error as? AIProviderError else { return .failed }
        switch providerError {
        case .cancelled:
            return .cancelled
        case .streamInterrupted:
            return .interrupted
        case .transport, .timeout:
            let hasText = content(of: messageID, in: conversationID)?.isEmpty == false
            return hasText ? .interrupted : .failed
        default:
            return .failed
        }
    }

    /// 阶段 1 兼容入口：仅本地记录，不发网络
    func sendDraft() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        let conversationID = activeConversationID
        guard let index = conversations.firstIndex(where: { $0.id == conversationID }) else { return }

        let user = Message(role: .user, content: text)
        conversations[index].messages.append(user)
        if conversations[index].title == "新对话" {
            conversations[index].title = String(text.prefix(18))
        }
        let notice = Message(
            role: .system,
            content: "消息已记录到本地；模型请求将在后续阶段接入。"
        )
        conversations[index].messages.append(notice)
        conversations[index].updatedAt = Date()
        draft = ""
        persistNewMessages([user, notice], conversationID: conversationID)
    }

    // MARK: 内部：生成生命周期

    private func append(_ delta: String, to id: UUID, in conversationID: UUID) {
        updateMessage(id, in: conversationID) { message in
            message.content += delta
        }
    }

    /// 思考过程增量：只进展示层，不进入发给模型的历史
    private func appendReasoning(_ delta: String, to id: UUID, in conversationID: UUID) {
        updateMessage(id, in: conversationID) { message in
            message.reasoning += delta
        }
    }

    private func content(of id: UUID, in conversationID: UUID) -> String? {
        guard let ci = conversations.firstIndex(where: { $0.id == conversationID }) else { return nil }
        return conversations[ci].messages.first { $0.id == id }?.content
    }

    private func setContent(_ text: String, of id: UUID, in conversationID: UUID) {
        updateMessage(id, in: conversationID) { message in
            message.content = text
        }
    }

    private func setEndReason(_ reason: AIStreamEndReason?, of id: UUID, in conversationID: UUID) {
        updateMessage(id, in: conversationID) { message in
            message.endReason = reason
        }
    }

    private func finishGeneration(conversationID: UUID, messageID: UUID,
                                  state: MessageState) {
        updateMessage(messageID, in: conversationID) { message in
            message.state = state
        }
        persistMessage(messageID, in: conversationID)
        if let index = conversations.firstIndex(where: { $0.id == conversationID }),
           let repository {
            do {
                try repository.touchConversation(id: conversationID,
                                                 at: conversations[index].updatedAt)
            } catch {
                debugLogPersistenceFailure(error, conversationID: conversationID)
                reportPersistenceFailure("更新对话时间失败")
            }
        }
        clearGeneration(conversationID)
    }

    private func cancelGeneration(in conversationID: UUID, markCancelled: Bool) {
        guard generatingConversationIDs.contains(conversationID) else { return }
        generationTasks[conversationID]?.cancel()
        if markCancelled, let messageID = streamingMessageIDs[conversationID] {
            updateMessage(messageID, in: conversationID) { $0.state = .cancelled }
            persistMessage(messageID, in: conversationID)
        }
        clearGeneration(conversationID)
    }

    private func clearGeneration(_ conversationID: UUID) {
        generationIDs[conversationID] = nil
        generationTasks[conversationID] = nil
        streamingMessageIDs[conversationID] = nil
        lastPersistAt[conversationID] = nil
        injectedPayloads[conversationID] = nil
        generatingConversationIDs.remove(conversationID)
    }

    private func updateMessage(_ id: UUID, in conversationID: UUID,
                               _ body: (inout Message) -> Void) {
        guard let ci = conversations.firstIndex(where: { $0.id == conversationID }),
              let mi = conversations[ci].messages.firstIndex(where: { $0.id == id }) else { return }
        body(&conversations[ci].messages[mi])
        conversations[ci].updatedAt = Date()
    }

    private func appendSystemMessage(_ text: String, to conversationID: UUID) {
        guard let index = conversations.firstIndex(where: { $0.id == conversationID }) else { return }
        let message = Message(role: .system, content: text)
        conversations[index].messages.append(message)
        conversations[index].updatedAt = Date()
        persistNewMessages([message], conversationID: conversationID)
    }

    // MARK: 几何诊断（DEBUG 专用，TERMFLOW_AI_GEOMPROBE=1 触发）

    #if DEBUG
    /// 注入种子会话：多轮对话 + 长表格 markdown + 思考过程，末条消息为流式态。
    /// 用于在真实视图环境复现「滚到底后底部残留空白」并转储几何。
    nonisolated static let geomProbeSeedContent = """
    已通过 `ss` 读取当前监听状态（读取自服务器实时查询，非快照）。

    ## 对外开放的端口（绑定 0.0.0.0 / [::]，可从网络访问）

    | 端口 | 协议 | 进程 | 说明 |
    |---|---|---|---|
    | 22 | TCP | sshd | SSH 远程登录，正常 |
    | 5901 | TCP | Xtigervnc | VNC 远程桌面（未加密，仅 5 连接队列） |
    | 5353 | UDP | avahi-daemon | mDNS 服务发现 |
    | 49585 / 44973 | UDP | avahi-daemon | avahi 随机高位端口 |
    | 68 | UDP | systemd-networkd | DHCP 客户端，属正常 |

    ## 仅本机回环（未对外暴露）

    | 端口 | 协议 | 进程 | 说明 |
    |---|---|---|---|
    | 631 | TCP | cupsd | 打印服务，仅 127.0.0.1 / ::1 |
    | 53 | TCP+UDP | systemd-resolved | 本地 DNS 存根，仅 127.0.0.53/127.0.0.54 |

    ## 需要留意的两点

    1. **5901 (VNC) 是唯一敏感对外服务。** 它绑定在所有网卡（0.0.0.0 与 IPv6），VNC 协议本身不加密，密码爆破风险较高。若只在需要时使用，建议临时启动而非常驻；至少应在安全组/防火墙层限制来源 IP。这台机器上没看到 Docker 等其他业务端口，因此 5901 基本就是仅有的对外入口（加 SSH）。
    2. **avahi 5353/UDP** 在云主机上通常无用途，可关闭以减少暴露面，但并非紧急。

    注：以上是主机自身的监听情况；云平台安全组是否放行这些端口，从服务器内部无法确认，需要到控制台核对。当前为只读模式，未做任何变更。需要的话我可以给出限制 VNC 暴露面或关闭 avahi 的具体操作方案。
    """

    /// 诊断状态：种子会话 ID / 末条流式消息 ID
    nonisolated(unsafe) static var geomProbeConversationID: UUID?
    nonisolated(unsafe) static var geomProbeStreamingMessageID: UUID?

    func geomProbeSeed() {
        let conversation = Conversation()
        let user = Message(role: .user, content: "查看下哪些端口是开放的")
        // 复刻真实时序：reasoning 远高于最终正文（净收缩 ~1200pt），
        // 正文到达瞬间 reasoning 结构移除且 scrollTo 动画在飞
        let assistant = Message(
            role: .assistant,
            content: "",
            reasoning: String(repeating: "思考过程：先确认监听端口工具的输出格式，再区分对外暴露与本机回环，最后核对安全组是否放行，整理输出结构。", count: 60),
            state: .streaming)
        var seeded = conversation
        seeded.messages = [user, assistant]
        seeded.title = "GEOMPROBE 端口诊断"
        conversations.append(seeded)
        activeConversationID = seeded.id
        defaults.set(activeConversationID.uuidString, forKey: Self.activeConversationKey)
        Self.geomProbeConversationID = seeded.id
        Self.geomProbeStreamingMessageID = assistant.id
    }

    /// 模拟正文到达：reasoning 自动收起（结构移除，内容骤缩）+ 正文流式展开
    /// short=true 时灌入比 reasoning 展开更矮的正文（净收缩，复现用户场景）
    nonisolated(unsafe) static var geomProbeUseShortContent = false
    func geomProbeFlowContent() {
        guard let conversationID = Self.geomProbeConversationID,
              let messageID = Self.geomProbeStreamingMessageID else { return }
        let text = Self.geomProbeUseShortContent
            ? "已通过 `ss` 读取当前监听状态（读取自服务器实时查询，非快照）。\n\n当前为只读模式，未做任何变更。"
            : Self.geomProbeSeedContent
        updateMessage(messageID, in: conversationID) { message in
            message.content = text
        }
    }

    /// 模拟流式收尾：末条消息 streaming → complete（reportBar 出现 + 非核心章节自动折叠）
    func geomProbeCollapse() {
        guard let conversationID = Self.geomProbeConversationID,
              let messageID = Self.geomProbeStreamingMessageID else { return }
        updateMessage(messageID, in: conversationID) { message in
            message.state = .complete
        }
    }
    #endif

    // MARK: 内部：持久化

    /// 新消息落库：首次写入对话 + 消息（事务），之后追加消息并刷新活动时间
    private func persistNewMessages(_ messages: [Message], conversationID: UUID) {
        guard let repository,
              let index = conversations.firstIndex(where: { $0.id == conversationID }) else { return }
        let conversation = conversations[index]
        do {
            if persistedConversationIDs.contains(conversationID) {
                try repository.appendMessages(messages, conversationID: conversationID)
                try repository.touchConversation(id: conversationID,
                                                 at: conversation.updatedAt)
            } else {
                try repository.insertConversation(conversation, messages: messages)
                persistedConversationIDs.insert(conversationID)
            }
        } catch {
            debugLogPersistenceFailure(error, conversationID: conversationID)
            reportPersistenceFailure("本地历史保存失败")
        }
    }

    /// 节流写入：始终写完整当前内容，不会造成内容回退
    private func flushStreamingContent(conversationID: UUID, force: Bool) {
        guard let messageID = streamingMessageIDs[conversationID] else { return }
        if !force {
            let now = Date()
            if let last = lastPersistAt[conversationID],
               now.timeIntervalSince(last) < Self.persistThrottle {
                return
            }
        }
        lastPersistAt[conversationID] = Date()
        persistMessage(messageID, in: conversationID)
    }

    private func persistMessage(_ messageID: UUID, in conversationID: UUID) {
        guard let repository, persistedConversationIDs.contains(conversationID),
              let ci = conversations.firstIndex(where: { $0.id == conversationID }),
              let message = conversations[ci].messages.first(where: { $0.id == messageID })
        else { return }
        do {
            try repository.updateMessage(message)
        } catch {
            debugLogPersistenceFailure(error, conversationID: conversationID)
            reportPersistenceFailure("本地历史保存失败")
        }
    }

    /// 向用户明确提示持久化失败（不静默丢失）；重复失败只保留首条提示
    private func reportPersistenceFailure(_ action: String) {
        guard persistenceFailureMessage == nil else { return }
        persistenceFailureMessage = "\(action)。当前内容仍保留在内存中；请检查磁盘空间或数据库文件。"
    }

    private func debugLogPersistenceFailure(_ error: Error,
                                            conversationID: UUID) {
#if DEBUG
        // 只输出对话 ID 与错误类型，不输出聊天内容
        NSLog("AI_CHAT_DB 写入失败 conversation=%@ error=%@",
              conversationID.uuidString, String(describing: error))
#else
        _ = error
        _ = conversationID
#endif
    }

#if DEBUG
    /// 截图/联调用：填充一条用户消息与系统提示
    func seedDemoIfRequested() {
        guard ProcessInfo.processInfo.environment["TERMFLOW_AI_DEMO"] == "1" else { return }
        draft = "帮我看看当前服务器的磁盘和 CPU 情况"
        sendDraft()
        draft = "先给出只读分析，不要执行命令"
    }
#endif
}

extension Notification.Name {
    /// 右侧 AI 面板请求对应 RDP 会话重新截屏（userInfo: sessionID / region）
    static let termFlowRDPVisionCaptureRequested = Notification.Name("termflow.rdpVisionCaptureRequested")
}
