import Foundation
import Combine

// MARK: - 自动服务器上下文准备（Phase 11）
//
// 替代原「用户点击附加上下文 → 预览 → 确认」流程：
// 用户发送消息后，系统自动解析目标、运行独立只读探针、校验 Host Key 与远端身份，
// 建立内部绑定并直接授权当前上下文（不再要求用户确认）。
//
// 安全边界不变：
// - 只读探针，不采集日志/配置/环境变量/凭据；
// - Host Key 与机器身份同时缺失（low）时不自动信任，停止上下文准备；
// - 身份与绑定时不一致立即失效，不静默沿用旧授权；
// - 绑定仍按运行时连接实例与 contextEpoch 严格校验。

enum AIContextPreparationFailure: Equatable, Sendable {
    case unsupportedProtocol
    case targetNotConnected
    case trustedHostKeyChanged
    case identityConflict(ServerIdentityConflict)
    /// Host Key 与 machine-id 同时缺失：不得自动判定身份可信
    case lowConfidence
    case probeFailed(String)

    var message: String {
        switch self {
        case .unsupportedProtocol:
            return "当前协议不支持服务器操作，请选择 SSH 服务器"
        case .targetNotConnected:
            return "目标服务器的 SSH 连接不可用，请先连接该服务器"
        case .trustedHostKeyChanged:
            return "本次握手的 Host Key 与已信任指纹不一致，已停止服务器操作"
        case .identityConflict(let conflict):
            switch conflict {
            case .hostKeyChanged: return "服务器 Host Key 已变化，旧身份绑定已失效，请重新确认该服务器"
            case .machineIDChanged: return "服务器 machine-id 已变化，旧身份绑定已失效，请重新确认该服务器"
            case .hostnameChanged: return "服务器主机名已变化，旧身份绑定已失效"
            case .osChanged: return "服务器操作系统信息已变化，旧身份绑定已失效"
            case .kernelChanged: return "服务器内核版本已变化，旧身份绑定已失效"
            case .bootTimeChanged: return "服务器启动时间已变化，旧身份绑定已失效"
            case .untrustedHostKey: return "本次握手的 Host Key 与已信任指纹不一致，已停止服务器操作"
            }
        case .lowConfidence:
            return "无法确认服务器身份（Host Key 与 machine-id 均不可用），已停止自动上下文获取；请在终端确认该服务器后再重试"
        case .probeFailed(let detail):
            return "服务器身份探针失败：\(detail)"
        }
    }
}

enum AIContextPreparation: Equatable, Sendable {
    case ready(ServerIdentityConfidence)
    case failed(AIContextPreparationFailure)

    var isReady: Bool {
        if case .ready = self { return true }
        return false
    }

    var failureMessage: String? {
        if case .failed(let failure) = self { return failure.message }
        return nil
    }
}

@MainActor
final class AIServerContextCoordinator: ObservableObject, AIContextProviding {

    /// 仅用于状态展示，不要求用户确认
    enum Phase: Equatable {
        case idle
        case preparing
        case ready(ServerIdentityConfidence)
        case failed(String)
    }

    @Published private(set) var phases: [UUID: Phase] = [:]

    private let controller: AIServerContextController
    private let probe: AIReadOnlyProbe
    private let builder: AIContextSnapshotBuilder
    private let knownFingerprint: (SessionConfig) -> String?
    /// 防止目标切换后旧异步探针回写
    private var tokens: [UUID: UUID] = [:]
    /// 最近一次成功探针快照（按对话隔离）；失效后清除
    private var snapshots: [UUID: AIProbeSnapshot] = [:]

    init(controller: AIServerContextController,
         probe: AIReadOnlyProbe,
         monitor: MonitorManager,
         knownFingerprint: @escaping (SessionConfig) -> String?) {
        self.controller = controller
        self.probe = probe
        self.builder = AIContextSnapshotBuilder(monitor: monitor)
        self.knownFingerprint = knownFingerprint
    }

    func phase(for conversationID: UUID?) -> Phase {
        guard let conversationID else { return .idle }
        return phases[conversationID] ?? .idle
    }

    // MARK: - 自动准备

    /// 自动准备服务器上下文：
    /// 连接检查 → 身份探针 → Host Key 校验 → 身份复核/绑定 → 内部授权。
    /// 整个过程无用户确认；失败时返回明确原因，由调用方如实告知用户。
    func prepare(conversationID: UUID,
                 target: SessionConfig,
                 terminal: TerminalSession) async -> AIContextPreparation {
        guard target.proto == .ssh else {
            return record(.failed(.unsupportedProtocol), conversationID: conversationID)
        }
        guard controller.liveConnectionInstance(for: terminal.id) != nil else {
            return record(.failed(.targetNotConnected), conversationID: conversationID)
        }

        let token = UUID()
        tokens[conversationID] = token
        phases[conversationID] = .preparing

        let snapshot = await probe.probe(
            groups: [.identity, .failedUnits],
            config: target,
            credentials: terminal.credentials,
            hostKeyDecider: terminal.hostKeyDecider,
            jumpPlan: terminal.jumpPlan
        )
        guard tokens[conversationID] == token else {
            return .failed(.probeFailed("上下文准备已取消"))
        }

        let identity = snapshot.identitySignals
        if identity.hostKeyFingerprint == nil, identity.machineIDHash == nil {
            controller.detach(conversationID: conversationID)
            snapshots[conversationID] = nil
            if let detail = AIContextSnapshotBuilder.probeErrorText(snapshot.errors[.identity]) {
                return record(.failed(.probeFailed(detail)), conversationID: conversationID)
            }
            return record(.failed(.lowConfidence), conversationID: conversationID)
        }

        // 已有同连接绑定：用新探针结果复核身份，冲突立即失效
        if let binding = controller.binding(for: conversationID),
           binding.configID == target.id,
           binding.runtimeSessionID == terminal.id,
           binding.connectionInstanceID == controller.liveConnectionInstance(for: terminal.id) {
            let verdict = controller.verifyIdentity(conversationID: conversationID,
                                                    current: identity)
            switch verdict {
            case .conflict(let conflict):
                controller.detach(conversationID: conversationID)
                snapshots[conversationID] = nil
                AISecurityAuditLog.shared.record(
                    type: .serverIdentityCheckFailed,
                    conversationID: conversationID,
                    targetConfigID: target.id,
                    runtimeSessionID: terminal.id,
                    connectionInstanceID: binding.connectionInstanceID,
                    result: "blocked",
                    reason: "identity_changed_\(conflict.rawValue)"
                )
                return record(.failed(.identityConflict(conflict)), conversationID: conversationID)
            case .lowConfidence:
                controller.detach(conversationID: conversationID)
                snapshots[conversationID] = nil
                return record(.failed(.lowConfidence), conversationID: conversationID)
            case .unbound:
                return await attach(conversationID: conversationID,
                                    target: target,
                                    terminal: terminal,
                                    snapshot: snapshot,
                                    identity: identity)
            case .strong, .degraded:
                guard let refreshed = controller.binding(for: conversationID),
                      controller.confirmPreview(conversationID: conversationID,
                                                contextEpoch: refreshed.contextEpoch) else {
                    return record(.failed(.probeFailed("绑定状态异常")), conversationID: conversationID)
                }
                snapshots[conversationID] = snapshot
                phases[conversationID] = .ready(refreshed.confidence)
                return .ready(refreshed.confidence)
            }
        }

        return await attach(conversationID: conversationID,
                            target: target,
                            terminal: terminal,
                            snapshot: snapshot,
                            identity: identity)
    }

    /// 校验非主目标的身份（多服务器只读诊断）。不建立对话级绑定。
    func verifyIdentityOnly(target: SessionConfig,
                            terminal: TerminalSession) async -> AIContextPreparation {
        guard target.proto == .ssh else { return .failed(.unsupportedProtocol) }
        guard controller.liveConnectionInstance(for: terminal.id) != nil else {
            return .failed(.targetNotConnected)
        }
        let snapshot = await probe.probe(
            groups: [.identity],
            config: target,
            credentials: terminal.credentials,
            hostKeyDecider: terminal.hostKeyDecider,
            jumpPlan: terminal.jumpPlan
        )
        let identity = snapshot.identitySignals
        guard let actual = identity.hostKeyFingerprint else {
            if let detail = AIContextSnapshotBuilder.probeErrorText(snapshot.errors[.identity]) {
                return .failed(.probeFailed(detail))
            }
            return .failed(.lowConfidence)
        }
        if let trusted = knownFingerprint(target), trusted != actual {
            return .failed(.trustedHostKeyChanged)
        }
        return .ready(ServerIdentityVerifier.attachmentConfidence(identity))
    }

    // MARK: - 失效与解除

    /// 目标切换 / 对话切换：旧绑定、快照与进行中的探针全部作废。
    func reset(conversationID: UUID) {
        tokens[conversationID] = UUID()
        snapshots[conversationID] = nil
        phases[conversationID] = nil
    }

    /// 更换目标服务器：立即解除绑定（不沿用旧授权）。
    func changeTarget(conversationID: UUID) {
        detach(conversationID: conversationID)
    }

    /// 解除上下文：绑定、授权、票据、快照一并清除。
    func detach(conversationID: UUID) {
        reset(conversationID: conversationID)
        controller.detach(conversationID: conversationID)
    }

    // MARK: - Provider 上下文（仅当前有效绑定可用）

    func contextPayload(conversationID: UUID) -> AIContextPayload? {
        guard controller.isPreviewConfirmed(conversationID: conversationID),
              let ticket = controller.beginAssembly(conversationID: conversationID),
              let binding = controller.binding(for: conversationID),
              let snapshot = snapshots[conversationID] else {
            return nil
        }
        let items = builder.items(configID: binding.configID, snapshot: snapshot)
        guard controller.isInjectionReady(conversationID: conversationID),
              controller.isAssemblyValid(ticket) else {
            return nil
        }
        return AIContextPayload(
            conversationID: conversationID,
            configID: binding.configID,
            serverName: binding.displayName,
            contextEpoch: binding.contextEpoch,
            ticket: ticket,
            systemContent: AIContextPromptBuilder.systemContent(
                serverName: binding.displayName,
                host: binding.host,
                username: binding.username,
                port: binding.port,
                hostKeyFingerprint: binding.identityAtBind.hostKeyFingerprint,
                items: items
            )
        )
    }

    func isContextPayloadValid(_ payload: AIContextPayload) -> Bool {
        controller.isInjectionReady(conversationID: payload.conversationID)
            && controller.isAssemblyValid(payload.ticket)
            && controller.binding(for: payload.conversationID)?.contextEpoch == payload.contextEpoch
    }

    // MARK: - 内部

    private func attach(conversationID: UUID,
                        target: SessionConfig,
                        terminal: TerminalSession,
                        snapshot: AIProbeSnapshot,
                        identity: ServerIdentitySignals) async -> AIContextPreparation {
        let outcome = controller.attach(
            conversationID: conversationID,
            targetRuntimeSessionID: terminal.id,
            identity: identity,
            trustedHostKeyFingerprint: knownFingerprint(target),
            lowConfidenceConfirmed: false
        )
        switch outcome {
        case .attached:
            guard let binding = controller.binding(for: conversationID),
                  controller.confirmPreview(conversationID: conversationID,
                                            contextEpoch: binding.contextEpoch) else {
                controller.detach(conversationID: conversationID)
                return record(.failed(.probeFailed("绑定状态异常")), conversationID: conversationID)
            }
            snapshots[conversationID] = snapshot
            phases[conversationID] = .ready(binding.confidence)
            return .ready(binding.confidence)
        case .requiresLowConfidenceConfirmation:
            controller.detach(conversationID: conversationID)
            snapshots[conversationID] = nil
            return record(.failed(.lowConfidence), conversationID: conversationID)
        case .rejected(.identityConflict(let conflict)):
            snapshots[conversationID] = nil
            let failure: AIContextPreparationFailure = conflict == .untrustedHostKey
                ? .trustedHostKeyChanged
                : .identityConflict(conflict)
            return record(.failed(failure), conversationID: conversationID)
        case .rejected(.targetNotConnected):
            snapshots[conversationID] = nil
            return record(.failed(.targetNotConnected), conversationID: conversationID)
        }
    }

    @discardableResult
    private func record(_ result: AIContextPreparation,
                        conversationID: UUID) -> AIContextPreparation {
        if case .failed(let failure) = result {
            phases[conversationID] = .failed(failure.message)
        }
        return result
    }
}
