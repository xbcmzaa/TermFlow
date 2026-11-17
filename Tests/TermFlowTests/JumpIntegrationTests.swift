import Testing
import Foundation
import Citadel
import Crypto
import NIO
import NIOSSH
@testable import TermFlow

/// 跳板端到端集成测试：双 mock SSH 服务器（bastion + target）
/// 验证 TermFlow 跳板全链路：直连 bastion → bastion direct-tcpip 转发 → jump 二级握手 → 目标 PTY 交互
/// 以及跳板失败（认证失败 / 配置无效）的报错与不重试语义
@MainActor
struct JumpIntegrationTests {

    // MARK: - 辅助

    private struct MockShell: ShellDelegate {
        func startShell(
            inbound: AsyncStream<ShellClientEvent>,
            outbound: ShellOutboundWriter,
            context: SSHShellContext
        ) async throws {
            outbound.write("MOCK-SHELL-READY\r\n")
            for await event in inbound {
                if case .stdin(let buffer) = event {
                    let text = String(buffer: buffer)
                    outbound.write("ECHO[\(text)]")
                }
            }
        }
    }

    private func waitUntil(
        timeout: TimeInterval = 10,
        _ condition: @MainActor () -> Bool
    ) async -> Bool {
        let start = Date()
        while Date().timeIntervalSince(start) < timeout {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(30))
        }
        return condition()
    }

    /// 起跳板服务器：密码认证 + direct-tcpip 转发（自研回程修复版委托）
    private func startBastionServer(username: String, password: String) async throws -> (SSHServer, Int) {
        let hostKey = Curve25519.Signing.PrivateKey()
        let port = 24800 + Int.random(in: 0...90)
        let server = try await SSHServer.host(
            host: "127.0.0.1",
            port: port,
            hostKeys: [NIOSSHPrivateKey(ed25519Key: hostKey)],
            authenticationDelegate: MockAuth(username: username, password: password)
        )
        // Citadel 自带 DirectTCPIPForwardingDelegate 有回程缺陷，用测试共用自研委托
        server.enableDirectTCPIP(withDelegate: RelayDirectTCPIPDelegate())
        return (server, port)
    }

    /// 起目标服务器：密码认证 + shell（banner + 回显）
    private func startTargetServer(username: String, password: String) async throws -> (SSHServer, Int) {
        let hostKey = Curve25519.Signing.PrivateKey()
        let port = 24900 + Int.random(in: 0...90)
        let server = try await SSHServer.host(
            host: "127.0.0.1",
            port: port,
            hostKeys: [NIOSSHPrivateKey(ed25519Key: hostKey)],
            authenticationDelegate: MockAuth(username: username, password: password)
        )
        server.enableShell(withDelegate: MockShell())
        return (server, port)
    }

    private func makeHop(host: String, port: Int, username: String, password: String) -> SSHHop {
        var config = SessionConfig()
        config.host = host
        config.port = port
        config.username = username
        config.name = "hop-\(port)"
        return SSHHop(config: config, credentials: .password(password), hostKeyDecider: { _ in true })
    }

    // MARK: - 测试用例

    @Test func 经跳板连接目标并可交互() async throws {
        let (bastionServer, bastionPort) = try await startBastionServer(username: "jump", password: "bpw")
        let (targetServer, targetPort) = try await startTargetServer(username: "tester", password: "tpw")

        var config = SessionConfig()
        config.host = "127.0.0.1"
        config.port = targetPort
        config.username = "tester"
        config.name = "经跳板目标"

        let bastionHop = makeHop(host: "127.0.0.1", port: bastionPort, username: "jump", password: "bpw")
        let session = TerminalSession(
            config: config,
            credentials: .password("tpw"),
            hostKeyDecider: { _ in true },
            jumpPlan: .via([bastionHop])
        )
        var collected = ""
        session.attachOutputSink(token: UUID()) { bytes in
            collected += String(decoding: bytes, as: UTF8.self)
        }
        session.start()

        let gotBanner = await waitUntil { collected.contains("MOCK-SHELL-READY") }
        #expect(gotBanner, "经跳板连接目标应成功并收到 banner，已收集: \(collected)")

        session.send(Array("hi".utf8))
        let gotEcho = await waitUntil { collected.contains("ECHO[hi]") }
        #expect(gotEcho, "经跳板的目标会话应可交互，已收集: \(collected)")

        session.disconnect()
        nonisolated(unsafe) let unsafeBastion = bastionServer
        nonisolated(unsafe) let unsafeTarget = targetServer
        try? await unsafeBastion.close()
        try? await unsafeTarget.close()
    }

    @Test func 跳板认证失败报明确错误且不重试() async throws {
        // 跳板密码错误：应报"跳板连接失败"，而不是无限重连或误报目标问题
        let (bastionServer, bastionPort) = try await startBastionServer(username: "jump", password: "right")
        let (targetServer, targetPort) = try await startTargetServer(username: "tester", password: "tpw")

        var config = SessionConfig()
        config.host = "127.0.0.1"
        config.port = targetPort
        config.username = "tester"

        let badBastionHop = makeHop(host: "127.0.0.1", port: bastionPort, username: "jump", password: "WRONG")
        let session = TerminalSession(
            config: config,
            credentials: .password("tpw"),
            hostKeyDecider: { _ in true },
            jumpPlan: .via([badBastionHop])
        )
        session.start()

        let failed = await waitUntil(timeout: 15) {
            if case .failed(let message) = session.phase { return message.contains("跳板") }
            return false
        }
        #expect(failed, "跳板认证失败应进入 failed 且指明跳板，实际: \(session.phase)")
        // 认证失败不重试：10 秒内不得出现 reconnecting
        let wrongRetry = await waitUntil(timeout: 10) {
            if case .reconnecting = session.phase { return true }
            return false
        }
        #expect(!wrongRetry, "跳板认证失败不得重试")

        nonisolated(unsafe) let unsafeBastion = bastionServer
        nonisolated(unsafe) let unsafeTarget = targetServer
        try? await unsafeBastion.close()
        try? await unsafeTarget.close()
    }

    @Test func 拓扑无效直接报配置错误() async throws {
        let (targetServer, targetPort) = try await startTargetServer(username: "tester", password: "tpw")

        var config = SessionConfig()
        config.host = "127.0.0.1"
        config.port = targetPort
        config.username = "tester"

        let session = TerminalSession(
            config: config,
            credentials: .password("tpw"),
            hostKeyDecider: { _ in true },
            jumpPlan: .broken("跳板链成环，或引用的跳板会话已被删除")
        )
        session.start()

        let failed = await waitUntil {
            if case .failed(let message) = session.phase { return message.contains("跳板配置无效") }
            return false
        }
        #expect(failed, "broken 计划应报跳板配置无效，实际: \(session.phase)")

        nonisolated(unsafe) let unsafeTarget = targetServer
        try? await unsafeTarget.close()
    }

    @Test func 跳板缺凭据预检报可操作错误() async throws {
        let (targetServer, targetPort) = try await startTargetServer(username: "tester", password: "tpw")

        var config = SessionConfig()
        config.host = "127.0.0.1"
        config.port = targetPort
        config.username = "tester"

        var bastionConfig = SessionConfig()
        bastionConfig.host = "127.0.0.1"
        bastionConfig.port = 1 // 不可达也无所谓：预检应先于连接报缺凭据
        bastionConfig.username = "jump"
        bastionConfig.name = "无凭据跳板"
        let emptyBastionHop = SSHHop(config: bastionConfig, credentials: .password(""), hostKeyDecider: { _ in true })

        let session = TerminalSession(
            config: config,
            credentials: .password("tpw"),
            hostKeyDecider: { _ in true },
            jumpPlan: .via([emptyBastionHop])
        )
        session.start()

        let failed = await waitUntil {
            if case .failed(let message) = session.phase {
                return message.contains("跳板「无凭据跳板」缺少凭据")
            }
            return false
        }
        #expect(failed, "空密码跳板应被预检拦截，实际: \(session.phase)")

        nonisolated(unsafe) let unsafeTarget = targetServer
        try? await unsafeTarget.close()
    }
}
