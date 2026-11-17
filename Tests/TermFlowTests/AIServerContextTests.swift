import Testing
import Foundation
@testable import TermFlow

@MainActor
struct AIServerContextTests {

    private func makeConfig(name: String = "web-01", host: String = "192.0.2.10") -> SessionConfig {
        var config = SessionConfig()
        config.name = name
        config.host = host
        config.username = "tester"
        return config
    }

    private func makeIdentity(hostKey: String? = "SHA256:AAA",
                              machineID: String? = "machine-hash-a",
                              hostname: String? = "web-01",
                              os: String? = "Linux",
                              kernel: String? = "6.8.0",
                              boot: String? = "2026-01-01 10:00:00") -> ServerIdentitySignals {
        ServerIdentitySignals(
            hostKeyFingerprint: hostKey,
            hostKeyKeyType: hostKey == nil ? nil : "ssh-ed25519",
            machineIDHash: machineID,
            hostname: hostname,
            systemName: os,
            kernelRelease: kernel,
            bootTime: boot
        )
    }

    private func bind(_ controller: AIServerContextController,
                      conversationID: UUID = UUID(),
                      runtimeID: UUID,
                      identity: ServerIdentitySignals? = nil,
                      trusted: String? = nil,
                      confirmed: Bool = false) -> (UUID, ServerContextAttachOutcome) {
        let id = conversationID
        let outcome = controller.attach(
            conversationID: id,
            targetRuntimeSessionID: runtimeID,
            identity: identity ?? makeIdentity(),
            trustedHostKeyFingerprint: trusted,
            lowConfidenceConfirmed: confirmed
        )
        return (id, outcome)
    }

    // MARK: - 附加与身份可信度

    @Test("建立连接不会自动绑定上下文")
    func connectionDoesNotAutoBind() {
        let controller = AIServerContextController()
        controller.connectionEstablished(runtimeSessionID: UUID(), config: makeConfig(), isActive: true)

        #expect(controller.bindings.isEmpty)
        #expect(controller.state(for: UUID()) == .unbound)
        #expect(controller.beginAssembly(conversationID: UUID()) == nil)
    }

    @Test("强身份附加：配置 + 运行时连接 + 握手身份三重绑定")
    func attachesStrongIdentity() throws {
        let controller = AIServerContextController()
        let config = makeConfig()
        let runtimeID = UUID()
        controller.connectionEstablished(runtimeSessionID: runtimeID, config: config, isActive: true)

        let (conversationID, outcome) = bind(controller, runtimeID: runtimeID, trusted: "SHA256:AAA")
        #expect(outcome == .attached)
        let binding = try #require(controller.binding(for: conversationID))
        #expect(binding.configID == config.id)
        #expect(binding.runtimeSessionID == runtimeID)
        #expect(binding.connectionInstanceID == controller.activeSSH?.connectionInstanceID)
        #expect(binding.confidence == .strong)
        #expect(binding.identityAtBind.hostKeyFingerprint == "SHA256:AAA")
        #expect(binding.identityAtBind.machineIDHash == "machine-hash-a")
        #expect(controller.state(for: conversationID) == .active)
        #expect(controller.beginAssembly(conversationID: conversationID) != nil)
    }

    @Test("非活动目标 SSH 仍可建立独立绑定")
    func attachesNonActiveTarget() throws {
        let controller = AIServerContextController()
        let configA = makeConfig(name: "A")
        let configB = makeConfig(name: "B")
        let runtimeA = UUID()
        let runtimeB = UUID()
        controller.connectionEstablished(runtimeSessionID: runtimeA, config: configA, isActive: true)
        controller.connectionEstablished(runtimeSessionID: runtimeB, config: configB, isActive: false)

        let (conversationID, outcome) = bind(controller, runtimeID: runtimeB, trusted: "SHA256:AAA")
        #expect(outcome == .attached)
        let binding = try #require(controller.binding(for: conversationID))
        #expect(binding.configID == configB.id)
        #expect(binding.runtimeSessionID == runtimeB)
        #expect(binding.connectionInstanceID != controller.activeSSH?.connectionInstanceID)
        #expect(controller.state(for: conversationID) == .active)
        #expect(controller.beginAssembly(conversationID: conversationID) != nil)
    }

    @Test("已信任指纹与本次握手指纹不一致时拒绝附加")
    func rejectsUntrustedHostKey() {
        let controller = AIServerContextController()
        let runtimeID = UUID()
        controller.connectionEstablished(runtimeSessionID: runtimeID, config: makeConfig(), isActive: true)

        let (conversationID, outcome) = bind(controller, runtimeID: runtimeID, trusted: "SHA256:OTHER")
        #expect(outcome == .rejected(.identityConflict(.untrustedHostKey)))
        #expect(controller.binding(for: conversationID) == nil)
    }

    @Test("machine-id 缺失但 Host Key 一致：identityDegraded")
    func degradedWhenMachineIDMissing() {
        let controller = AIServerContextController()
        let runtimeID = UUID()
        controller.connectionEstablished(runtimeSessionID: runtimeID, config: makeConfig(), isActive: true)

        let (conversationID, outcome) = bind(controller, runtimeID: runtimeID,
                                              identity: makeIdentity(machineID: nil))
        #expect(outcome == .attached)
        let binding = controller.binding(for: conversationID)
        #expect(binding?.confidence == .degraded)
        #expect(controller.state(for: conversationID)
                == .identityDegraded([.machineIDUnavailable]))
        #expect(controller.beginAssembly(conversationID: conversationID) != nil)
    }

    @Test("Host Key 与 machine-id 同时缺失：先要求一次性确认，再以 low 附加")
    func lowConfidenceRequiresConfirmation() {
        let controller = AIServerContextController()
        let runtimeID = UUID()
        controller.connectionEstablished(runtimeSessionID: runtimeID, config: makeConfig(), isActive: true)
        let conversationID = UUID()
        let identity = makeIdentity(hostKey: nil, machineID: nil)

        let first = controller.attach(conversationID: conversationID,
                                      targetRuntimeSessionID: runtimeID,
                                      identity: identity)
        #expect(first == .requiresLowConfidenceConfirmation)
        #expect(controller.binding(for: conversationID) == nil)
        #expect(controller.beginAssembly(conversationID: conversationID) == nil)

        let second = controller.attach(conversationID: conversationID,
                                       targetRuntimeSessionID: runtimeID,
                                       identity: identity,
                                       lowConfidenceConfirmed: true)
        #expect(second == .attached)
        #expect(controller.state(for: conversationID) == .identityDegraded([.lowConfidence]))
        #expect(controller.beginAssembly(conversationID: conversationID) != nil)
    }

    // MARK: - 身份复核

    @Test("Host Key 变化：identityConflict，旧上下文立即失效")
    func hostKeyChangeInvalidates() throws {
        let controller = AIServerContextController()
        let runtimeID = UUID()
        controller.connectionEstablished(runtimeSessionID: runtimeID, config: makeConfig(), isActive: true)
        let (conversationID, _) = bind(controller, runtimeID: runtimeID)
        let binding = try #require(controller.binding(for: conversationID))
        let ticket = try #require(controller.beginAssembly(conversationID: conversationID))
        #expect(controller.storeCachedContext("context", conversationID: conversationID))

        let verdict = controller.verifyIdentity(
            conversationID: conversationID,
            current: makeIdentity(hostKey: "SHA256:CHANGED")
        )
        #expect(verdict == .conflict(.hostKeyChanged))
        #expect(controller.state(for: conversationID) == .identityConflict(.hostKeyChanged))
        #expect(controller.beginAssembly(conversationID: conversationID) == nil)
        #expect(!controller.isAssemblyValid(ticket))
        #expect(controller.cachedContext(conversationID: conversationID) == nil)
        #expect(controller.binding(for: conversationID)?.contextEpoch ?? 0 > binding.contextEpoch)
    }

    @Test("machine-id 哈希变化：identityConflict")
    func machineIDChangeInvalidates() {
        let controller = AIServerContextController()
        let runtimeID = UUID()
        controller.connectionEstablished(runtimeSessionID: runtimeID, config: makeConfig(), isActive: true)
        let (conversationID, _) = bind(controller, runtimeID: runtimeID)

        let verdict = controller.verifyIdentity(
            conversationID: conversationID,
            current: makeIdentity(machineID: "machine-hash-b")
        )
        #expect(verdict == .conflict(.machineIDChanged))
        #expect(controller.state(for: conversationID) == .identityConflict(.machineIDChanged))
    }

    @Test("辅助身份明确冲突：identityConflict")
    func auxiliaryConflictInvalidates() {
        let controller = AIServerContextController()
        let runtimeID = UUID()
        controller.connectionEstablished(runtimeSessionID: runtimeID, config: makeConfig(), isActive: true)
        let (conversationID, _) = bind(controller, runtimeID: runtimeID)

        let verdict = controller.verifyIdentity(
            conversationID: conversationID,
            current: makeIdentity(hostname: "other-host")
        )
        #expect(verdict == .conflict(.hostnameChanged))
        #expect(controller.state(for: conversationID) == .identityConflict(.hostnameChanged))
    }

    @Test("辅助信息缺失只降级，不判定冲突")
    func auxiliaryMissingDegradesOnly() {
        let controller = AIServerContextController()
        let runtimeID = UUID()
        controller.connectionEstablished(runtimeSessionID: runtimeID, config: makeConfig(), isActive: true)
        let (conversationID, _) = bind(controller, runtimeID: runtimeID)

        let verdict = controller.verifyIdentity(
            conversationID: conversationID,
            current: makeIdentity(boot: nil)
        )
        #expect(verdict == .degraded([.auxiliaryIncomplete]))
        #expect(controller.state(for: conversationID)
                == .identityDegraded([.auxiliaryIncomplete]))
        #expect(controller.beginAssembly(conversationID: conversationID) != nil)
    }

    @Test("绑定后 Host Key 与 machine-id 同时缺失：low 且需确认")
    func verifyToLowNeedsConfirmation() {
        let controller = AIServerContextController()
        let runtimeID = UUID()
        controller.connectionEstablished(runtimeSessionID: runtimeID, config: makeConfig(), isActive: true)
        let (conversationID, _) = bind(controller, runtimeID: runtimeID)

        let verdict = controller.verifyIdentity(
            conversationID: conversationID,
            current: makeIdentity(hostKey: nil, machineID: nil)
        )
        #expect(verdict == .lowConfidence)
        #expect(controller.beginAssembly(conversationID: conversationID) == nil)
        #expect(controller.confirmLowConfidence(conversationID: conversationID))
        #expect(controller.beginAssembly(conversationID: conversationID) != nil)
    }

    // MARK: - 生命周期与严格失效

    @Test("切换左侧活动 SSH：目标绑定保持有效（D10 调整）")
    func activeSSHSwitchKeepsTargetBinding() throws {
        let controller = AIServerContextController()
        let configA = makeConfig(name: "A")
        let configB = makeConfig(name: "B")
        let runtimeA = UUID()
        controller.connectionEstablished(runtimeSessionID: runtimeA, config: configA, isActive: true)
        let (conversationA, _) = bind(controller, runtimeID: runtimeA)
        let binding = try #require(controller.binding(for: conversationA))
        let ticket = try #require(controller.beginAssembly(conversationID: conversationA))
        #expect(controller.storeCachedContext("A-context", conversationID: conversationA))

        let runtimeB = UUID()
        controller.connectionEstablished(runtimeSessionID: runtimeB, config: configB, isActive: true)

        #expect(controller.activeSSH?.runtimeSessionID == runtimeB)
        #expect(controller.state(for: conversationA) == .active)
        #expect(controller.beginAssembly(conversationID: conversationA) != nil)
        #expect(controller.isAssemblyValid(ticket))
        #expect(controller.cachedContext(conversationID: conversationA) == "A-context")
        #expect(controller.binding(for: conversationA)?.contextEpoch == binding.contextEpoch)
    }

    @Test("切到非 SSH 页面：目标绑定保持有效")
    func nonSSHTabKeepsTargetBinding() throws {
        let controller = AIServerContextController()
        let runtimeID = UUID()
        controller.connectionEstablished(runtimeSessionID: runtimeID, config: makeConfig(), isActive: true)
        let (conversationID, _) = bind(controller, runtimeID: runtimeID)
        let binding = try #require(controller.binding(for: conversationID))
        let ticket = try #require(controller.beginAssembly(conversationID: conversationID))
        #expect(controller.storeCachedContext("context", conversationID: conversationID))

        controller.setActiveSSH(runtimeSessionID: nil)
        #expect(controller.activeSSH == nil)
        #expect(controller.state(for: conversationID) == .active)
        #expect(controller.isAssemblyValid(ticket))
        #expect(controller.cachedContext(conversationID: conversationID) == "context")

        controller.setActiveSSH(runtimeSessionID: runtimeID)
        #expect(controller.state(for: conversationID) == .active)
        #expect(controller.binding(for: conversationID)?.contextEpoch == binding.contextEpoch)
    }

    @Test("重复 connected：不生成新连接实例，不失效绑定")
    func duplicateConnectedKeepsInstance() throws {
        let controller = AIServerContextController()
        let runtimeID = UUID()
        let config = makeConfig()
        controller.connectionEstablished(runtimeSessionID: runtimeID, config: config, isActive: true)
        let instance = try #require(controller.activeSSH?.connectionInstanceID)
        let (conversationID, _) = bind(controller, runtimeID: runtimeID)
        let epoch = try #require(controller.binding(for: conversationID)?.contextEpoch)
        let ticket = try #require(controller.beginAssembly(conversationID: conversationID))
        #expect(controller.storeCachedContext("context", conversationID: conversationID))

        controller.connectionEstablished(runtimeSessionID: runtimeID, config: config, isActive: true)

        #expect(controller.activeSSH?.connectionInstanceID == instance)
        #expect(controller.binding(for: conversationID)?.contextEpoch == epoch)
        #expect(controller.state(for: conversationID) == .active)
        #expect(controller.isAssemblyValid(ticket))
        #expect(controller.cachedContext(conversationID: conversationID) == "context")
    }

    @Test("同一活动 SSH 重复切换：不失效、不重复递增 epoch")
    func repeatedSameActiveSSHIsStable() throws {
        let controller = AIServerContextController()
        let runtimeID = UUID()
        controller.connectionEstablished(runtimeSessionID: runtimeID, config: makeConfig(), isActive: true)
        let (conversationID, _) = bind(controller, runtimeID: runtimeID)
        let binding = try #require(controller.binding(for: conversationID))
        #expect(controller.storeCachedContext("context", conversationID: conversationID))

        controller.setActiveSSH(runtimeSessionID: runtimeID)
        controller.setActiveSSH(runtimeSessionID: runtimeID)

        #expect(controller.state(for: conversationID) == .active)
        #expect(controller.binding(for: conversationID)?.contextEpoch == binding.contextEpoch)
        #expect(controller.cachedContext(conversationID: conversationID) == "context")
    }

    @Test("同一终端重连：旧绑定 disconnected，必须重新附加")
    func reconnectInvalidatesBinding() throws {
        let controller = AIServerContextController()
        let runtimeID = UUID()
        let config = makeConfig()
        controller.connectionEstablished(runtimeSessionID: runtimeID, config: config, isActive: true)
        let (conversationID, _) = bind(controller, runtimeID: runtimeID)
        let ticket = try #require(controller.beginAssembly(conversationID: conversationID))
        let oldInstance = controller.activeSSH?.connectionInstanceID

        // 真实重连：先 reconnecting/closed（connectionLost），再 connected
        controller.connectionLost(runtimeSessionID: runtimeID)
        controller.connectionEstablished(runtimeSessionID: runtimeID, config: config, isActive: true)

        #expect(controller.activeSSH?.connectionInstanceID != oldInstance)
        #expect(controller.state(for: conversationID) == .disconnected)
        #expect(!controller.isAssemblyValid(ticket))
        #expect(controller.attach(conversationID: conversationID,
                                  targetRuntimeSessionID: runtimeID,
                                  identity: makeIdentity()) == .attached)
    }

    @Test("重连后迟到的旧 connected 不覆盖新连接实例")
    func lateConnectedDoesNotOverwriteNewInstance() throws {
        let controller = AIServerContextController()
        let runtimeID = UUID()
        let config = makeConfig()
        controller.connectionEstablished(runtimeSessionID: runtimeID, config: config, isActive: true)
        controller.connectionLost(runtimeSessionID: runtimeID)
        controller.connectionEstablished(runtimeSessionID: runtimeID, config: config, isActive: true)
        let newInstance = try #require(controller.activeSSH?.connectionInstanceID)
        let (conversationID, _) = bind(controller, runtimeID: runtimeID)
        let epoch = try #require(controller.binding(for: conversationID)?.contextEpoch)

        // 旧连接的迟到 connected
        controller.connectionEstablished(runtimeSessionID: runtimeID, config: config, isActive: true)

        #expect(controller.activeSSH?.connectionInstanceID == newInstance)
        #expect(controller.binding(for: conversationID)?.contextEpoch == epoch)
        #expect(controller.state(for: conversationID) == .active)
    }

    @Test("连接断开：disconnected、active 清空、票据作废")
    func connectionLostInvalidates() throws {
        let controller = AIServerContextController()
        let runtimeID = UUID()
        controller.connectionEstablished(runtimeSessionID: runtimeID, config: makeConfig(), isActive: true)
        let (conversationID, _) = bind(controller, runtimeID: runtimeID)
        let ticket = try #require(controller.beginAssembly(conversationID: conversationID))

        controller.connectionLost(runtimeSessionID: runtimeID)

        #expect(controller.activeSSH == nil)
        #expect(controller.state(for: conversationID) == .disconnected)
        #expect(!controller.isAssemblyValid(ticket))
        #expect(controller.beginAssembly(conversationID: conversationID) == nil)
    }

    @Test("重复断开/重复失效安全且幂等")
    func repeatedInvalidationIsSafe() {
        let controller = AIServerContextController()
        let runtimeID = UUID()
        controller.connectionEstablished(runtimeSessionID: runtimeID, config: makeConfig(), isActive: true)
        let (conversationID, _) = bind(controller, runtimeID: runtimeID)
        let epoch = controller.binding(for: conversationID)?.contextEpoch

        controller.connectionLost(runtimeSessionID: runtimeID)
        controller.connectionLost(runtimeSessionID: runtimeID)
        controller.connectionLost(runtimeSessionID: UUID())

        #expect(controller.binding(for: conversationID)?.contextEpoch == epoch.map { $0 + 1 })
        #expect(controller.state(for: conversationID) == .disconnected)
    }

    @Test("标签关闭裁剪连接：绑定失效")
    func pruneConnectionsInvalidates() {
        let controller = AIServerContextController()
        let runtimeID = UUID()
        controller.connectionEstablished(runtimeSessionID: runtimeID, config: makeConfig(), isActive: true)
        let (conversationID, _) = bind(controller, runtimeID: runtimeID)

        controller.pruneConnections(keeping: [])

        #expect(controller.activeSSH == nil)
        #expect(controller.state(for: conversationID) == .disconnected)
    }

    @Test("解除绑定：unbound、缓存清空、票据作废")
    func detachClearsEverything() throws {
        let controller = AIServerContextController()
        let runtimeID = UUID()
        controller.connectionEstablished(runtimeSessionID: runtimeID, config: makeConfig(), isActive: true)
        let (conversationID, _) = bind(controller, runtimeID: runtimeID)
        let ticket = try #require(controller.beginAssembly(conversationID: conversationID))
        #expect(controller.storeCachedContext("context", conversationID: conversationID))

        controller.detach(conversationID: conversationID)

        #expect(controller.state(for: conversationID) == .unbound)
        #expect(controller.binding(for: conversationID) == nil)
        #expect(controller.cachedContext(conversationID: conversationID) == nil)
        #expect(!controller.isAssemblyValid(ticket))
    }

    @Test("目标连接不存在时不能附加")
    func attachWithoutLiveTargetRejected() {
        let controller = AIServerContextController()
        let outcome = controller.attach(conversationID: UUID(),
                                        targetRuntimeSessionID: UUID(),
                                        identity: makeIdentity())
        #expect(outcome == .rejected(.targetNotConnected))
    }

    @Test("预览确认与 contextEpoch 绑定，失效后自动撤销")
    func previewConfirmationIsEpochScoped() throws {
        let controller = AIServerContextController()
        let runtimeID = UUID()
        controller.connectionEstablished(runtimeSessionID: runtimeID, config: makeConfig(), isActive: true)
        let (conversationID, _) = bind(controller, runtimeID: runtimeID)
        let binding = try #require(controller.binding(for: conversationID))

        #expect(!controller.isPreviewConfirmed(conversationID: conversationID))
        #expect(!controller.confirmPreview(conversationID: conversationID,
                                           contextEpoch: binding.contextEpoch + 99))
        #expect(!controller.isPreviewConfirmed(conversationID: conversationID))

        #expect(controller.confirmPreview(conversationID: conversationID,
                                          contextEpoch: binding.contextEpoch))
        #expect(controller.isPreviewConfirmed(conversationID: conversationID))
        #expect(controller.isInjectionReady(conversationID: conversationID))

        controller.connectionLost(runtimeSessionID: binding.runtimeSessionID)
        #expect(!controller.isPreviewConfirmed(conversationID: conversationID))
        #expect(!controller.isInjectionReady(conversationID: conversationID))
    }

    @Test("重新附加会清除旧的预览确认")
    func reattachClearsPreviewConfirmation() throws {
        let controller = AIServerContextController()
        let runtimeID = UUID()
        controller.connectionEstablished(runtimeSessionID: runtimeID, config: makeConfig(), isActive: true)
        let (conversationID, _) = bind(controller, runtimeID: runtimeID)
        let epoch = try #require(controller.binding(for: conversationID)?.contextEpoch)
        #expect(controller.confirmPreview(conversationID: conversationID, contextEpoch: epoch))
        #expect(controller.isPreviewConfirmed(conversationID: conversationID))

        #expect(controller.attach(conversationID: conversationID,
                                  targetRuntimeSessionID: runtimeID,
                                  identity: makeIdentity()) == .attached)
        #expect(!controller.isPreviewConfirmed(conversationID: conversationID))
    }

    @Test("探针快照转换为身份信号：只保留 machine-id 哈希与握手指纹")
    func snapshotMapsToIdentitySignals() {
        let snapshot = AIProbeSnapshot(
            configID: UUID(),
            groups: [.identity],
            identity: ProbeHostIdentity(
                hostname: "web-01",
                systemName: "Linux",
                kernelRelease: "6.8.0",
                arch: "x86_64",
                bootTime: "2026-01-01 10:00:00",
                machineIDHash: "hash-only"
            ),
            failedUnits: nil,
            errors: [:],
            groupCapturedAt: [:],
            duration: 0,
            truncated: false,
            hostKeyFingerprint: "SHA256:REAL",
            hostKeyKeyType: "ssh-ed25519"
        )
        let signals = snapshot.identitySignals
        #expect(signals.hostKeyFingerprint == "SHA256:REAL")
        #expect(signals.hostKeyKeyType == "ssh-ed25519")
        #expect(signals.machineIDHash == "hash-only")
        #expect(signals.hostname == "web-01")
        #expect(signals.systemName == "Linux")
        #expect(signals.kernelRelease == "6.8.0")
        #expect(signals.bootTime == "2026-01-01 10:00:00")
    }
}
