import Foundation
import Crypto
import Citadel
import NIOSSH
@testable import TermFlow

// MARK: - TF-FMTS 测试夹具
//
// 起一个真实 SFTP-over-SSH 本地服务端（走完整 Citadel 协议栈），
// 提供远端目录、本地目录、已连接会话与可观测的读写延迟。

/// 真机 shell exec 代理：在测试机上执行 `/bin/sh -c <command>`。
///
/// 智能上传的远端阶段（解压/校验/合并）必须在**真实 shell** 上验证，
/// 用桩会掩盖引号、路径、权限这些最容易出错的地方。
final class RealShellExec: ExecDelegate {
    struct Context: ExecCommandContext {
        let process: Process
        func terminate() async throws { process.terminate() }
    }

    func start(command: String, outputHandler: ExecOutputHandler) async throws -> ExecCommandContext {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", command]
        process.standardInput = outputHandler.stdinPipe
        process.standardOutput = outputHandler.stdoutPipe
        process.standardError = outputHandler.stderrPipe
        nonisolated(unsafe) let handler = outputHandler
        process.terminationHandler = { finished in
            handler.succeed(exitCode: Int(finished.terminationStatus))
        }
        try process.run()
        return Context(process: process)
    }

    func setEnvironmentValue(_ value: String, forKey key: String) async throws {}
}

@MainActor
struct TransferHarness {

    let remoteRoot: URL
    let localRoot: URL
    let server: SSHServer
    let port: Int
    let username: String
    let session: SFTPSession
    let delegate: FileSystemSFTPDelegate

    static func make(readDelay: Duration = .zero,
                     writeDelay: Duration = .zero,
                     listDelay: Duration = .zero,
                     username: String = "tester",
                     faults: SFTPFaults = SFTPFaults(),
                     enableExec: Bool = true) async throws -> TransferHarness {
        let fm = FileManager.default
        let remoteRoot = fm.temporaryDirectory
            .appendingPathComponent("tf-remote-\(UUID().uuidString)", isDirectory: true)
        let localRoot = fm.temporaryDirectory
            .appendingPathComponent("tf-local-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: remoteRoot, withIntermediateDirectories: true)
        try fm.createDirectory(at: localRoot, withIntermediateDirectories: true)

        let delegate = FileSystemSFTPDelegate(root: remoteRoot,
                                              readDelay: readDelay,
                                              writeDelay: writeDelay,
                                              listDelay: listDelay,
                                              faults: faults)

        let hostKey = Curve25519.Signing.PrivateKey()
        // 并行跑套件时不能用随机端口（会撞车 → bind EADDRINUSE），
        // 改为让内核分配空闲端口，并对极小概率的抢占做重试。
        var server: SSHServer?
        var chosenPort = 0
        var lastError: Error?
        for _ in 0..<8 {
            let candidate = try reserveEphemeralPort()
            do {
                server = try await SSHServer.host(
                    host: "127.0.0.1",
                    port: candidate,
                    hostKeys: [NIOSSHPrivateKey(ed25519Key: hostKey)],
                    authenticationDelegate: MockAuth(username: username, password: "s3cret")
                )
                chosenPort = candidate
                lastError = nil
                break
            } catch {
                lastError = error
                continue
            }
        }
        guard let server else {
            throw HarnessError.serverUnavailable(lastError.map { "\($0)" } ?? "unknown")
        }
        let port = chosenPort
        server.enableSFTP(withDelegate: delegate)
        // 文件夹智能上传要在「远端」执行 tar/find/mv，所以测试服务端必须支持 exec。
        // 需要模拟「远端没有 shell 能力」时传 enableExec: false。
        if enableExec {
            server.enableExec(withDelegate: RealShellExec())
        }

        var config = SessionConfig()
        config.host = "127.0.0.1"
        config.port = port
        config.username = username
        let session = SFTPSession(config: config,
                                  credentials: .password("s3cret"),
                                  hostKeyDecider: { _ in true })
        session.connect()

        let deadline = Date().addingTimeInterval(10)
        while session.phase != .connected, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(30))
        }
        guard session.phase == .connected else { throw HarnessError.notConnected }

        return TransferHarness(remoteRoot: remoteRoot,
                               localRoot: localRoot,
                               server: server,
                               port: port,
                               username: username,
                               session: session,
                               delegate: delegate)
    }

    /// 另开一条到同一服务端的新会话（模拟「断线后重连」/「应用重启后再连」）
    func newSession() async throws -> SFTPSession {
        var config = SessionConfig()
        config.host = "127.0.0.1"
        config.port = port
        config.username = username
        let session = SFTPSession(config: config,
                                  credentials: .password("s3cret"),
                                  hostKeyDecider: { _ in true })
        session.connect()
        let deadline = Date().addingTimeInterval(10)
        while session.phase != .connected, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(30))
        }
        guard session.phase == .connected else { throw HarnessError.notConnected }
        return session
    }

    /// 用**同一份配置**重新连接（configID 不变 → 连接代号前进）。
    /// 对应真实场景：窗口/侧栏断开后重新建立到同一台服务器的会话。
    func reconnect() async throws -> SFTPSession {
        let session = SFTPSession(config: self.session.config,
                                  credentials: .password("s3cret"),
                                  hostKeyDecider: { _ in true })
        session.connect()
        let deadline = Date().addingTimeInterval(10)
        while session.phase != .connected, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(30))
        }
        guard session.phase == .connected else { throw HarnessError.notConnected }
        return session
    }

    func remotePath(_ relative: String) -> String {
        remoteRoot.appendingPathComponent(relative).path
    }

    /// 故障注入入口（D-2 失败路径）
    var faults: SFTPFaults { delegate.faults }

    func localURL(_ relative: String) -> URL {
        localRoot.appendingPathComponent(relative)
    }

    func shutdown() async {
        session.disconnect()
        nonisolated(unsafe) let s = server
        try? await s.close()
        try? FileManager.default.removeItem(at: remoteRoot)
        try? FileManager.default.removeItem(at: localRoot)
    }

    enum HarnessError: Error {
        case notConnected
        case serverUnavailable(String)
        case noEphemeralPort
    }

    /// 让内核分配一个当前空闲的本地端口（bind 0 → getsockname → 关闭）。
    /// 并行测试下比固定/随机端口更不容易撞车；被抢占时由调用方重试。
    private static func reserveEphemeralPort() throws -> Int {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw HarnessError.noEphemeralPort }
        defer { close(fd) }

        var reuse: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")

        let bound = withUnsafePointer(to: &addr) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0 else { throw HarnessError.noEphemeralPort }

        var result = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &result) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &length)
            }
        }
        guard named == 0 else { throw HarnessError.noEphemeralPort }
        return Int(UInt16(bigEndian: result.sin_port))
    }
}

// MARK: - 等待辅助

@MainActor
enum TransferWait {

    static func until(timeout: TimeInterval = 20,
                      _ condition: @MainActor () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return condition()
    }

    static func state(_ manager: TransferManager,
                      _ id: UUID,
                      timeout: TimeInterval = 20,
                      is terminal: (TransferJob.State) -> Bool) async -> TransferJob.State? {
        _ = await until(timeout: timeout) {
            guard let job = manager.job(id) else { return false }
            return terminal(job.state)
        }
        return manager.job(id)?.state
    }
}

// MARK: - 内容工具

enum TransferFixtures {

    /// 生成确定性可校验内容（不同字节分布，避免「全 A」掩盖偏移错误）
    static func payload(bytes: Int, seed: UInt8 = 7) -> Data {
        var data = Data(capacity: bytes)
        var value = UInt32(seed)
        while data.count < bytes {
            value = value &* 1_664_525 &+ 1_013_904_223
            data.append(UInt8(truncatingIfNeeded: value >> 16))
        }
        return data
    }

    static func sha256(_ url: URL) -> String? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func write(_ data: Data, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try data.write(to: url)
    }
}
