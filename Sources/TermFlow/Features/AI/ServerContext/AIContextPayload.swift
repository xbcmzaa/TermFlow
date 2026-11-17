import Foundation

/// 一次已授权的服务器上下文，用于当前对话的单次 Provider 请求。
/// 不持久化、不写入其他对话；`ticket` 用于发送前与流式期间的失效校验。
struct AIContextPayload: Equatable, Sendable {
    let conversationID: UUID
    let configID: UUID
    let serverName: String
    let contextEpoch: UInt64
    let ticket: ServerContextAssemblyTicket
    let systemContent: String
}

/// 上下文注入的数据来源。实现方负责确认「首次预览已确认」与绑定仍有效。
@MainActor
protocol AIContextProviding: AnyObject {
    /// nil = 当前对话没有可用授权上下文（普通对话继续可用）。
    func contextPayload(conversationID: UUID) -> AIContextPayload?
    /// 发送前与流式期间的最终校验。
    func isContextPayloadValid(_ payload: AIContextPayload) -> Bool
}
