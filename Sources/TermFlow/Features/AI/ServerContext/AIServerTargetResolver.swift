import Foundation

// MARK: - 自动目标服务器解析（Phase 11）
//
// 目标选择优先级：
// 1. 当前对话明确关联的服务器；
// 2. 工作区唯一一台已连接的 SSH 服务器；
// 3. 当前活动 SSH 服务器。
//
// 多候选且无法确定用户意图时必须询问，禁止自行选择；
// 没有可用服务器时返回 .none，普通聊天保持原行为。

enum AITargetSource: String, Equatable, Sendable {
    /// 当前对话明确关联（用户选择或此前自动采用）
    case conversation
    /// 用户在工作区明确选中的服务器（当前激活的 SSH 标签）
    case workspaceSelection
    /// 工作区唯一已连接的 SSH 服务器
    case soleConnection
    /// 当前活动 SSH 标签
    case activeSession
}

struct AIResolvedTarget: Equatable, Sendable {
    let configID: UUID
    let runtimeSessionID: UUID
    let displayName: String
    let source: AITargetSource

    func withSource(_ source: AITargetSource) -> AIResolvedTarget {
        AIResolvedTarget(configID: configID,
                         runtimeSessionID: runtimeSessionID,
                         displayName: displayName,
                         source: source)
    }
}

enum AITargetResolution: Equatable, Sendable {
    /// 唯一明确目标
    case resolved(AIResolvedTarget)
    /// 多个候选：必须由用户明确选择，不得自行执行
    case needsChoice([AIResolvedTarget])
    /// 对话已明确选择的服务器当前不可执行（未连接 / 已删除 / 协议不支持）
    case conversationTargetUnavailable(reason: String)
    /// 没有可用服务器：按普通聊天处理
    case none
}

enum AIServerTargetResolver {

    struct Input: Sendable {
        /// 当前对话已保存的目标（首项为主执行目标）
        let conversationTargetIDs: [UUID]
        /// 会话库中存在的全部配置
        let sessionIDs: Set<UUID>
        /// 会话库中的 SSH 配置
        let sshSessionIDs: Set<UUID>
        /// 当前已连接的 SSH 服务器
        let connected: [AIResolvedTarget]
        /// 当前活动 SSH 的运行时连接（非 SSH / 未连接时为 nil）
        let activeRuntimeSessionID: UUID?
        /// 用户在工作区明确选中的服务器配置（Phase 12-D；nil = 未明确选中）
        let workspaceSelectedConfigID: UUID?

        init(conversationTargetIDs: [UUID],
             sessionIDs: Set<UUID>,
             sshSessionIDs: Set<UUID>,
             connected: [AIResolvedTarget],
             activeRuntimeSessionID: UUID?,
             workspaceSelectedConfigID: UUID? = nil) {
            self.conversationTargetIDs = conversationTargetIDs
            self.sessionIDs = sessionIDs
            self.sshSessionIDs = sshSessionIDs
            self.connected = connected
            self.activeRuntimeSessionID = activeRuntimeSessionID
            self.workspaceSelectedConfigID = workspaceSelectedConfigID
        }
    }

    static func resolve(_ input: Input) -> AITargetResolution {
        // 1. 当前对话明确关联的服务器优先，且不回退到其他候选
        if let primary = input.conversationTargetIDs.first {
            guard input.sessionIDs.contains(primary) else {
                return .conversationTargetUnavailable(reason: "目标服务器已删除，请重新选择")
            }
            guard input.sshSessionIDs.contains(primary) else {
                return .conversationTargetUnavailable(reason: "当前目标不是 SSH 服务器，无法执行服务器操作")
            }
            guard let target = input.connected.first(where: { $0.configID == primary }) else {
                return .conversationTargetUnavailable(reason: "目标服务器未连接，请先连接该 SSH 会话")
            }
            return .resolved(target.withSource(.conversation))
        }

        // 2. 用户在工作区明确选中的服务器（激活的 SSH 标签）
        if let selectedID = input.workspaceSelectedConfigID,
           let selected = input.connected.first(where: { $0.configID == selectedID }) {
            return .resolved(selected.withSource(.workspaceSelection))
        }

        // 3. 工作区唯一已连接服务器
        if input.connected.count == 1, let only = input.connected.first {
            return .resolved(only.withSource(.soleConnection))
        }

        // 4. 当前活动 SSH 标签
        if let activeID = input.activeRuntimeSessionID,
           let active = input.connected.first(where: { $0.runtimeSessionID == activeID }) {
            return .resolved(active.withSource(.activeSession))
        }

        // 5. 多候选：必须询问
        if input.connected.count > 1 {
            return .needsChoice(input.connected)
        }

        return .none
    }
}
