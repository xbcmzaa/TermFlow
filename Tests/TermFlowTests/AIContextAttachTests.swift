import Testing
import Foundation
@testable import TermFlow

private actor ContextMockTransport: AIProbeTransport {
    private let delay: Duration
    private let builder: @Sendable (AIProbeRequest) -> AIProbeRawOutcome

    init(delay: Duration = .zero,
         builder: @escaping @Sendable (AIProbeRequest) -> AIProbeRawOutcome) {
        self.delay = delay
        self.builder = builder
    }

    func fetch(_ request: AIProbeRequest) async -> AIProbeRawOutcome {
        if delay != .zero {
            try? await Task.sleep(for: delay)
        }
        return builder(request)
    }
}

@MainActor
struct AIContextAttachTests {

    private func makeConfig(name: String = "web-01") -> SessionConfig {
        var config = SessionConfig()
        config.name = name
        config.host = "192.0.2.30"
        config.username = "tester"
        return config
    }

    private nonisolated func identityOutput(hostname: String = "web-01",
                                            machineID: String = "machine-abc") -> String {
        """
        ___XT_PROBE_ID_HOST___
        \(hostname)
        ___XT_PROBE_ID_UNAME___
        Linux 6.8.0 x86_64
        ___XT_PROBE_ID_BOOT___
        2026-01-01 10:00:00
        ___XT_PROBE_ID_MACHINE___
        \(machineID)
        ___XT_PROBE_ID_END___
        """
    }

    private nonisolated func rawOutcome(hostKey: String? = "SHA256:REAL",
                                        machineID: String = "machine-abc") -> AIProbeRawOutcome {
        var outcome = AIProbeRawOutcome()
        outcome.outputs[.identity] = identityOutput(machineID: machineID)
        outcome.capturedAt[.identity] = Date()
        outcome.hostKeyFingerprint = hostKey
        outcome.hostKeyKeyType = hostKey == nil ? nil : "ssh-ed25519"
        return outcome
    }

    private func makeCoordinator(raw: AIProbeRawOutcome,
                                 delay: Duration = .zero,
                                 knownFingerprint: String? = "SHA256:REAL")
        -> (AIServerContextCoordinator, AIServerContextController) {
        let controller = AIServerContextController()
        let transport = ContextMockTransport(delay: delay) { _ in raw }
        let probe = AIReadOnlyProbe(transport: transport, minimumInterval: 0)
        let coordinator = AIServerContextCoordinator(
            controller: controller,
            probe: probe,
            monitor: MonitorManager(defaults: UserDefaults(suiteName: "ai-context-test-\(UUID())")!),
            knownFingerprint: { _ in knownFingerprint }
        )
        return (coordinator, controller)
    }

    private func makeTerminal(_ config: SessionConfig) -> TerminalSession {
        TerminalSession(config: config,
                        credentials: .password("pw"),
                        hostKeyDecider: { _ in true },
                        jumpPlan: .direct)
    }

    /// 建立与 terminal.id 对应的运行时连接，并返回该终端
    private func connect(_ controller: AIServerContextController,
                         config: SessionConfig,
                         isActive: Bool = true) -> TerminalSession {
        let terminal = makeTerminal(config)
        controller.connectionEstablished(runtimeSessionID: terminal.id,
                                         config: config,
                                         isActive: isActive)
        return terminal
    }

    @Test("自动准备：无需用户确认即可建立绑定并注入上下文")
    func autoPrepareBindsAndAuthorizes() async throws {
        let config = makeConfig()
        let (coordinator, controller) = makeCoordinator(raw: rawOutcome())
        let terminal = connect(controller, config: config)
        let conversationID = UUID()

        let result = await coordinator.prepare(conversationID: conversationID,
                                               target: config,
                                               terminal: terminal)

        #expect(result.isReady)
        #expect(controller.state(for: conversationID) == .active)
        #expect(controller.isInjectionReady(conversationID: conversationID))
        let payload = try #require(coordinator.contextPayload(conversationID: conversationID))
        #expect(payload.systemContent.contains("[服务器只读上下文]"))
        #expect(payload.systemContent.contains("web-01"))
        #expect(!payload.systemContent.contains("machine-abc"))
    }

    @Test("Host Key 与 machine-id 同时缺失：不自动信任，拒绝准备")
    func lowConfidenceIsNotAutoTrusted() async {
        let config = makeConfig()
        let (coordinator, controller) = makeCoordinator(raw: rawOutcome(hostKey: nil, machineID: ""))
        let terminal = connect(controller, config: config)
        let conversationID = UUID()

        let result = await coordinator.prepare(conversationID: conversationID,
                                               target: config,
                                               terminal: terminal)

        #expect(!result.isReady)
        #expect(result.failureMessage?.contains("无法确认服务器身份") == true)
        #expect(controller.binding(for: conversationID) == nil)
        #expect(coordinator.contextPayload(conversationID: conversationID) == nil)
    }

    @Test("已信任指纹与本次握手指纹不一致：拒绝且不建立绑定")
    func untrustedHostKeyRejected() async {
        let config = makeConfig()
        let (coordinator, controller) = makeCoordinator(raw: rawOutcome(hostKey: "SHA256:OTHER"),
                                                        knownFingerprint: "SHA256:REAL")
        let terminal = connect(controller, config: config)
        let conversationID = UUID()

        let result = await coordinator.prepare(conversationID: conversationID,
                                               target: config,
                                               terminal: terminal)

        #expect(!result.isReady)
        #expect(result.failureMessage?.contains("Host Key") == true)
        #expect(controller.binding(for: conversationID) == nil)
    }

    @Test("身份降级（machine-id 不可用）可自动准备，状态保持 identityDegraded")
    func degradedIdentityCanBePrepared() async {
        let config = makeConfig()
        let (coordinator, controller) = makeCoordinator(raw: rawOutcome(machineID: ""))
        let terminal = connect(controller, config: config)
        let conversationID = UUID()

        let result = await coordinator.prepare(conversationID: conversationID,
                                               target: config,
                                               terminal: terminal)

        #expect(result == .ready(.degraded))
        #expect(controller.state(for: conversationID)
                == .identityDegraded([.machineIDUnavailable]))
        #expect(controller.isInjectionReady(conversationID: conversationID))
    }

    @Test("目标切换立即清除旧绑定、快照与上下文")
    func changeTargetClearsBinding() async throws {
        let config = makeConfig()
        let (coordinator, controller) = makeCoordinator(raw: rawOutcome())
        let terminal = connect(controller, config: config)
        let conversationID = UUID()

        #expect((await coordinator.prepare(conversationID: conversationID,
                                           target: config,
                                           terminal: terminal)).isReady)
        #expect(coordinator.contextPayload(conversationID: conversationID) != nil)

        coordinator.changeTarget(conversationID: conversationID)

        #expect(controller.binding(for: conversationID) == nil)
        #expect(!controller.isInjectionReady(conversationID: conversationID))
        #expect(coordinator.contextPayload(conversationID: conversationID) == nil)
    }

    @Test("断线后旧授权失效；重连后再次发送会重新自动准备")
    func disconnectThenReprepare() async throws {
        let config = makeConfig()
        let (coordinator, controller) = makeCoordinator(raw: rawOutcome())
        let terminal = connect(controller, config: config)
        let conversationID = UUID()

        #expect((await coordinator.prepare(conversationID: conversationID,
                                           target: config,
                                           terminal: terminal)).isReady)
        let ticket = try #require(controller.beginAssembly(conversationID: conversationID))

        controller.connectionLost(runtimeSessionID: terminal.id)
        #expect(!controller.isInjectionReady(conversationID: conversationID))
        #expect(!controller.isAssemblyValid(ticket))

        controller.connectionEstablished(runtimeSessionID: terminal.id,
                                         config: config,
                                         isActive: true)
        #expect((await coordinator.prepare(conversationID: conversationID,
                                           target: config,
                                           terminal: terminal)).isReady)
        #expect(controller.isInjectionReady(conversationID: conversationID))
    }

    @Test("探测期间切换目标：旧请求不得回写绑定或快照")
    func targetChangeDuringProbeDiscardsResult() async {
        let config = makeConfig()
        let (coordinator, controller) = makeCoordinator(raw: rawOutcome(),
                                                        delay: .milliseconds(150))
        let terminal = connect(controller, config: config)
        let conversationID = UUID()

        let task = Task {
            await coordinator.prepare(conversationID: conversationID,
                                      target: config,
                                      terminal: terminal)
        }
        try? await Task.sleep(for: .milliseconds(30))
        #expect(coordinator.phase(for: conversationID) == .preparing)
        coordinator.changeTarget(conversationID: conversationID)
        _ = await task.value

        #expect(coordinator.phase(for: conversationID) == .idle)
        #expect(controller.binding(for: conversationID) == nil)
    }

    @Test("同一连接实例上身份变化：立即失效并拒绝继续")
    func identityChangeInvalidatesBinding() async {
        let config = makeConfig()
        let controller = AIServerContextController()
        // 第一次探针返回原身份，随后返回变化的 Host Key
        let responses = LockedOutcomes([
            rawOutcome(hostKey: "SHA256:REAL"),
            rawOutcome(hostKey: "SHA256:CHANGED")
        ])
        let transport = ContextMockTransport { _ in responses.next() }
        let coordinator = AIServerContextCoordinator(
            controller: controller,
            probe: AIReadOnlyProbe(transport: transport, minimumInterval: 0),
            monitor: MonitorManager(defaults: UserDefaults(suiteName: "ai-context-test-\(UUID())")!),
            knownFingerprint: { _ in "SHA256:REAL" }
        )
        let terminal = connect(controller, config: config)
        let conversationID = UUID()

        #expect((await coordinator.prepare(conversationID: conversationID,
                                           target: config,
                                           terminal: terminal)).isReady)
        let result = await coordinator.prepare(conversationID: conversationID,
                                               target: config,
                                               terminal: terminal)

        #expect(!result.isReady)
        #expect(controller.binding(for: conversationID) == nil)
        #expect(coordinator.contextPayload(conversationID: conversationID) == nil)
    }
}

/// 按调用顺序返回探针结果（测试用）
private final class LockedOutcomes: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [AIProbeRawOutcome]

    init(_ values: [AIProbeRawOutcome]) {
        self.values = values
    }

    func next() -> AIProbeRawOutcome {
        lock.lock()
        defer { lock.unlock() }
        if values.count > 1 {
            return values.removeFirst()
        }
        return values.first ?? AIProbeRawOutcome()
    }
}
