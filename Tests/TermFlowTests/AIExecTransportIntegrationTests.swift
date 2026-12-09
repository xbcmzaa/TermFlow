import Testing
import Foundation
import NIOCore
@testable import TermFlow

// MARK: - Phase 10：AI 执行通道真实 SSH 集成测试
//
// 用真实 SSH 协议（MockSSHServer，exec 代理本机 /bin/zsh）验证：
// 正常执行 / 非零退出码 / stdout-stderr 分离 / 超时 / 断连 / 大输出截断 / 取消 /
// 多工具循环 + 结果回灌。不是字符串层面的 mock。

// MARK: 本地 SSH 测试服务器

/// 以子进程方式启动 Sources/MockSSHServer（127.0.0.1，test/test，exec → /bin/zsh -c）
final class MockSSHTestServer {
    let port: Int
    private let process: Process

    private init(port: Int, process: Process) {
        self.port = port
        self.process = process
    }

    /// MockSSHServer 已构建时才运行（swift test 不会自动构建该可执行产物）。
    static var isAvailable: Bool { binaryPath() != nil }

    /// 找不到已构建的 MockSSHServer 时返回 nil（调用方 skip）
    static func start() -> MockSSHTestServer? {
        guard let binary = binaryPath() else { return nil }
        for _ in 0..<5 {
            let port = Int.random(in: 23_100...23_900)
            if isListening(port: port) { continue }
            let process = Process()
            process.executableURL = binary
            var env = ProcessInfo.processInfo.environment
            env["MOCK_SSH_PORT"] = "\(port)"
            process.environment = env
            process.standardOutput = Pipe()
            process.standardError = Pipe()
            do { try process.run() } catch { return nil }
            // 最多等 8s 起来
            let deadline = Date().addingTimeInterval(8)
            while Date() < deadline {
                if process.isRunning == false { break }
                if isListening(port: port) {
                    return MockSSHTestServer(port: port, process: process)
                }
                usleep(80_000)
            }
            if process.isRunning { process.terminate() }
        }
        return nil
    }

    func stop() {
        if process.isRunning { process.terminate() }
    }

    // MARK: 私有

    private static func binaryPath() -> URL? {
        // #filePath = <root>/Tests/TermFlowTests/<file>.swift
        var root = URL(fileURLWithPath: #filePath)
        root.deleteLastPathComponent()   // 文件名
        root.deleteLastPathComponent()   // TermFlowTests
        root.deleteLastPathComponent()   // Tests
        let candidates = [
            root.appendingPathComponent(".build/debug/MockSSHServer"),
            root.appendingPathComponent(".build/arm64-apple-macosx/debug/MockSSHServer"),
        ]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    private static func isListening(port: Int) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = UInt16(port).bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        var r = timeval(tv_sec: 0, tv_usec: 200_000)
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &r, socklen_t(MemoryLayout<timeval>.size))
        let result = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        return result == 0
    }
}

// MARK: 构造参数

private func makeTarget(port: Int) -> AIExecutionTarget {
    var config = SessionConfig()
    config.name = "Mock SSH"
    config.host = "127.0.0.1"
    config.port = port
    config.username = "test"
    config.auth = .password
    config.proto = .ssh
    config.connectTimeoutSeconds = 5
    return AIExecutionTarget(
        configID: config.id,
        runtimeSessionID: UUID(),
        connectionInstanceID: UUID(),
        displayName: config.displayName,
        config: config,
        credentials: .password("test"),
        hostKeyDecider: { _ in true },
        jumpPlan: .direct
    )
}

private func makeRequest(_ target: AIExecutionTarget,
                         _ command: String,
                         timeout: TimeInterval = 15,
                         stdoutLimit: Int = 32 * 1024,
                         stderrLimit: Int = 32 * 1024) -> AIExecRequest {
    AIExecRequest(target: target, command: command, timeout: timeout,
                  stdoutLimit: stdoutLimit, stderrLimit: stderrLimit)
}

// MARK: 测试

@Suite("AI 执行通道 · 真实 SSH 链路", .serialized,
       .enabled(if: MockSSHTestServer.isAvailable))
struct AIExecTransportIntegrationTests {

    @Test("正常执行：stdout / stderr 分离 + 退出码 0")
    func executesWithSeparatedStreams() async throws {
        guard let server = MockSSHTestServer.start() else {
            Issue.record("MockSSHServer 未构建（先执行 swift build），跳过真实 SSH 集成测试")
            return
        }
        defer { server.stop() }
        let target = makeTarget(port: server.port)

        let result = try await SSHExecTransport()
            .execute(makeRequest(target, "echo hello-out; echo hello-err >&2; exit 0"))

        #expect(result.exitCode == 0)
        #expect(result.isSuccess)
        #expect(result.stdout.contains("hello-out"))
        #expect(result.stdout.contains("hello-err") == false, "stderr 不得混入 stdout")
        #expect(result.stderr.contains("hello-err"))
    }

    @Test("非零退出码如实回传")
    func propagatesNonZeroExitCode() async throws {
        guard let server = MockSSHTestServer.start() else {
            Issue.record("MockSSHServer 未构建，跳过")
            return
        }
        defer { server.stop() }
        let target = makeTarget(port: server.port)

        let result = try await SSHExecTransport()
            .execute(makeRequest(target, "echo boom >&2; exit 7"))

        #expect(result.exitCode == 7)
        #expect(result.isSuccess == false)
        #expect(result.stderr.contains("boom"))
    }

    @Test("大输出按上限截断，不拖垮通道")
    func truncatesLargeOutput() async throws {
        guard let server = MockSSHTestServer.start() else {
            Issue.record("MockSSHServer 未构建，跳过")
            return
        }
        defer { server.stop() }
        let target = makeTarget(port: server.port)

        let result = try await SSHExecTransport()
            .execute(makeRequest(target, "yes A | head -c 200000", stdoutLimit: 4 * 1024))

        #expect(result.stdoutTruncated)
        #expect(result.stdout.utf8.count <= 4 * 1024 + 256)
    }

    @Test("超时：抛出 commandTimeout，并标记远端可能仍在运行")
    func timesOutAndMarksRemoteUnknown() async throws {
        guard let server = MockSSHTestServer.start() else {
            Issue.record("MockSSHServer 未构建，跳过")
            return
        }
        defer { server.stop() }
        let target = makeTarget(port: server.port)

        do {
            _ = try await SSHExecTransport()
                .execute(makeRequest(target, "sleep 10", timeout: 1.2))
            Issue.record("超时场景不应成功返回")
        } catch let error as AIExecutionError {
            #expect(error == .commandTimeout)
            #expect(error.remoteMayStillRun, "超时后远端进程状态必须标记为未知")
        }
    }

    @Test("任务取消：抛出 cancelled 而不是成功")
    func cancellationPropagates() async throws {
        guard let server = MockSSHTestServer.start() else {
            Issue.record("MockSSHServer 未构建，跳过")
            return
        }
        defer { server.stop() }
        let target = makeTarget(port: server.port)

        let task = Task {
            try await SSHExecTransport().execute(makeRequest(target, "sleep 8", timeout: 30))
        }
        try await Task.sleep(for: .milliseconds(400))
        task.cancel()
        do {
            _ = try await task.value
            Issue.record("取消后不应成功返回")
        } catch let error as AIExecutionError {
            #expect(error == .cancelled)
            #expect(error.remoteMayStillRun)
        }
    }

    @Test("SSH 断开：连接失败与通道中断不会被当成成功")
    func disconnectIsNotReportedAsSuccess() async throws {
        guard let server = MockSSHTestServer.start() else {
            Issue.record("MockSSHServer 未构建，跳过")
            return
        }
        let target = makeTarget(port: server.port)
        server.stop()
        try await Task.sleep(for: .milliseconds(600))

        do {
            _ = try await SSHExecTransport()
                .execute(makeRequest(target, "echo should-not-run", timeout: 5))
            Issue.record("服务器已停止，执行不应成功")
        } catch let error as AIExecutionError {
            #expect(error == .connectionFailed || error == .channelInterrupted
                    || error == .commandTimeout || error == .outputIncomplete)
            if error == .connectionFailed {
                #expect(error.remoteMayStillRun == false, "连接阶段失败 → 远端确定未执行")
            }
        }
    }

    @MainActor
    @Test("多工具循环：真实 SSH 执行结果回灌给模型")
    func loopFeedsRealSSHResultBackToModel() async throws {
        guard let server = MockSSHTestServer.start() else {
            Issue.record("MockSSHServer 未构建，跳过")
            return
        }
        defer { server.stop() }
        let target = makeTarget(port: server.port)

        let providerMock = MockToolTurnProvider(turns: [
            AIToolTurn(text: nil,
                       toolCalls: [
                           AIToolCall(id: "c1", name: "get_system_info", argumentsJSON: "{}"),
                           AIToolCall(id: "c2", name: "get_process_list", argumentsJSON: "{}")
                       ],
                       finishReason: "tool_calls"),
            AIToolTurn(text: "已完成采集。", toolCalls: [], finishReason: "stop")
        ])
        let coordinator = AIOpsCoordinator(transport: SSHExecTransport(),
                                           approvals: AIApprovalManager(waitTimeout: 5),
                                           providerService: providerMock)
        let conversationID = UUID()
        let binding = AIExecutionBindingSnapshot(
            conversationID: conversationID,
            targetConfigID: target.configID,
            runtimeSessionID: target.runtimeSessionID,
            connectionInstanceID: target.connectionInstanceID,
            serverName: target.displayName,
            host: target.config.host
        )
        coordinator.prepareExecution = { id in
            id == conversationID
                ? .ready(targets: [AIExecutionResolution(target: target,
                                                          binding: binding,
                                                          identityConfidence: .strong)],
                         contextPayload: nil,
                         multiServer: false)
                : .blocked(reason: "无目标")
        }

        let provider = AIProviderConfig(kind: .openAI, baseURL: "https://example.invalid",
                                        requiresAPIKey: false)
        let model = AIModelConfig(providerID: provider.id, modelID: "mock")
        let stream = coordinator.run(conversationID: conversationID,
                                     provider: provider,
                                     model: model,
                                     userText: "看看系统状态",
                                     history: [],
                                     mode: .readOnly,
                                     contextPayload: nil)

        var text = ""
        for try await event in stream {
            if case .delta(let delta) = event { text += delta }
        }

        #expect(text == "已完成采集。")
        let task = try #require(coordinator.activeTask(conversationID: conversationID))
        #expect(task.steps.count == 2, "两个工具都必须真实执行")
        let outputs = task.steps.map(\.stdout).joined()
        #expect(outputs.isEmpty == false, "步骤必须记录真实远端输出")
        // 结果回灌：最后一条发给模型的消息里包含 tool 角色与不可信数据包装
        let lastMessages = try #require(providerMock.messagesSeen.last)
        #expect(lastMessages.contains { $0.role == .tool })
        #expect(lastMessages.first { $0.role == .tool }?.content?.contains("不可信数据") == true)
    }
}
