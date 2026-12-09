import Foundation
import Testing
import NIOCore
import Darwin
@testable import TermFlow

// MARK: - TF-OPS-WORKBENCH-01-POSTDELIVERY-01
// 交付后安全加固的回归测试：ProxyCommand 参数边界、子进程回收、密钥目录权限、隧道创建去重。

// MARK: - 测试辅助

private final class ByteSink: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [UInt8] = []

    func append(_ buffer: ByteBuffer) {
        let bytes = Array(buffer.readableBytesView)
        lock.lock()
        storage.append(contentsOf: bytes)
        lock.unlock()
    }

    var text: String {
        lock.lock()
        defer { lock.unlock() }
        return String(decoding: storage, as: UTF8.self)
    }
}

private final class CloseSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false

    func fire() {
        lock.lock()
        fired = true
        lock.unlock()
    }

    var isFired: Bool {
        lock.lock()
        defer { lock.unlock() }
        return fired
    }

    func wait(timeout: TimeInterval = 5) async -> Bool {
        await TestWait.until(timeout: timeout) { [weak self] in
            self?.isFired == true
        }
    }
}

private enum TestWait {
    static func until(timeout: TimeInterval = 5,
                      _ condition: @escaping @Sendable () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(30))
        }
        return condition()
    }
}

// MARK: - ProxyCommand

@Suite("代理安全")
struct WorkbenchProxySecurityTests {

    @Test func 特殊主机名只作为单个参数传递且不注入() async throws {
        let marker = FileManager.default.temporaryDirectory
            .appendingPathComponent("tf-proxy-injection-\(UUID().uuidString)")
        let host = "a'; touch \(marker.path); echo '"
        let sink = ByteSink()
        let signal = CloseSignal()
        let peer = try await SSHProxyTunnel.openPeer(
            route: .command("printf '%s' %h"),
            targetHost: host,
            targetPort: 22,
            timeout: .seconds(5),
            onData: { sink.append($0) },
            onClose: { signal.fire() }
        )
        _ = await signal.wait(timeout: 5)
        peer.close()

        #expect(sink.text == host, "主机名应原样成为一个 shell 参数")
        #expect(!FileManager.default.fileExists(atPath: marker.path), "不得执行主机名中的额外命令")
    }

    @Test func 主机名中的百分号不会被二次替换() async throws {
        let sink = ByteSink()
        let signal = CloseSignal()
        let host = "host%p.example"
        let peer = try await SSHProxyTunnel.openPeer(
            route: .command("printf '%s' %h"),
            targetHost: host,
            targetPort: 2222,
            timeout: .seconds(5),
            onData: { sink.append($0) },
            onClose: { signal.fire() }
        )
        _ = await signal.wait(timeout: 5)
        peer.close()

        #expect(sink.text == host, "%h 替换结果不能被再次当作模板处理")
    }

    @Test func 端口边界值以十进制整数传递() async throws {
        for port in [1, 65535] {
            let sink = ByteSink()
            let signal = CloseSignal()
            let peer = try await SSHProxyTunnel.openPeer(
                route: .command("printf '%s' %p"),
                targetHost: "127.0.0.1",
                targetPort: port,
                timeout: .seconds(5),
                onData: { sink.append($0) },
                onClose: { signal.fire() }
            )
            _ = await signal.wait(timeout: 5)
            peer.close()
            #expect(sink.text == String(port))
        }
    }

    @Test func 非法目标地址在启动进程前被拒绝() async {
        var caught: SSHProxyError?
        do {
            _ = try await SSHProxyTunnel.openPeer(
                route: .command("printf 'ok'"),
                targetHost: "evil\r\nX-Injected: 1",
                targetPort: 22,
                timeout: .seconds(2),
                onData: { _ in },
                onClose: {}
            )
        } catch let error as SSHProxyError {
            caught = error
        } catch {
            Issue.record("应为 SSHProxyError，实际为 \(error)")
        }
        #expect(caught != nil, "含 CR/LF 的目标主机必须在启动进程前被拒绝")
    }

    @Test func 代理命令立即退出会触发关闭回调() async throws {
        let signal = CloseSignal()
        let peer = try await SSHProxyTunnel.openPeer(
            route: .command("exit 7"),
            targetHost: "127.0.0.1",
            targetPort: 22,
            timeout: .seconds(5),
            onData: { _ in },
            onClose: { signal.fire() }
        )
        let closed = await signal.wait(timeout: 5)
        peer.close()
        #expect(closed, "ProxyCommand 退出后必须通知桥接层关闭连接")
    }

    @Test func 关闭代理命令会终止子进程() async throws {
        let pidFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("tf-proxy-pid-\(UUID().uuidString)")
        let sink = ByteSink()
        let signal = CloseSignal()
        let command = "echo $$ > '\(pidFile.path)'; exec sleep 30"
        let peer = try await SSHProxyTunnel.openPeer(
            route: .command(command),
            targetHost: "127.0.0.1",
            targetPort: 22,
            timeout: .seconds(5),
            onData: { sink.append($0) },
            onClose: { signal.fire() }
        )

        let appeared = await TestWait.until { FileManager.default.fileExists(atPath: pidFile.path) }
        let pidText = (try? String(contentsOf: pidFile, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let pid = pidText.flatMap { pid_t($0) }
        #expect(appeared && pid != nil, "ProxyCommand 应启动并写出 PID")

        peer.close()
        if let pid {
            let terminated = await TestWait.until(timeout: 5) {
                kill(pid, 0) != 0
            }
            #expect(terminated, "关闭代理桥后子进程应被回收")
        }
        try? FileManager.default.removeItem(at: pidFile)
    }
}

// MARK: - 密钥受管目录

@Suite("受管密钥安全")
struct ManagedSSHKeySecurityTests {

    @Test func 首次导入自动创建0700目录与0600文件() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("tf-keydir-\(UUID().uuidString)", isDirectory: true)
        let directory = root.appendingPathComponent("Keys", isDirectory: true)
        let source = root.appendingPathComponent("id_test")
        defer { try? FileManager.default.removeItem(at: root) }

        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("-----BEGIN OPENSSH PRIVATE KEY-----\n".utf8).write(to: source)

        let target = try ManagedSSHKeyStore.importFile(from: source,
                                                       keyID: UUID(),
                                                       in: directory)

        let dirPermissions = try FileManager.default
            .attributesOfItem(atPath: directory.path)[.posixPermissions] as? NSNumber
        let filePermissions = try FileManager.default
            .attributesOfItem(atPath: target.path)[.posixPermissions] as? NSNumber
        #expect(dirPermissions?.intValue == 0o700)
        #expect(filePermissions?.intValue == 0o600)
    }
}

// MARK: - 隧道运行实例去重

@Suite("转发生命周期")
@MainActor
struct TunnelLifecycleSecurityTests {

    @Test func 并发启动同一会话只创建一个运行实例() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("tf-tunnel-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let dbPath = directory.appendingPathComponent("test.sqlite").path
        let db = try AppDatabase.openDatabase(at: dbPath)
        let repository = WorkbenchRepository(db: db)
        let manager = TunnelManager(repository: repository)

        var config = SessionConfig()
        config.host = "192.0.2.1"
        config.username = "t"
        let rule = OpsForwardRule(name: "并发测试", kind: .local, sessionID: config.id,
                                  localHost: "127.0.0.1", localPort: 45678,
                                  remoteHost: "127.0.0.1", remotePort: 80)
        try manager.save(rule)
        manager.configProvider = { _ in config }

        var createdCount = 0
        manager.makeSession = { _, _ in
            createdCount += 1
            try? await Task.sleep(for: .milliseconds(200))
            return nil
        }

        async let first: Void = manager.start(rule)
        async let second: Void = manager.start(rule)
        _ = await (first, second)

        #expect(createdCount == 1, "同一会话的并发启动不得创建两条 SSH 连接")
    }
}
