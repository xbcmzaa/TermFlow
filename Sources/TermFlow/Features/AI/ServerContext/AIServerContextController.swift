import Foundation
import Combine

/// AI 服务器上下文生命周期（仅内存）。
///
/// 职责边界：
/// - 维护「配置 + 运行时连接实例 + 远端身份」绑定；
/// - 绑定的目标连接实例断线、重连、身份冲突时严格失效并递增 `contextEpoch`；
/// - 提供组装票据，供后续阶段在注入前校验；
/// - 不采集数据、不调用 AI、不涉及 UI。
///
/// D10 调整（第四阶段 C）：绑定不再依赖左侧「当前活动 SSH」。
/// AI 目标服务器由用户选择的配置决定；切换左侧标签只改变 `activeSSH` 展示值，
/// 不会使目标服务器绑定失效。失效条件收敛为目标连接实例本身：
/// 断开、重连（新 connectionInstanceID）、身份冲突、解除、更换目标。
/// `configID` / `runtimeSessionID` / `connectionInstanceID` / 身份 / `contextEpoch` /
/// 组装票据 / 预览确认 / 冲突失效 / 断线重连失效全部保留。
@MainActor
final class AIServerContextController: ObservableObject {

    struct ActiveSSH: Equatable, Sendable {
        let configID: UUID
        let runtimeSessionID: UUID
        /// 每次真正建立 SSH 连接生成的新标识；同一终端重连会变化
        let connectionInstanceID: UUID
        let displayName: String
        let host: String
        let username: String
        let port: Int
    }

    private struct CachedContext: Equatable, Sendable {
        let contextEpoch: UInt64
        let payload: String
    }

    @Published private(set) var bindings: [UUID: ServerContextBinding] = [:]
    /// 左侧当前活动 SSH（仅用于界面/诊断，不再驱动绑定失效）
    @Published private(set) var activeSSH: ActiveSSH?

    /// 当前进程内各终端会话最近一次成功建立的连接实例（runtimeSessionID → 连接）
    private var liveConnections: [UUID: ActiveSSH] = [:]
    private var caches: [UUID: CachedContext] = [:]
    /// 单调递增的上下文版本号（不从 0 开始，便于区分「从未附加」）
    private var nextEpoch: UInt64 = 1

    // MARK: - 活动 SSH 生命周期

    /// 终端每次进入 connected 时调用。
    /// 同一运行时连接重复收到 connected 时复用现有连接实例；
    /// 只有先前已收到 connectionLost（重连/断开）后再次 connected，才生成新实例。
    func connectionEstablished(runtimeSessionID: UUID,
                               config: SessionConfig,
                               isActive: Bool) {
        guard config.proto == .ssh else { return }

        // 重复 connected：不生成新 connectionInstanceID，不失效绑定
        if let existing = liveConnections[runtimeSessionID] {
            if isActive { activeSSH = existing }
            return
        }

        let entry = ActiveSSH(
            configID: config.id,
            runtimeSessionID: runtimeSessionID,
            connectionInstanceID: UUID(),
            displayName: config.displayName,
            host: config.host,
            username: config.username,
            port: config.port
        )
        liveConnections[runtimeSessionID] = entry
        if isActive {
            activeSSH = entry
        }
    }

    /// 终端断开 / 重连开始 / 关闭时调用。幂等：重复调用不会重复失效。
    func connectionLost(runtimeSessionID: UUID) {
        guard let entry = liveConnections.removeValue(forKey: runtimeSessionID) else { return }
        if activeSSH?.connectionInstanceID == entry.connectionInstanceID {
            activeSSH = nil
        }
        invalidateBindings(for: entry.connectionInstanceID, reason: .connectionLost)
    }

    /// 活动标签切换时调用；nil = 当前活动标签不是已连接的 SSH。
    /// D10（第四阶段 C 调整）：只更新展示值，不使任何绑定失效。
    /// AI 目标服务器独立于左侧活动标签，绑定失效只由目标连接实例决定。
    func setActiveSSH(runtimeSessionID: UUID?) {
        guard let id = runtimeSessionID, let entry = liveConnections[id] else {
            activeSSH = nil
            return
        }
        activeSSH = entry
    }

    /// 标签关闭后裁剪已不存在的连接实例（幂等）。
    func pruneConnections(keeping runtimeSessionIDs: Set<UUID>) {
        let stale = liveConnections.keys.filter { !runtimeSessionIDs.contains($0) }
        for id in stale {
            connectionLost(runtimeSessionID: id)
        }
    }

    // MARK: - 附加 / 解除

    /// 显式附加指定目标 SSH 连接。调用方提供探针取得的真实握手身份信号。
    /// `targetRuntimeSessionID` 必须是当前仍存活的 SSH 连接实例；
    /// 与左侧活动标签无关（D10 第四阶段 C 调整）。
    func attach(conversationID: UUID,
                targetRuntimeSessionID: UUID,
                identity: ServerIdentitySignals,
                trustedHostKeyFingerprint: String? = nil,
                lowConfidenceConfirmed: Bool = false) -> ServerContextAttachOutcome {
        guard let target = liveConnections[targetRuntimeSessionID] else {
            return .rejected(.targetNotConnected)
        }

        // 已信任指纹与本次握手指纹明确不一致：拒绝并让旧绑定失效
        if let trusted = trustedHostKeyFingerprint,
           let actual = identity.hostKeyFingerprint,
           trusted != actual {
            invalidate(conversationID, .identityConflict(.untrustedHostKey))
            return .rejected(.identityConflict(.untrustedHostKey))
        }

        let confidence = ServerIdentityVerifier.attachmentConfidence(identity)
        if confidence == .low && !lowConfidenceConfirmed {
            return .requiresLowConfidenceConfirmation
        }

        let binding = ServerContextBinding(
            conversationID: conversationID,
            configID: target.configID,
            runtimeSessionID: target.runtimeSessionID,
            connectionInstanceID: target.connectionInstanceID,
            displayName: target.displayName,
            host: target.host,
            username: target.username,
            port: target.port,
            boundAt: Date(),
            identityAtBind: identity,
            confidence: confidence,
            degradedReasons: degradedReasons(for: identity, confidence: confidence),
            contextEpoch: nextEpoch,
            lowConfidenceConfirmed: lowConfidenceConfirmed,
            previewConfirmedEpoch: nil,
            invalidation: nil,
            lastVerifiedAt: nil
        )
        nextEpoch += 1
        bindings[conversationID] = binding
        caches[conversationID] = nil
        return .attached
    }

    /// Host Key 与 machine-id 同时缺失时的一次性风险确认。
    /// 只对当前连接实例有效；重连后需要重新确认。
    @discardableResult
    func confirmLowConfidence(conversationID: UUID) -> Bool {
        guard var binding = bindings[conversationID],
              binding.invalidation == nil,
              binding.confidence == .low,
              liveConnections[binding.runtimeSessionID]?.connectionInstanceID == binding.connectionInstanceID else {
            return false
        }
        binding.lowConfidenceConfirmed = true
        bindings[conversationID] = binding
        return true
    }

    func detach(conversationID: UUID) {
        bindings[conversationID] = nil
        caches[conversationID] = nil
    }

    // MARK: - 首次上下文授权（Phase 11：系统自动确认，无人工预览）

    /// 标记当前绑定版本已授权。自动上下文准备在建立绑定后立即调用；
    /// 绑定失效、重新附加或身份冲突都会让它自动失效。
    @discardableResult
    func confirmPreview(conversationID: UUID, contextEpoch: UInt64) -> Bool {
        guard var binding = bindings[conversationID],
              binding.invalidation == nil,
              binding.contextEpoch == contextEpoch,
              assemblyAllowed(binding) else {
            return false
        }
        binding.previewConfirmedEpoch = binding.contextEpoch
        bindings[conversationID] = binding
        return true
    }

    /// 当前绑定是否已通过首次预览确认（后续注入的前置条件之一）。
    func isPreviewConfirmed(conversationID: UUID) -> Bool {
        guard let binding = bindings[conversationID], binding.invalidation == nil else {
            return false
        }
        return binding.previewConfirmedEpoch == binding.contextEpoch
    }

    /// 是否允许注入：绑定可组装且首次预览已确认。
    func isInjectionReady(conversationID: UUID) -> Bool {
        isPreviewConfirmed(conversationID: conversationID)
            && beginAssembly(conversationID: conversationID) != nil
    }

    // MARK: - 身份复核

    /// 用新的探针身份复核绑定；冲突立即失效，缺失只降级。
    @discardableResult
    func verifyIdentity(conversationID: UUID,
                        current: ServerIdentitySignals) -> ServerIdentityVerdict {
        guard var binding = bindings[conversationID], binding.invalidation == nil else {
            return .unbound
        }
        let verdict = ServerIdentityVerifier.verify(
            baseline: binding.identityAtBind,
            current: current
        )
        switch verdict {
        case .unbound:
            return .unbound
        case .conflict(let conflict):
            invalidate(conversationID, .identityConflict(conflict))
            return .conflict(conflict)
        case .strong:
            binding.confidence = .strong
            binding.degradedReasons = []
            binding.lastVerifiedAt = Date()
            bindings[conversationID] = binding
            return .strong
        case .degraded(let reasons):
            binding.confidence = .degraded
            binding.degradedReasons = reasons
            binding.lastVerifiedAt = Date()
            bindings[conversationID] = binding
            return .degraded(reasons)
        case .lowConfidence:
            binding.confidence = .low
            binding.degradedReasons = [.lowConfidence]
            binding.lastVerifiedAt = Date()
            bindings[conversationID] = binding
            return .lowConfidence
        }
    }

    // MARK: - 状态与组装

    /// 当前进程内某运行时连接最近一次成功建立的连接实例（只读查询）。
    func liveConnectionInstance(for runtimeSessionID: UUID) -> UUID? {
        liveConnections[runtimeSessionID]?.connectionInstanceID
    }

    func binding(for conversationID: UUID) -> ServerContextBinding? {
        bindings[conversationID]
    }

    func state(for conversationID: UUID) -> ServerContextState {
        guard let binding = bindings[conversationID] else { return .unbound }
        if let invalidation = binding.invalidation {
            switch invalidation {
            case .identityConflict(let conflict):
                return .identityConflict(conflict)
            case .connectionLost:
                return .disconnected
            case .targetConnectionChanged:
                return .invalidated(invalidation)
            }
        }
        // 有效绑定必须与目标运行时连接实例一致；不一致说明上下文不可继续使用。
        guard binding.connectionInstanceID
                == liveConnections[binding.runtimeSessionID]?.connectionInstanceID else {
            return .invalidated(.targetConnectionChanged)
        }
        switch binding.confidence {
        case .strong:
            return .active
        case .degraded:
            return .identityDegraded(binding.degradedReasons)
        case .low:
            return .identityDegraded([.lowConfidence])
        }
    }

    /// 开始组装上下文：返回票据； nil = 当前不可组装。
    func beginAssembly(conversationID: UUID) -> ServerContextAssemblyTicket? {
        guard let binding = bindings[conversationID], assemblyAllowed(binding) else {
            return nil
        }
        return ServerContextAssemblyTicket(
            conversationID: conversationID,
            configID: binding.configID,
            runtimeSessionID: binding.runtimeSessionID,
            connectionInstanceID: binding.connectionInstanceID,
            contextEpoch: binding.contextEpoch
        )
    }

    /// 注入前的最终校验：任何失效、换连接、epoch 变化都会让旧请求作废。
    func isAssemblyValid(_ ticket: ServerContextAssemblyTicket) -> Bool {
        guard let binding = bindings[ticket.conversationID],
              assemblyAllowed(binding),
              binding.contextEpoch == ticket.contextEpoch,
              binding.connectionInstanceID == ticket.connectionInstanceID,
              binding.configID == ticket.configID,
              binding.runtimeSessionID == ticket.runtimeSessionID else {
            return false
        }
        return true
    }

    // MARK: - 上下文缓存（第三阶段只预留槽位）

    @discardableResult
    func storeCachedContext(_ payload: String, conversationID: UUID) -> Bool {
        guard let binding = bindings[conversationID], assemblyAllowed(binding) else {
            return false
        }
        caches[conversationID] = CachedContext(
            contextEpoch: binding.contextEpoch,
            payload: payload
        )
        return true
    }

    func cachedContext(conversationID: UUID) -> String? {
        guard let cached = caches[conversationID],
              let binding = bindings[conversationID],
              binding.invalidation == nil,
              binding.contextEpoch == cached.contextEpoch else {
            return nil
        }
        return cached.payload
    }

    // MARK: - 内部

    private func assemblyAllowed(_ binding: ServerContextBinding) -> Bool {
        guard binding.invalidation == nil,
              liveConnections[binding.runtimeSessionID]?.connectionInstanceID
                == binding.connectionInstanceID else {
            return false
        }
        if binding.confidence == .low && !binding.lowConfidenceConfirmed {
            return false
        }
        return true
    }

    private func invalidate(_ conversationID: UUID,
                            _ invalidation: ServerContextInvalidation) {
        guard var binding = bindings[conversationID], binding.invalidation == nil else { return }
        binding.invalidation = invalidation
        binding.contextEpoch = nextEpoch
        nextEpoch += 1
        bindings[conversationID] = binding
        caches[conversationID] = nil
    }

    private func invalidateBindings(for connectionInstanceID: UUID,
                                    reason: ServerContextInvalidation) {
        let targets = bindings
            .filter { $0.value.connectionInstanceID == connectionInstanceID && $0.value.invalidation == nil }
            .map(\.key)
        for conversationID in targets {
            invalidate(conversationID, reason)
        }
    }

    private func degradedReasons(for identity: ServerIdentitySignals,
                                 confidence: ServerIdentityConfidence) -> Set<ServerIdentityDegradedReason> {
        if confidence == .low { return [.lowConfidence] }
        var reasons: Set<ServerIdentityDegradedReason> = []
        if identity.hostKeyFingerprint == nil { reasons.insert(.hostKeyUnavailable) }
        if identity.machineIDHash == nil { reasons.insert(.machineIDUnavailable) }
        if identity.hostname == nil || identity.systemName == nil
            || identity.kernelRelease == nil || identity.bootTime == nil {
            reasons.insert(.auxiliaryIncomplete)
        }
        return reasons
    }
}
