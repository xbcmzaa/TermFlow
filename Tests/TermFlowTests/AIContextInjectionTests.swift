import Testing
import Foundation
@testable import TermFlow

// MARK: - 测试替身

private actor InjectionMockTransport: AIProbeTransport {
    private let builder: @Sendable (AIProbeRequest) -> AIProbeRawOutcome

    init(builder: @escaping @Sendable (AIProbeRequest) -> AIProbeRawOutcome) {
        self.builder = builder
    }

    func fetch(_ request: AIProbeRequest) async -> AIProbeRawOutcome {
        builder(request)
    }
}

/// 记录 Provider 收到的消息，并允许测试控制流结束。
private final class InjectionStreamer: AIChatStreaming, @unchecked Sendable {
    struct Start {
        let messages: [AIChatMessage]
        let yield: (AIStreamEvent) -> Void
        let finish: (Error?) -> Void
    }

    private let lock = NSLock()
    private var storage: [Start] = []

    var allStarts: [Start] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    var latestStart: Start? {
        lock.lock()
        defer { lock.unlock() }
        return storage.last
    }

    func stream(provider: AIProviderConfig,
                model: AIModelConfig,
                messages: [AIChatMessage]) -> AsyncThrowingStream<AIStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let start = Start(
                messages: messages,
                yield: { continuation.yield($0) },
                finish: { error in
                    if let error { continuation.finish(throwing: error) }
                    else { continuation.finish() }
                }
            )
            lock.lock()
            storage.append(start)
            lock.unlock()
        }
    }
}

@MainActor
private final class StubContextProvider: AIContextProviding {
    var payload: AIContextPayload?
    var valid = true

    func contextPayload(conversationID: UUID) -> AIContextPayload? {
        guard payload?.conversationID == conversationID else { return nil }
        return payload
    }

    func isContextPayloadValid(_ payload: AIContextPayload) -> Bool { valid }
}

private struct InjectionEnvironment {
    let controller: AIServerContextController
    let coordinator: AIServerContextCoordinator
    let monitor: MonitorManager
    let store: AIAssistantStore
    let streamer: InjectionStreamer
    let provider: AIProviderConfig
    let model: AIModelConfig
}

@MainActor
struct AIContextInjectionTests {

    // MARK: 构造

    private func makeConfig(name: String = "web-01",
                            host: String = "192.0.2.40") -> SessionConfig {
        var config = SessionConfig()
        config.name = name
        config.host = host
        config.username = "tester"
        config.proto = .ssh
        return config
    }

    private nonisolated func identityOutput(machineID: String = "machine-abc") -> String {
        """
        ___XT_PROBE_ID_HOST___
        web-01
        ___XT_PROBE_ID_UNAME___
        Linux 6.8.0 x86_64
        ___XT_PROBE_ID_BOOT___
        2026-01-01 10:00:00
        ___XT_PROBE_ID_MACHINE___
        \(machineID)
        ___XT_PROBE_ID_END___
        """
    }

    private nonisolated func failedUnitsOutput(_ body: String,
                                               exit: Int = 0) -> String {
        """
        ___XT_PROBE_SYSTEMD_BEGIN___
        \(body)
        ___XT_PROBE_SYSTEMD_EXIT:\(exit)___
        ___XT_PROBE_SYSTEMD_END___
        """
    }

    private nonisolated func outcome(hostKey: String? = "SHA256:REAL",
                                     machineID: String = "machine-abc",
                                     units: [String] = []) -> AIProbeRawOutcome {
        var outcome = AIProbeRawOutcome()
        outcome.outputs[.identity] = identityOutput(machineID: machineID)
        outcome.outputs[.failedUnits] = failedUnitsOutput(units.joined(separator: "\n"))
        outcome.capturedAt[.identity] = Date()
        outcome.capturedAt[.failedUnits] = Date()
        outcome.hostKeyFingerprint = hostKey
        outcome.hostKeyKeyType = hostKey == nil ? nil : "ssh-ed25519"
        return outcome
    }

    private func makeEnvironment(hostKey: String? = "SHA256:REAL",
                                 machineID: String = "machine-abc",
                                 units: [String] = [])
        -> InjectionEnvironment {
        let controller = AIServerContextController()
        let monitor = MonitorManager(defaults: UserDefaults(suiteName: "ai-injection-\(UUID())")!)
        let raw = outcome(hostKey: hostKey, machineID: machineID, units: units)
        let transport = InjectionMockTransport { _ in raw }
        let probe = AIReadOnlyProbe(transport: transport, minimumInterval: 0)
        let coordinator = AIServerContextCoordinator(
            controller: controller,
            probe: probe,
            monitor: monitor,
            knownFingerprint: { _ in "SHA256:REAL" }
        )
        let streamer = InjectionStreamer()
        let store = AIAssistantStore(streamer: streamer,
                                     defaults: UserDefaults(suiteName: "ai-injection-store-\(UUID())")!)
        store.contextProvider = coordinator
        let provider = AIProviderConfig(kind: .ollama, name: "Local", requiresAPIKey: false)
        let model = AIModelConfig(providerID: provider.id, modelID: "test-model")
        return InjectionEnvironment(controller: controller,
                                    coordinator: coordinator,
                                    monitor: monitor,
                                    store: store,
                                    streamer: streamer,
                                    provider: provider,
                                    model: model)
    }

    private func connect(_ env: InjectionEnvironment,
                         config: SessionConfig,
                         isActive: Bool = true) -> TerminalSession {
        let terminal = TerminalSession(config: config,
                                       credentials: .password("pw"),
                                       hostKeyDecider: { _ in true },
                                       jumpPlan: .direct)
        env.controller.connectionEstablished(runtimeSessionID: terminal.id,
                                             config: config,
                                             isActive: isActive)
        return terminal
    }

    /// Phase 11：发送后自动准备上下文，不再需要人工确认
    @discardableResult
    private func attachAndConfirm(_ env: InjectionEnvironment,
                                  config: SessionConfig,
                                  terminal: TerminalSession,
                                  conversationID: UUID) async -> Bool {
        let result = await env.coordinator.prepare(conversationID: conversationID,
                                                  target: config,
                                                  terminal: terminal)
        return result.isReady
    }

    private func send(_ env: InjectionEnvironment, text: String) {
        env.store.draft = text
        env.store.send(provider: env.provider, model: env.model)
    }

    private func systemContents(_ streamer: InjectionStreamer) -> [String] {
        guard let start = streamer.latestStart else { return [] }
        return start.messages.filter { $0.role == .system }.map(\.content)
    }

    private func waitUntil(_ condition: () -> Bool) async {
        for _ in 0..<100 {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    // MARK: 1. 附加、确认后注入

    @Test("确认后 Provider 请求包含服务器上下文、来源与采集时间")
    func injectsApprovedContext() async {
        let env = makeEnvironment(units: ["nginx.service"])
        let config = makeConfig()
        let terminal = connect(env, config: config)
        let conversationID = env.store.activeConversationID
        env.store.setTargetServer(config.id)

        #expect(await attachAndConfirm(env, config: config, terminal: terminal,
                                       conversationID: conversationID))
        send(env, text: "分析这台服务器")

        let context = systemContents(env.streamer)
        #expect(context.count == 1)
        let text = context.first ?? ""
        #expect(text.contains("[服务器只读上下文]"))
        #expect(text.contains("web-01"))
        #expect(text.contains("来源：Monitor"))
        #expect(text.contains("来源：independent_probe"))
        #expect(text.contains("采集："))
        #expect(text.contains("年龄："))
        #expect(text.contains("nginx.service"))
        #expect(!text.contains("machine-abc"))
        #expect(!text.contains("machine-hash"))
    }

    // MARK: 2/3. 非活动目标与活动标签切换

    @Test("当前终端在 A，AI 目标为已连接的 B 时可附加并注入 B 的数据")
    func injectsNonActiveTarget() async {
        let env = makeEnvironment()
        let configA = makeConfig(name: "A", host: "192.0.2.41")
        let configB = makeConfig(name: "B", host: "192.0.2.42")
        _ = connect(env, config: configA, isActive: true)
        let terminalB = connect(env, config: configB, isActive: false)
        let conversationID = env.store.activeConversationID
        env.store.setTargetServer(configB.id)

        #expect(await attachAndConfirm(env, config: configB, terminal: terminalB,
                                       conversationID: conversationID))
        send(env, text: "分析 B")

        let text = systemContents(env.streamer).first ?? ""
        #expect(text.contains("B"))
        #expect(text.contains("192.0.2.42"))
        #expect(env.controller.activeSSH?.configID == configA.id)
    }

    @Test("左侧活动标签切到非 SSH 页面：目标绑定仍可注入")
    func activeTabSwitchKeepsContext() async {
        let env = makeEnvironment()
        let config = makeConfig()
        let terminal = connect(env, config: config)
        let conversationID = env.store.activeConversationID
        env.store.setTargetServer(config.id)
        #expect(await attachAndConfirm(env, config: config, terminal: terminal,
                                       conversationID: conversationID))

        env.controller.setActiveSSH(runtimeSessionID: nil)
        #expect(env.controller.isInjectionReady(conversationID: conversationID))

        send(env, text: "依旧分析目标服务器")
        #expect(systemContents(env.streamer).count == 1)
    }

    // MARK: 4/5. 更换目标与解除

    @Test("更换目标服务器后旧上下文不能继续使用")
    func changeTargetInvalidatesContext() async {
        let env = makeEnvironment()
        let config = makeConfig()
        let terminal = connect(env, config: config)
        let conversationID = env.store.activeConversationID
        env.store.setTargetServer(config.id)
        #expect(await attachAndConfirm(env, config: config, terminal: terminal,
                                       conversationID: conversationID))
        #expect(env.coordinator.contextPayload(conversationID: conversationID) != nil)

        env.coordinator.changeTarget(conversationID: conversationID)

        #expect(env.coordinator.contextPayload(conversationID: conversationID) == nil)
        #expect(env.controller.binding(for: conversationID) == nil)
        send(env, text: "换目标后再问")
        #expect(systemContents(env.streamer).isEmpty)
    }

    @Test("解除上下文后不能继续使用旧数据")
    func detachInvalidatesContext() async {
        let env = makeEnvironment()
        let config = makeConfig()
        let terminal = connect(env, config: config)
        let conversationID = env.store.activeConversationID
        env.store.setTargetServer(config.id)
        #expect(await attachAndConfirm(env, config: config, terminal: terminal,
                                       conversationID: conversationID))

        env.coordinator.detach(conversationID: conversationID)

        #expect(env.coordinator.contextPayload(conversationID: conversationID) == nil)
        #expect(env.controller.isInjectionReady(conversationID: conversationID) == false)
    }

    // MARK: 6/7. 断开与重连

    @Test("SSH 断开后旧绑定失效，不能注入")
    func disconnectInvalidatesContext() async {
        let env = makeEnvironment()
        let config = makeConfig()
        let terminal = connect(env, config: config)
        let conversationID = env.store.activeConversationID
        env.store.setTargetServer(config.id)
        #expect(await attachAndConfirm(env, config: config, terminal: terminal,
                                       conversationID: conversationID))

        env.controller.connectionLost(runtimeSessionID: terminal.id)

        #expect(env.controller.state(for: conversationID) == .disconnected)
        #expect(env.coordinator.contextPayload(conversationID: conversationID) == nil)
    }

    @Test("SSH 重连后必须重新附加并再次确认")
    func reconnectRequiresReattachAndConfirm() async {
        let env = makeEnvironment()
        let config = makeConfig()
        let terminal = connect(env, config: config)
        let conversationID = env.store.activeConversationID
        env.store.setTargetServer(config.id)
        #expect(await attachAndConfirm(env, config: config, terminal: terminal,
                                       conversationID: conversationID))

        env.controller.connectionLost(runtimeSessionID: terminal.id)
        env.controller.connectionEstablished(runtimeSessionID: terminal.id,
                                             config: config,
                                             isActive: true)

        #expect(env.coordinator.contextPayload(conversationID: conversationID) == nil)

        #expect(await attachAndConfirm(env, config: config, terminal: terminal,
                                       conversationID: conversationID))
        #expect(env.coordinator.contextPayload(conversationID: conversationID) != nil,
                "重连后下一次发送会自动重新准备")
    }

    // MARK: 8/9. 身份冲突与低可信

    @Test("身份冲突时拒绝上下文注入")
    func identityConflictBlocksInjection() async {
        let env = makeEnvironment()
        let config = makeConfig()
        let terminal = connect(env, config: config)
        let conversationID = env.store.activeConversationID
        env.store.setTargetServer(config.id)
        #expect(await attachAndConfirm(env, config: config, terminal: terminal,
                                       conversationID: conversationID))

        _ = env.controller.verifyIdentity(
            conversationID: conversationID,
            current: ServerIdentitySignals(hostKeyFingerprint: "SHA256:CHANGED",
                                           hostKeyKeyType: "ssh-ed25519",
                                           machineIDHash: "machine-hash-a",
                                           hostname: "web-01",
                                           systemName: "Linux",
                                           kernelRelease: "6.8.0",
                                           bootTime: "2026-01-01 10:00:00")
        )

        #expect(env.controller.state(for: conversationID) == .identityConflict(.hostKeyChanged))
        #expect(env.coordinator.contextPayload(conversationID: conversationID) == nil)
    }

    @Test("低可信身份不会被自动信任，也不注入上下文")
    func lowConfidenceNeedsRiskConfirmation() async {
        let env = makeEnvironment(hostKey: nil, machineID: "")
        let config = makeConfig()
        let terminal = connect(env, config: config)
        let conversationID = env.store.activeConversationID
        env.store.setTargetServer(config.id)

        #expect(!(await attachAndConfirm(env, config: config, terminal: terminal,
                                         conversationID: conversationID)))
        #expect(env.coordinator.contextPayload(conversationID: conversationID) == nil)
        #expect(env.controller.binding(for: conversationID) == nil)
    }

    // MARK: 10. 自动准备前不注入

    @Test("尚未准备上下文时 Provider 请求不包含服务器上下文")
    func unconfirmedPreviewSendsNoContext() async {
        let env = makeEnvironment()
        let config = makeConfig()
        _ = connect(env, config: config)
        let conversationID = env.store.activeConversationID
        env.store.setTargetServer(config.id)

        #expect(env.coordinator.contextPayload(conversationID: conversationID) == nil)

        send(env, text: "还没准备")
        #expect(systemContents(env.streamer).isEmpty)
        #expect(env.streamer.latestStart != nil)
    }

    // MARK: 11/12. 对话隔离与切换

    @Test("两个对话分别选择不同服务器，不串数据")
    func conversationsDoNotShareContext() async {
        let env = makeEnvironment()
        let configA = makeConfig(name: "A", host: "192.0.2.51")
        let configB = makeConfig(name: "B", host: "192.0.2.52")
        let terminalA = connect(env, config: configA)
        let terminalB = connect(env, config: configB)

        let conversationA = env.store.activeConversationID
        env.store.setTargetServer(configA.id)
        #expect(await attachAndConfirm(env, config: configA, terminal: terminalA,
                                       conversationID: conversationA))

        env.store.newConversation()
        let conversationB = env.store.activeConversationID
        env.store.setTargetServer(configB.id)
        #expect(await attachAndConfirm(env, config: configB, terminal: terminalB,
                                       conversationID: conversationB))

        let payloadA = env.coordinator.contextPayload(conversationID: conversationA)
        let payloadB = env.coordinator.contextPayload(conversationID: conversationB)
        #expect(payloadA?.serverName == "A")
        #expect(payloadB?.serverName == "B")
        #expect(payloadA?.systemContent.contains("192.0.2.52") == false)
        #expect(payloadB?.systemContent.contains("192.0.2.51") == false)
    }

    @Test("切换对话后各自目标选择与授权仍独立")
    func switchingConversationKeepsOwnContext() async {
        let env = makeEnvironment()
        let configA = makeConfig(name: "A", host: "192.0.2.61")
        let configB = makeConfig(name: "B", host: "192.0.2.62")
        let terminalA = connect(env, config: configA)
        let terminalB = connect(env, config: configB)

        let conversationA = env.store.activeConversationID
        env.store.setTargetServer(configA.id)
        #expect(await attachAndConfirm(env, config: configA, terminal: terminalA,
                                       conversationID: conversationA))

        env.store.newConversation()
        let conversationB = env.store.activeConversationID
        env.store.setTargetServer(configB.id)
        #expect(await attachAndConfirm(env, config: configB, terminal: terminalB,
                                       conversationID: conversationB))

        env.store.selectConversation(conversationA)
        #expect(env.store.activeTargetConfigID == configA.id)
        #expect(env.coordinator.contextPayload(conversationID: conversationA) != nil)

        env.store.selectConversation(conversationB)
        #expect(env.store.activeTargetConfigID == configB.id)
        #expect(env.coordinator.contextPayload(conversationID: conversationB) != nil)
    }

    // MARK: 13. 发送前校验
    @Test("发送前上下文失效：丢弃服务器上下文并按无上下文发送")
    func invalidPayloadDropsContextBeforeSend() {
        let env = makeEnvironment()
        let config = makeConfig()
        env.store.setTargetServer(config.id)
        let conversationID = env.store.activeConversationID
        let provider = StubContextProvider()
        provider.payload = AIContextPayload(
            conversationID: conversationID,
            configID: config.id,
            serverName: config.displayName,
            contextEpoch: 1,
            ticket: ServerContextAssemblyTicket(
                conversationID: conversationID,
                configID: config.id,
                runtimeSessionID: UUID(),
                connectionInstanceID: UUID(),
                contextEpoch: 1
            ),
            systemContent: "[服务器只读上下文] 过期数据"
        )
        provider.valid = false
        env.store.contextProvider = provider

        send(env, text: "发送前的最后校验")

        #expect(systemContents(env.streamer).isEmpty)
        #expect(env.store.activeConversation?.messages.contains {
            $0.role == .system && $0.content.contains("上下文在发送前已失效")
        } == true)
    }

    @Test("切换 Provider / 模型后仍使用当前对话已确认的目标上下文")
    func providerSwitchKeepsTargetContext() async {
        let env = makeEnvironment()
        let config = makeConfig()
        let terminal = connect(env, config: config)
        let conversationID = env.store.activeConversationID
        env.store.setTargetServer(config.id)
        #expect(await attachAndConfirm(env, config: config, terminal: terminal,
                                       conversationID: conversationID))

        send(env, text: "第一问")
        let first = env.streamer.latestStart!
        #expect(first.messages.first?.role == .system)
        first.finish(nil)
        await waitUntil { !env.store.isGenerating }

        let other = AIProviderConfig(kind: .ollama, name: "Other", requiresAPIKey: false)
        let otherModel = AIModelConfig(providerID: other.id, modelID: "other-model")
        env.store.draft = "第二问"
        env.store.send(provider: other, model: otherModel)

        let second = env.streamer.latestStart!
        #expect(second.messages.first?.role == .system)
        #expect(second.messages.first?.content.contains("[服务器只读上下文]") == true)
        #expect(second.messages.first?.content.contains("web-01") == true)
    }

    // MARK: 14. 流式期间失效
    @Test("流式生成期间上下文失效：取消生成并标记 cancelled")
    func contextLossCancelsStreaming() async {
        let env = makeEnvironment()
        let config = makeConfig()
        let terminal = connect(env, config: config)
        let conversationID = env.store.activeConversationID
        env.store.setTargetServer(config.id)
        #expect(await attachAndConfirm(env, config: config, terminal: terminal,
                                       conversationID: conversationID))

        send(env, text: "开始流式分析")
        let start = env.streamer.latestStart!
        start.yield(.delta("部分内容"))
        await waitUntil { env.store.activeConversation?.messages.last?.content == "部分内容" }

        env.store.cancelGenerationForContextLoss(in: conversationID)

        let assistant = env.store.activeConversation?.messages.last { $0.role == .assistant }
        #expect(assistant?.state == .cancelled)
        #expect(assistant?.content == "部分内容")
        #expect(!env.store.isGenerating)
        #expect(env.store.activeConversation?.messages.contains {
            $0.role == .system && $0.content.contains("服务器上下文已失效")
        } == true)

        // 迟到的增量不得写入
        start.yield(.delta("迟到"))
        try? await Task.sleep(for: .milliseconds(30))
        #expect(env.store.activeConversation?.messages
            .first { $0.id == assistant?.id }?.content == "部分内容")
    }

    // MARK: 15. 重启语义

    @Test("重启后目标选择可恢复，但内存绑定必须重新建立")
    func restartKeepsSelectionButNotBinding() async {
        let env = makeEnvironment()
        let config = makeConfig()
        let terminal = connect(env, config: config)
        let conversationID = env.store.activeConversationID
        env.store.setTargetServer(config.id)
        #expect(await attachAndConfirm(env, config: config, terminal: terminal,
                                       conversationID: conversationID))
        #expect(env.coordinator.contextPayload(conversationID: conversationID) != nil)

        // 模拟重启：新控制器/协调器，没有内存绑定
        let restartedController = AIServerContextController()
        let monitor = MonitorManager(defaults: UserDefaults(suiteName: "ai-injection-\(UUID())")!)
        let coordinator = AIServerContextCoordinator(
            controller: restartedController,
            probe: AIReadOnlyProbe(
                transport: InjectionMockTransport { _ in AIProbeRawOutcome() },
                minimumInterval: 0
            ),
            monitor: monitor,
            knownFingerprint: { _ in "SHA256:REAL" }
        )

        #expect(env.store.activeTargetConfigID == config.id, "目标选择随对话保留")
        #expect(coordinator.contextPayload(conversationID: conversationID) == nil,
                "重启后绑定不恢复")
    }

    // MARK: 16. 无上下文普通对话

    @Test("没有上下文时普通 AI 对话正常工作")
    func generalConversationWorksWithoutContext() async {
        let env = makeEnvironment()
        send(env, text: "普通的通用问题")

        #expect(systemContents(env.streamer).isEmpty)
        let start = env.streamer.latestStart
        #expect(start?.messages.last?.role == .user)
        #expect(start?.messages.last?.content == "普通的通用问题")
    }

    @Test("注入文本始终包含来源、采集时间、年龄、过期状态与失败原因")
    func promptIncludesFreshnessMetadata() {
        let now = Date()
        let items: [AIContextPreviewItem] = [
            AIContextPreviewItem(id: "monitor.fast", title: "快档指标",
                                 value: "负载 1.00", source: .monitor,
                                 capturedAt: now.addingTimeInterval(-120), age: 120,
                                 isStale: true, isValid: false,
                                 reason: "已超过 AI 新鲜度阈值（5 秒）"),
            AIContextPreviewItem(id: "probe.identity", title: "主机身份",
                                 value: "web-01 · Linux", source: .independentProbe,
                                 capturedAt: nil, age: nil,
                                 isStale: true, isValid: false,
                                 reason: "连接超时"),
            AIContextPreviewItem(id: "probe.failedUnits", title: "失败服务（systemctl --failed）",
                                 value: "无法确认失败服务（permissionDenied）",
                                 source: .independentProbe,
                                 capturedAt: now.addingTimeInterval(-90), age: 90,
                                 isStale: true, isValid: false,
                                 reason: "权限不足，无法确认失败服务")
        ]
        let text = AIContextPromptBuilder.systemContent(
            serverName: "web-01",
            host: "192.0.2.10",
            username: "tester",
            port: 22,
            hostKeyFingerprint: "SHA256:REAL",
            items: items,
            generatedAt: now
        )
        #expect(text.contains("来源：Monitor"))
        #expect(text.contains("来源：independent_probe"))
        #expect(text.contains("采集："))
        #expect(text.contains("采集：未采集"))
        #expect(text.contains("年龄："))
        #expect(text.contains("新鲜度：已过期"))
        #expect(text.contains("状态：无效"))
        #expect(text.contains("已超过 AI 新鲜度阈值"))
        #expect(text.contains("权限不足，无法确认失败服务"))
        #expect(text.contains("连接超时"))
        #expect(text.contains("不得当作实时"))
    }

    // MARK: 18. 缺失与失败标注
    @Test("探针缺失/失败必须如实标注，不能显示为 0 或正常")
    func missingProbeDataIsLabeled() async {
        let env = makeEnvironment(hostKey: "SHA256:REAL",
                                  machineID: "",
                                  units: [])
        // 覆盖 failedUnits 为权限不足
        let controller = AIServerContextController()
        let monitor = MonitorManager(defaults: UserDefaults(suiteName: "ai-injection-\(UUID())")!)
        var raw = outcome(machineID: "")
        raw.outputs[.failedUnits] = failedUnitsOutput("Access denied", exit: 1)
        let outcomeValue = raw
        let transport = InjectionMockTransport { _ in outcomeValue }
        let coordinator = AIServerContextCoordinator(
            controller: controller,
            probe: AIReadOnlyProbe(transport: transport, minimumInterval: 0),
            monitor: monitor,
            knownFingerprint: { _ in "SHA256:REAL" }
        )
        let config = makeConfig()
        let terminal = TerminalSession(config: config,
                                       credentials: .password("pw"),
                                       hostKeyDecider: { _ in true },
                                       jumpPlan: .direct)
        controller.connectionEstablished(runtimeSessionID: terminal.id,
                                         config: config,
                                         isActive: true)
        let conversationID = UUID()
        env.store.contextProvider = coordinator

        let prepared = await coordinator.prepare(conversationID: conversationID,
                                                 target: config,
                                                 terminal: terminal)
        #expect(prepared.isReady)

        let payload = coordinator.contextPayload(conversationID: conversationID)
        let text = payload?.systemContent ?? ""
        #expect(text.contains("无可用监控数据"))
        #expect(text.contains("无法确认失败服务"))
        #expect(text.contains("不得当作"))
        #expect(!text.contains("0 个失败服务"))
        #expect(!text.contains("machine-abc"))
    }

    // MARK: 19. 自动目标解析的发送行为

    @Test("多台已连接且目标不明确：不发送，提示用户选择")
    func ambiguousTargetDoesNotSend() {
        let env = makeEnvironment()
        let configA = makeConfig(name: "A", host: "192.0.2.71")
        let configB = makeConfig(name: "B", host: "192.0.2.72")
        env.store.resolveTarget = { _ in
            .needsChoice([
                AIResolvedTarget(configID: configA.id, runtimeSessionID: UUID(),
                                 displayName: "A", source: .soleConnection),
                AIResolvedTarget(configID: configB.id, runtimeSessionID: UUID(),
                                 displayName: "B", source: .soleConnection)
            ])
        }

        send(env, text: "帮我检查磁盘")

        #expect(env.streamer.latestStart == nil, "目标不明确时不得发起请求")
        #expect(env.store.targetSelectionPrompt == env.store.activeConversationID)
        #expect(env.store.activeConversation?.messages.contains {
            $0.role == .system && $0.content.contains("请先明确")
        } == true)
        #expect(env.store.draft == "帮我检查磁盘", "提示选择时保留用户草稿")
    }

    @Test("唯一已连接服务器：发送前自动写入对话关联")
    func autoAdoptsSoleServer() {
        let env = makeEnvironment()
        let config = makeConfig(name: "only", host: "192.0.2.73")
        env.store.resolveTarget = { _ in
            .resolved(AIResolvedTarget(configID: config.id, runtimeSessionID: UUID(),
                                       displayName: "only", source: .soleConnection))
        }

        send(env, text: "分析负载")

        #expect(env.store.activeTargetConfigID == config.id)
        #expect(env.streamer.latestStart != nil, "普通对话仍应正常发送")
    }

    @Test("目标不可执行：提示原因，不静默降级为普通聊天")
    func unavailableTargetIsReported() {
        let env = makeEnvironment()
        env.store.resolveTarget = { _ in
            .conversationTargetUnavailable(reason: "目标服务器未连接，请先连接该 SSH 会话")
        }

        send(env, text: "分析负载")

        #expect(env.streamer.latestStart == nil)
        #expect(env.store.activeConversation?.messages.contains {
            $0.role == .system && $0.content.contains("未连接")
        } == true)
    }
}
