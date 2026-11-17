import Foundation

/// AI 对话目标服务器的 UI 状态（第四阶段 A）。
/// 只根据“选择 + 现有配置 + 在线状态”派生，不触发探针、不建立上下文绑定。
/// 目标服务器是否同时是左侧活动 SSH 不影响可附加状态（第四阶段 C）。
enum AIServerTargetStatus: Equatable, Sendable {
    /// 当前对话尚未选择服务器
    case unselected
    /// 已保存的选择在会话库中已不存在
    case missingConfiguration
    /// 非 SSH 协议：明确不支持服务器监控上下文
    case unsupportedProtocol(SessionProtocol)
    /// SSH 已选择但当前没有连接
    case disconnected
    /// SSH 已选择且已连接，可进入上下文附加流程
    case readyToAttach

    static func resolve(configID: UUID?,
                        config: SessionConfig?,
                        isOnline: Bool) -> AIServerTargetStatus {
        guard configID != nil else { return .unselected }
        guard let config else { return .missingConfiguration }
        guard config.proto == .ssh else { return .unsupportedProtocol(config.proto) }
        guard isOnline else { return .disconnected }
        return .readyToAttach
    }
}
