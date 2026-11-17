import Testing
import Foundation
import Citadel
import Crypto
import NIO
import NIOFoundationCompat
import NIOSSH
@testable import TermFlow

/// Phase 0 验证：服务器监控经 SSH exec 通道采集的可行性
@MainActor
struct MonitorChannelTests {

    /// 执行真实系统命令的 exec 代理（验证采集通道，非 mock 数据）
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

    @Test func SSH执行通道可采集系统信息() async throws {
        let hostKey = Curve25519.Signing.PrivateKey()
        let port = 25000 + Int.random(in: 0...2000)
        let server = try await SSHServer.host(
            host: "127.0.0.1",
            port: port,
            hostKeys: [NIOSSHPrivateKey(ed25519Key: hostKey)],
            authenticationDelegate: MockAuth(username: "monitor", password: "p")
        )
        server.enableExec(withDelegate: RealExec())

        var config = SessionConfig()
        config.host = "127.0.0.1"
        config.port = port
        config.username = "monitor"

        let auth = try AuthFactory.make(config: config, credentials: .password("p"))
        let client = try await SSHClient.connect(
            host: "127.0.0.1", port: port,
            authenticationMethod: auth,
            hostKeyValidator: .acceptAnything(),
            reconnect: .never
        )

        // 采集 uptime（macOS 主机上的真实输出）
        let uptime = try await client.executeCommand("uptime")
        let uptimeText = String(buffer: uptime)
        #expect(!uptimeText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "uptime 采集为空")
        print("采集样例 uptime: \(uptimeText)")

        // 采集进程列表（监控 Process 指标的通道验证）
        let ps = try await client.executeCommand("ps -A -o pid,comm | head -5")
        let psText = String(buffer: ps)
        #expect(psText.contains("PID"), "ps 采集异常: \(psText)")

        nonisolated(unsafe) let unsafeClient = client
        try? await unsafeClient.close()
        nonisolated(unsafe) let s = server
        try? await s.close()
    }
}
