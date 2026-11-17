import Testing
import Foundation
import Citadel
import Crypto
import NIO
import NIOFoundationCompat
import NIOSSH
@testable import TermFlow

/// Mock 认证委托（SSH/SFTP 集成测试共用）
final class MockAuth: NIOSSHServerUserAuthenticationDelegate, Sendable {
    let username: String
    let password: String
    /// 开启后同时接受公钥认证（NIOSSH 已在委托前完成客户端签名验证，接受即放行真实持钥者）
    let acceptAnyPublicKey: Bool

    init(username: String, password: String, acceptAnyPublicKey: Bool = false) {
        self.username = username
        self.password = password
        self.acceptAnyPublicKey = acceptAnyPublicKey
    }

    var supportedAuthenticationMethods: NIOSSHAvailableUserAuthenticationMethods {
        acceptAnyPublicKey ? [.password, .publicKey] : .password
    }

    func requestReceived(
        request: NIOSSHUserAuthenticationRequest,
        responsePromise: EventLoopPromise<NIOSSHUserAuthenticationOutcome>
    ) {
        if case .password(.init(password: password)) = request.request, request.username == username {
            responsePromise.succeed(.success)
        } else if acceptAnyPublicKey, case .publicKey = request.request {
            responsePromise.succeed(.success)
        } else {
            responsePromise.succeed(.failure)
        }
    }
}

/// 端到端集成测试：本进程内起 Citadel mock SSH server，
/// 用 TermFlow 的 TerminalSession 真实连接，验证 认证 → PTY → 输出 → 回显 全链路。
@MainActor
struct SSHIntegrationTests {

    // MARK: - Mock 服务端

    private struct MockShell: ShellDelegate {
        func startShell(
            inbound: AsyncStream<ShellClientEvent>,
            outbound: ShellOutboundWriter,
            context: SSHShellContext
        ) async throws {
            // 连接就绪先发 banner
            outbound.write("MOCK-SHELL-READY\r\n")
            // 之后把收到的 stdin 原样回显
            for await event in inbound {
                if case .stdin(let buffer) = event {
                    let text = String(buffer: buffer)
                    outbound.write("ECHO[\(text)]")
                }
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

    /// 起一个 mock server，返回 (server, port)
    private func startServer(username: String, password: String, acceptAnyPublicKey: Bool = false) async throws -> (SSHServer, Int) {
        let hostKey = Curve25519.Signing.PrivateKey()
        let port = 22000 + Int.random(in: 0...3000)
        let server = try await SSHServer.host(
            host: "127.0.0.1",
            port: port,
            hostKeys: [NIOSSHPrivateKey(ed25519Key: hostKey)],
            authenticationDelegate: MockAuth(username: username, password: password, acceptAnyPublicKey: acceptAnyPublicKey)
        )
        server.enableShell(withDelegate: MockShell())
        return (server, port)
    }

    // MARK: - 密钥认证（真实 ssh-keygen 密钥端到端）

    /// 生成真实 ssh-keygen 密钥并返回其文件路径（ECDSA/ed25519）
    private func generateKeyFile(type: String, bits: Int?) throws -> String {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("xt-sshkey-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let keyPath = dir.appendingPathComponent("id_\(type)_\(bits ?? 0)").path
        var args = ["-t", type]
        if let bits { args += ["-b", String(bits)] }
        args += ["-N", "", "-f", keyPath, "-q"]
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-keygen")
        proc.arguments = args
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try proc.run()
        proc.waitUntilExit()
        #expect(proc.terminationStatus == 0)
        return keyPath
    }

    @Test func ECDSAP256密钥认证连接与回显() async throws {
        let keyPath = try generateKeyFile(type: "ecdsa", bits: 256)
        let (server, port) = try await startServer(username: "tester", password: "-", acceptAnyPublicKey: true)

        var config = SessionConfig()
        config.host = "127.0.0.1"
        config.port = port
        config.username = "tester"
        config.auth = .key
        config.keyPath = keyPath

        let session = TerminalSession(config: config, credentials: .keyFile(keyPath, passphrase: nil), hostKeyDecider: { _ in true })
        var collected = ""
        session.attachOutputSink(token: UUID()) { bytes in
            collected += String(decoding: bytes, as: UTF8.self)
        }
        session.start()

        let gotBanner = await waitUntil { collected.contains("MOCK-SHELL-READY") }
        #expect(gotBanner, "ECDSA P256 认证应成功，已收集: \(collected)")

        session.send(Array("ec".utf8))
        let gotEcho = await waitUntil { collected.contains("ECHO[ec]") }
        #expect(gotEcho, "ECDSA 连接应可交互，已收集: \(collected)")

        session.disconnect()
        nonisolated(unsafe) let unsafeServer = server
        try? await unsafeServer.close()
    }

    @Test func ECDSAP384与P521密钥认证连接() async throws {
        for bits in [384, 521] {
            let keyPath = try generateKeyFile(type: "ecdsa", bits: bits)
            let (server, port) = try await startServer(username: "tester", password: "-", acceptAnyPublicKey: true)

            var config = SessionConfig()
            config.host = "127.0.0.1"
            config.port = port
            config.username = "tester"
            config.auth = .key
            config.keyPath = keyPath

            let session = TerminalSession(config: config, credentials: .keyFile(keyPath, passphrase: nil), hostKeyDecider: { _ in true })
            var collected = ""
            session.attachOutputSink(token: UUID()) { bytes in
                collected += String(decoding: bytes, as: UTF8.self)
            }
            session.start()

            let gotBanner = await waitUntil { collected.contains("MOCK-SHELL-READY") }
            #expect(gotBanner, "ECDSA \(bits) 认证应成功，已收集: \(collected)")

            session.disconnect()
            nonisolated(unsafe) let unsafeServer = server
            try? await unsafeServer.close()
        }
    }

    // MARK: - 测试用例

    @Test func 密码认证连接PTY交互与回显() async throws {
        let (server, port) = try await startServer(username: "tester", password: "s3cret")

        var config = SessionConfig()
        config.host = "127.0.0.1"
        config.port = port
        config.username = "tester"

        let session = TerminalSession(config: config, credentials: .password("s3cret"), hostKeyDecider: { _ in true })
        var collected = ""
        session.attachOutputSink(token: UUID()) { bytes in
            collected += String(decoding: bytes, as: UTF8.self)
        }
        session.start()

        // 等连接就绪 banner
        let gotBanner = await waitUntil { collected.contains("MOCK-SHELL-READY") }
        #expect(gotBanner, "未收到 mock shell banner，已收集: \(collected)")

        // 发送输入，等回显
        session.send(Array("ping".utf8))
        let gotEcho = await waitUntil { collected.contains("ECHO[ping]") }
        #expect(gotEcho, "未收到回显，已收集: \(collected)")

        session.disconnect()
        nonisolated(unsafe) let unsafeServer = server
        try? await unsafeServer.close()
    }

    @Test func 错误密码认证失败不自动重连() async throws {
        let (server, port) = try await startServer(username: "tester", password: "correct")

        var config = SessionConfig()
        config.host = "127.0.0.1"
        config.port = port
        config.username = "tester"

        let session = TerminalSession(config: config, credentials: .password("wrong"), hostKeyDecider: { _ in true })
        session.start()

        let failed = await waitUntil(timeout: 12) {
            if case .failed = session.phase { return true }
            return false
        }
        #expect(failed, "错误密码应在有限时间内进入 failed，实际 phase: \(session.phase)")

        // failed 后不再重连
        try? await Task.sleep(for: .milliseconds(500))
        if case .failed = session.phase { } else {
            Issue.record("failed 后不应继续重连，实际 phase: \(session.phase)")
        }
        session.disconnect()
        nonisolated(unsafe) let unsafeServer = server
        try? await unsafeServer.close()
    }

    @Test func 用户主动断开后会话关闭() async throws {
        let (server, port) = try await startServer(username: "u", password: "p")

        var config = SessionConfig()
        config.host = "127.0.0.1"
        config.port = port
        config.username = "u"

        let session = TerminalSession(config: config, credentials: .password("p"), hostKeyDecider: { _ in true })
        session.start()

        let connected = await waitUntil {
            session.phase == .connected
        }
        #expect(connected, "应能进入 connected，实际: \(session.phase)")

        session.disconnect()
        #expect(session.phase == .closed)
        nonisolated(unsafe) let unsafeServer = server
        try? await unsafeServer.close()
    }

    @Test func 视图挂载前输出缓存不丟失() async throws {
        // 复现真实时序：连接先于终端视图挂载（不先 attach sink），
        // head 输出必须被缓存，attach 时一次性 flush
        let (server, port) = try await startServer(username: "u", password: "p")

        var config = SessionConfig()
        config.host = "127.0.0.1"
        config.port = port
        config.username = "u"

        let session = TerminalSession(config: config, credentials: .password("p"), hostKeyDecider: { _ in true })
        session.start()

        // 等连接建立且 banner 已产生（未挂载 sink，输出应进 backlog）
        let connected = await waitUntil { session.phase == .connected }
        #expect(connected)
        try? await Task.sleep(for: .milliseconds(300))  // 给 banner 时间到达

        var collected = ""
        session.attachOutputSink(token: UUID()) { bytes in
            collected += String(decoding: bytes, as: UTF8.self)
        }

        // attach 后应立即看到缓存的 banner（修复前这里会丢失 → 黑屏）
        #expect(collected.contains("MOCK-SHELL-READY"), "挂载后未收到缓存的 head 输出，实际: \(collected)")

        session.disconnect()
        nonisolated(unsafe) let unsafeServer = server
        try? await unsafeServer.close()
    }

    // MARK: - 主机密钥 TOFU 集成

    /// 记录挑战载荷（@Sendable 闭包内安全收集）
    private final class ChallengeRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [HostKeyChallenge] = []
        func append(_ c: HostKeyChallenge) {
            lock.lock(); items.append(c); lock.unlock()
        }
        var all: [HostKeyChallenge] {
            lock.lock(); defer { lock.unlock() }
            return items
        }
    }

    @Test func 主机密钥首次信任连接成功且载荷规范() async throws {
        let (server, port) = try await startServer(username: "tester", password: "s3cret")

        var config = SessionConfig()
        config.host = "127.0.0.1"
        config.port = port
        config.username = "tester"

        let recorder = ChallengeRecorder()
        let session = TerminalSession(config: config, credentials: .password("s3cret"), hostKeyDecider: { challenge in
            recorder.append(challenge)
            return true
        })
        session.start()

        let connected = await waitUntil { session.phase == .connected }
        #expect(connected, "信任决策 true 应放行连接，实际: \(session.phase)")

        // 载荷规范：ed25519 wire blob、指纹与 SHA256(blob) 一致（与 ssh-keygen -lf 同口径）
        let challenges = recorder.all
        #expect(challenges.count == 1)
        if let c = challenges.first {
            #expect(c.keyType == "ssh-ed25519")
            #expect(Data(c.blob.prefix(4)) == Data([0, 0, 0, 11]))  // 长度前缀 11
            #expect(String(decoding: c.blob.dropFirst(4).prefix(11), as: UTF8.self) == "ssh-ed25519")
            let expectFP = Data(SHA256.hash(data: c.blob)).base64EncodedString()
                .replacingOccurrences(of: "=", with: "")
            #expect(c.fingerprint == "SHA256:\(expectFP)")
            #expect(!c.fingerprint.contains("="))
        }

        session.disconnect()
        nonisolated(unsafe) let unsafeServer = server
        try? await unsafeServer.close()
    }

    @Test func 主机密钥拒绝时连接失败不重连() async throws {
        let (server, port) = try await startServer(username: "tester", password: "s3cret")

        var config = SessionConfig()
        config.host = "127.0.0.1"
        config.port = port
        config.username = "tester"

        let session = TerminalSession(config: config, credentials: .password("s3cret"), hostKeyDecider: { _ in false })
        session.start()

        let failed = await waitUntil(timeout: 12) {
            if case .failed(let message) = session.phase { return message.contains("主机密钥") }
            return false
        }
        #expect(failed, "拒绝主机密钥应连接失败并给出明确错误，实际: \(session.phase)")

        // 拒绝后不应重连
        try? await Task.sleep(for: .milliseconds(500))
        if case .failed = session.phase { } else {
            Issue.record("主机密钥拒绝后不应重连，实际 phase: \(session.phase)")
        }
        session.disconnect()
        nonisolated(unsafe) let unsafeServer = server
        try? await unsafeServer.close()
    }
}
