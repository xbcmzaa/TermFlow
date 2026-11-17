import Testing
import Foundation
@testable import TermFlow

@MainActor
struct AIServerTargetResolverTests {

    private func target(_ id: UUID, name: String, runtime: UUID = UUID()) -> AIResolvedTarget {
        AIResolvedTarget(configID: id, runtimeSessionID: runtime,
                         displayName: name, source: .soleConnection)
    }

    private func input(conversation: [UUID] = [],
                       connected: [AIResolvedTarget],
                       existing: Set<UUID>? = nil,
                       ssh: Set<UUID>? = nil,
                       active: UUID? = nil,
                       workspace: UUID? = nil) -> AIServerTargetResolver.Input {
        let ids = existing ?? Set(connected.map(\.configID))
        return AIServerTargetResolver.Input(
            conversationTargetIDs: conversation,
            sessionIDs: ids,
            sshSessionIDs: ssh ?? ids,
            connected: connected,
            activeRuntimeSessionID: active,
            workspaceSelectedConfigID: workspace
        )
    }

    @Test("工作区明确选中的服务器优先于唯一/活动连接")
    func workspaceSelectionWins() {
        let first = target(UUID(), name: "web-01")
        let second = target(UUID(), name: "db-01")
        let result = AIServerTargetResolver.resolve(
            input(connected: [first, second], workspace: second.configID)
        )
        guard case .resolved(let resolved) = result else {
            Issue.record("应解析工作区选中的服务器，实际：\(result)")
            return
        }
        #expect(resolved.configID == second.configID)
        #expect(resolved.source == .workspaceSelection)
    }

    @Test("对话已关联的服务器优先于工作区选中")
    func conversationBeatsWorkspace() {
        let first = target(UUID(), name: "web-01")
        let second = target(UUID(), name: "db-01")
        let result = AIServerTargetResolver.resolve(
            input(conversation: [first.configID],
                  connected: [first, second],
                  workspace: second.configID)
        )
        guard case .resolved(let resolved) = result else {
            Issue.record("应解析对话关联的服务器，实际：\(result)")
            return
        }
        #expect(resolved.configID == first.configID)
        #expect(resolved.source == .conversation)
    }

    @Test("工作区选中的服务器未连接时不生效，多候选仍需询问")
    func workspaceSelectionRequiresConnection() {
        let first = target(UUID(), name: "web-01")
        let second = target(UUID(), name: "db-01")
        let offline = UUID()
        let result = AIServerTargetResolver.resolve(
            input(connected: [first, second], workspace: offline)
        )
        guard case .needsChoice(let candidates) = result else {
            Issue.record("未连接的选中服务器不应生效，实际：\(result)")
            return
        }
        #expect(candidates.count == 2)
    }

    @Test("唯一已连接服务器：自动解析，无需用户操作")
    func soleConnectionIsResolved() {
        let only = target(UUID(), name: "web-01")
        let result = AIServerTargetResolver.resolve(input(connected: [only]))
        guard case .resolved(let resolved) = result else {
            Issue.record("应自动解析唯一服务器，实际：\(result)")
            return
        }
        #expect(resolved.configID == only.configID)
        #expect(resolved.source == .soleConnection)
    }

    @Test("当前对话已关联的服务器优先于活动标签")
    func conversationTargetHasPriority() {
        let a = target(UUID(), name: "A")
        let b = target(UUID(), name: "B")
        let result = AIServerTargetResolver.resolve(
            input(conversation: [b.configID], connected: [a, b], active: a.runtimeSessionID)
        )
        guard case .resolved(let resolved) = result else {
            Issue.record("应使用对话关联服务器")
            return
        }
        #expect(resolved.configID == b.configID)
        #expect(resolved.source == .conversation)
    }

    @Test("多台已连接且无明确选择：询问用户，不自行选择")
    func multipleCandidatesRequireChoice() {
        let a = target(UUID(), name: "A")
        let b = target(UUID(), name: "B")
        let result = AIServerTargetResolver.resolve(input(connected: [a, b]))
        guard case .needsChoice(let candidates) = result else {
            Issue.record("多候选必须询问，实际：\(result)")
            return
        }
        #expect(candidates.count == 2)
    }

    @Test("多台已连接但当前活动 SSH 明确：使用活动服务器")
    func activeSessionIsUsedWhenUnambiguous() {
        let a = target(UUID(), name: "A")
        let b = target(UUID(), name: "B")
        let result = AIServerTargetResolver.resolve(
            input(connected: [a, b], active: b.runtimeSessionID)
        )
        guard case .resolved(let resolved) = result else {
            Issue.record("应使用活动 SSH")
            return
        }
        #expect(resolved.configID == b.configID)
        #expect(resolved.source == .activeSession)
    }

    @Test("对话已选择但服务器未连接：明确提示，不回退到其他服务器")
    func disconnectedConversationTargetDoesNotFallBack() {
        let selected = UUID()
        let other = target(UUID(), name: "other")
        let result = AIServerTargetResolver.resolve(
            input(conversation: [selected],
                  connected: [other],
                  existing: [selected, other.configID])
        )
        guard case .conversationTargetUnavailable(let reason) = result else {
            Issue.record("不得回退到其他服务器，实际：\(result)")
            return
        }
        #expect(reason.contains("未连接"))
    }

    @Test("对话关联的服务器已删除：提示重新选择")
    func missingConfigurationIsReported() {
        let selected = UUID()
        let result = AIServerTargetResolver.resolve(
            input(conversation: [selected], connected: [], existing: [], ssh: [])
        )
        guard case .conversationTargetUnavailable(let reason) = result else {
            Issue.record("应提示目标已删除")
            return
        }
        #expect(reason.contains("已删除"))
    }

    @Test("没有可用服务器：返回 none，保持普通聊天")
    func noServerMeansPlainChat() {
        #expect(AIServerTargetResolver.resolve(input(connected: [])) == .none)
    }
}
