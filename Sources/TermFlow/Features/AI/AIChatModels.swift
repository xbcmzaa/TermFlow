import Foundation

// MARK: - AI 对话领域模型
//
// UI、Store 与 SQLite 仓储共用这一套模型，避免“内存状态 / 持久化状态”两套枚举互相覆盖。
// 这些模型属于应用级数据：不包含服务器、会话或标签字段。

/// 消息生成终态（Phase 4 语义保持不变）
enum AIChatMessageState: String, Codable, Equatable, Sendable {
    case complete
    case streaming
    /// 连接异常中断且未收到协议正常结束标志；已接收文本保留
    case interrupted
    /// 用户主动停止；与网络中断区分
    case cancelled
    /// 请求失败且没有可用响应（HTTP/超时等），已接收文本保留
    case failed
}

/// 单条对话消息（含生成时的 Provider / 模型快照）
struct AIConversationMessage: Identifiable, Equatable, Sendable {
    let id: UUID
    let role: AIChatRole
    var content: String
    /// 模型的思考过程（reasoning_content）；仅展示，不随历史回传给模型
    var reasoning: String = ""
    let createdAt: Date
    var state: AIChatMessageState
    /// 正常结束来源（仅诊断用，不影响 UI 文案）
    var endReason: AIStreamEndReason?
    /// 生成时快照：Provider 配置后续被删除也不影响历史可读
    var providerID: UUID?
    var providerName: String
    var modelID: String?
    var modelName: String
    /// RDP 读屏截图：仅内存展示与本次会话使用，不写入数据库/磁盘。
    /// 重启后历史消息只剩文本，图片自然消失。
    var imagePNG: Data?

    init(id: UUID = UUID(),
         role: AIChatRole,
         content: String,
         reasoning: String = "",
         createdAt: Date = Date(),
         state: AIChatMessageState = .complete,
         endReason: AIStreamEndReason? = nil,
         providerID: UUID? = nil,
         providerName: String = "",
         modelID: String? = nil,
         modelName: String = "",
         imagePNG: Data? = nil) {
        self.id = id
        self.role = role
        self.content = content
        self.reasoning = reasoning
        self.createdAt = createdAt
        self.state = state
        self.endReason = endReason
        self.providerID = providerID
        self.providerName = providerName
        self.modelID = modelID
        self.modelName = modelName
        self.imagePNG = imagePNG
    }
}

/// 独立对话；`updatedAt` 为最近活动时间
struct AIConversation: Identifiable, Equatable, Sendable {
    let id: UUID
    var title: String
    var messages: [AIConversationMessage]
    let createdAt: Date
    var updatedAt: Date
    /// 本对话选择的服务器配置 ID 列表（仅选择，不代表授权读取或身份绑定）。
    /// 可随对话持久化；内存中的服务器身份绑定绝不随对话恢复。
    /// 第一项为「主执行目标」：受既有身份绑定架构限制，工具执行只作用于该服务器。
    var targetConfigIDs: [UUID]
    /// 对话归属的服务器（仅用于会话跟随/分组，**不授予任何执行权限**）。
    /// 与 targetConfigIDs 分离：归属可持久化恢复，授权仍由用户显式选择决定。
    var ownerConfigID: UUID?
    /// 本对话的 AI 访问模式（Phase 7）。可持久化；默认只读。
    var approvalMode: AIApprovalMode
    /// 计划模式：只读分析并输出方案，禁止任何变更执行。可持久化。
    var planningMode: Bool
    /// 本会话选择的模型（schema 16）。nil 表示跟随全局默认模型；
    /// providerID 与 modelID 必须成对存在，且模型需属于该服务提供方。
    var providerID: UUID?
    var modelID: String?
    /// Phase 12-C：较早消息的本地摘要（仅用于控制模型输入长度）。
    /// 摘要不替代原始消息：ai_message 始终完整保留。
    var contextSummary: String
    var contextSummaryAt: Date?
    /// 摘要覆盖的较早消息条数（从对话开头算起）
    var contextSummaryCovered: Int

    /// 主执行目标（列表首项）；历史数据只有单目标时等价于旧字段。
    var targetConfigID: UUID? { targetConfigIDs.first }

    init(id: UUID = UUID(),
         title: String = "新对话",
         messages: [AIConversationMessage] = [],
         createdAt: Date = Date(),
         updatedAt: Date = Date(),
         targetConfigID: UUID? = nil,
         targetConfigIDs: [UUID] = [],
         ownerConfigID: UUID? = nil,
         approvalMode: AIApprovalMode = .readOnly,
         planningMode: Bool = false,
         providerID: UUID? = nil,
         modelID: String? = nil,
         contextSummary: String = "",
         contextSummaryAt: Date? = nil,
         contextSummaryCovered: Int = 0) {
        self.id = id
        self.title = title
        self.messages = messages
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.targetConfigIDs = targetConfigIDs.isEmpty
            ? [targetConfigID].compactMap { $0 }
            : targetConfigIDs
        self.ownerConfigID = ownerConfigID
        self.approvalMode = approvalMode
        self.planningMode = planningMode
        self.providerID = providerID
        self.modelID = modelID
        self.contextSummary = contextSummary
        self.contextSummaryAt = contextSummaryAt
        self.contextSummaryCovered = contextSummaryCovered
    }
}
