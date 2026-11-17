import Testing
import Foundation
import Citadel
import Crypto
import NIO
import NIOFoundationCompat
import NIOSSH
@testable import TermFlow

/// P5 远程补全端到端集成测试：
/// 本进程起 Citadel mock server（exec 代理到真实 /bin/zsh 执行），
/// TerminalSession 真实连接后验证 exec 代理 → 路径候选 → 命令存在性 → 断开清理 全链路。
///
/// 红线对照（任务书 §9.3）：
///   - 只读验证：所有远程命令仅 ls / ps / command -v（RealExec 真实执行，无 mock 伪造数据）；
///   - 断开即失效：remoteExecProxy 在 disconnect 后必须立即返回 nil。
@MainActor
struct RemoteIntegrationTests {

    // MARK: - Mock 服务端（真实 zsh 执行 exec）

    private final class RealExec: ExecDelegate {
        struct Context: ExecCommandContext {
            let process: Process
            func terminate() async throws { process.terminate() }
        }

        func start(command: String, outputHandler: ExecOutputHandler) async throws -> ExecCommandContext {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/zsh")
            process.arguments = ["-c", command]
            process.standardInput = outputHandler.stdinPipe
            process.standardOutput = outputHandler.stdoutPipe
            process.standardError = outputHandler.stderrPipe
            nonisolated(unsafe) let handler = outputHandler
            process.terminationHandler = { p in
                handler.succeed(exitCode: Int(p.terminationStatus))
            }
            try process.run()
            return Context(process: process)
        }

        func setEnvironmentValue(_ value: String, forKey key: String) async throws {}
    }

    /// 最小回显 shell（TerminalSession 需要 PTY shell 通道存活，exec 才可用）
    private struct EchoShell: ShellDelegate {
        func startShell(
            inbound: AsyncStream<ShellClientEvent>,
            outbound: ShellOutboundWriter,
            context: SSHShellContext
        ) async throws {
            outbound.write("READY\r\n")
            for await _ in inbound {}
        }
    }

    private final class MockAuth: NIOSSHServerUserAuthenticationDelegate, Sendable {
        let username: String
        let password: String
        init(username: String, password: String) {
            self.username = username
            self.password = password
        }
        var supportedAuthenticationMethods: NIOSSHAvailableUserAuthenticationMethods { [.password] }
        func requestReceived(
            request: NIOSSHUserAuthenticationRequest,
            responsePromise: EventLoopPromise<NIOSSHUserAuthenticationOutcome>
        ) {
            if case .password(.init(password: password)) = request.request, request.username == username {
                responsePromise.succeed(.success)
            } else {
                responsePromise.succeed(.failure)
            }
        }
    }

    // MARK: - 辅助

    private func waitUntil(
        timeout: TimeInterval = 8,
        _ condition: @MainActor () -> Bool
    ) async -> Bool {
        let start = Date()
        while Date().timeIntervalSince(start) < timeout {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(30))
        }
        return condition()
    }

    private func startServer() async throws -> (SSHServer, Int) {
        let hostKey = Curve25519.Signing.PrivateKey()
        let port = 26000 + Int.random(in: 0...1500)  // 避开 SSH(22000+)/Monitor(28000+) 端口段
        let server = try await SSHServer.host(
            host: "127.0.0.1",
            port: port,
            hostKeys: [NIOSSHPrivateKey(ed25519Key: hostKey)],
            authenticationDelegate: MockAuth(username: "completer", password: "p")
        )
        server.enableShell(withDelegate: EchoShell())
        server.enableExec(withDelegate: RealExec())
        return (server, port)
    }

    private func makeSession(port: Int) -> TerminalSession {
        var config = SessionConfig()
        config.host = "127.0.0.1"
        config.port = port
        config.username = "completer"
        config.auth = .password
        return TerminalSession(config: config, credentials: .password("p"), hostKeyDecider: { _ in true })
    }

    // MARK: - 用例

    @Test("连接后 exec 代理可执行只读命令；断开后立即失效")
    func execProxyLifecycle() async throws {
        let (server, port) = try await startServer()
        defer {
            nonisolated(unsafe) let s = server
            Task { try? await s.close() }
        }
        let session = makeSession(port: port)
        session.start()
        let connected = await waitUntil { session.phase == .connected }
        #expect(connected, "应连上 mock 服务器，实际: \(session.phase)")

        // exec 代理：只读命令真实执行（zsh -c 'echo'）
        let output = await session.remoteExecProxy("echo hello-xt")
        #expect(output?.contains("hello-xt") == true, "exec 应返回命令输出，实际: \(output ?? "nil")")

        // 断开：代理句柄同步清空，再调用立即 nil（不悬挂）
        session.disconnect()
        let afterClose = await session.remoteExecProxy("echo should-fail")
        #expect(afterClose == nil, "断开后 exec 代理必须立即失效，实际: \(afterClose ?? "nil")")
    }

    @Test("路径补全端到端：cd <dir>/ 列出远程目录真实内容")
    func pathCompletionEndToEnd() async throws {
        let (server, port) = try await startServer()
        defer {
            nonisolated(unsafe) let s = server
            Task { try? await s.close() }
        }
        // 固定测试目录（真实文件系统，zsh 真实 ls——不 mock 数据）
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("xt-p5-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try "content".write(to: dir.appendingPathComponent("alpha.txt"), atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("beta"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let session = makeSession(port: port)
        session.start()
        let connected = await waitUntil { session.phase == .connected }
        #expect(connected, "应连上 mock 服务器，实际: \(session.phase)")

        let provider = RemoteCompletionProvider(exec: session.remoteExecProxy)

        // cd <dir>/ 场景（任务书 §4.2）：尾斜杠列出全部，目录带尾 /
        let listed = await provider.paths(token: dir.path + "/", workingDirectory: nil)
        let names = listed?.map(\.displayName) ?? []
        #expect(names.contains("alpha.txt") && names.contains("beta/"),
                "应列出真实文件与目录（目录带尾 /），实际: \(names)")
        let alpha = listed?.first { $0.displayName == "alpha.txt" }
        #expect(alpha?.insertText == dir.path + "/alpha.txt", "填入文本应为完整路径")
        #expect(alpha?.summary == "文件")
        let beta = listed?.first { $0.displayName == "beta/" }
        #expect(beta?.insertText == dir.path + "/beta/", "目录填入带尾 /（可直接继续输入）")

        // 前缀收敛：dir/al → 只剩 alpha.txt
        let filtered = await provider.paths(token: dir.path + "/al", workingDirectory: nil)
        #expect(filtered?.map(\.displayName) == ["alpha.txt"])

        session.disconnect()
    }

    @Test("命令存在性验证：command -v 批量探测，未存在的被过滤")
    func commandExistenceEndToEnd() async throws {
        let (server, port) = try await startServer()
        defer {
            nonisolated(unsafe) let s = server
            Task { try? await s.close() }
        }
        let session = makeSession(port: port)
        session.start()
        let connected = await waitUntil { session.phase == .connected }
        #expect(connected, "应连上 mock 服务器，实际: \(session.phase)")

        let provider = RemoteCompletionProvider(exec: session.remoteExecProxy)
        let found = await provider.validateCommands(["ls", "cat", "definitely_not_xt_2026"])
        #expect(found?.contains("ls") == true, "ls 一定存在")
        #expect(found?.contains("definitely_not_xt_2026") != true, "不存在的命令不应在集合中")

        session.disconnect()
    }
}
