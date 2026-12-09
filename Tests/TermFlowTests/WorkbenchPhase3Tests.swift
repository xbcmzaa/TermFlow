import Foundation
import Testing
import NIO
@testable import TermFlow

// MARK: - Phase 3：代理配置与本地代理桥

@MainActor
struct WorkbenchPhase3Tests {

    // MARK: 夹具

    private struct Fixture {
        let dir: URL
        let dbPath: String
        let keysDir: URL
        let defaults: UserDefaults
        let defaultsSuite: String
    }

    private func makeFixture() throws -> Fixture {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("xt-proxy-\(UUID().uuidString)", isDirectory: true)
        let keysDir = dir.appendingPathComponent("Keys", isDirectory: true)
        try FileManager.default.createDirectory(at: keysDir, withIntermediateDirectories: true)
        let suite = "xt.proxy.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        return Fixture(dir: dir,
                       dbPath: dir.appendingPathComponent("test.sqlite").path,
                       keysDir: keysDir,
                       defaults: defaults,
                       defaultsSuite: suite)
    }

    private func teardown(_ f: Fixture) {
        try? FileManager.default.removeItem(at: f.dir)
        f.defaults.removePersistentDomain(forName: f.defaultsSuite)
        for suffix in ["-wal", "-shm"] {
            try? FileManager.default.removeItem(atPath: f.dbPath + suffix)
        }
    }

    private func makeStore(_ f: Fixture) throws -> (WorkbenchKeyStore, WorkbenchRepository, SessionStore) {
        let db = try AppDatabase.openDatabase(at: f.dbPath)
        let repository = WorkbenchRepository(db: db)
        let vault = SecretVault(defaults: f.defaults,
                                keychainService: f.defaultsSuite,
                                masterKeyFileURL: f.dir.appendingPathComponent("master.key"))
        let store = WorkbenchKeyStore(repository: repository, vault: vault, keyDirectory: f.keysDir)
        return (store, repository, SessionStore(database: db))
    }

    // MARK: 配置与引用保护

    @Test func 代理配置保存与引用删除保护() throws {
        let f = try makeFixture()
        defer { teardown(f) }
        let (store, repository, sessions) = try makeStore(f)

        let credential = try store.saveCredential(name: "代理密码",
                                                  kind: .proxyPassword,
                                                  username: "proxy-user",
                                                  secret: "proxy-pass")
        let profile = try store.saveProxyProfile(OpsProxyProfile(
            name: "公司 SOCKS5",
            kind: .socks5,
            host: "127.0.0.1",
            port: 1080,
            username: "",
            credentialID: credential.id
        ))
        #expect(store.proxyProfiles.count == 1)
        #expect(store.proxyPassword(id: profile.id) == "proxy-pass")

        var config = SessionConfig()
        config.host = "192.0.2.50"
        config.proxyMode = .profile
        config.proxyProfileID = profile.id
        sessions.upsert(config)
        #expect(try repository.sessionsReferencing(proxyProfileID: profile.id).count == 1)

        #expect(throws: WorkbenchKeychainError.self) {
            try store.deleteProxyProfile(id: profile.id)
        }
        try store.deleteProxyProfile(id: profile.id, force: true)
        #expect(try repository.proxyProfile(id: profile.id) == nil)
        #expect(store.proxyProfiles.isEmpty)
    }

    @Test func 代理配置校验避免静默直连() async throws {
        let f = try makeFixture()
        defer { teardown(f) }
        let (store, _, _) = try makeStore(f)

        let missingHost = OpsProxyProfile(name: "坏代理", kind: .socks5, host: "", port: 1080)
        #expect(!missingHost.validationIssues().isEmpty)

        let missingCommand = OpsProxyProfile(name: "坏命令", kind: .command, command: "ssh -W")
        #expect(!missingCommand.validationIssues().isEmpty)

        let validCommand = OpsProxyProfile(name: "命令", kind: .command, command: "nc %h %p")
        #expect(validCommand.validationIssues().isEmpty)

        let broken = SSHProxyRoute.broken("引用的代理配置不存在")
        do {
            _ = try await LocalProxyBridge.start(route: broken,
                                                 targetHost: "example.com",
                                                 targetPort: 22)
            Issue.record("broken 路由必须明确失败，不能启动代理桥")
        } catch let error as SSHProxyError {
            if case .invalidRoute = error {} else {
                Issue.record("期望 invalidRoute，实际 \(error)")
            }
        }
        // 仅用于消除未使用告警：store 已创建
        #expect(store.proxyProfiles.isEmpty)
    }

    // MARK: 真实代理握手与转发

    @Test func SOCKS5无认证代理转发真实字节() async throws {
        let proxy = try await startTestServer { channel in
            channel.pipeline.addHandler(MockSOCKS5Handler(requiresAuth: false,
                                                          expectedUser: nil,
                                                          expectedPassword: nil))
        }
        defer { proxy.channel.close(promise: nil) }

        let bridge = try await LocalProxyBridge.start(
            route: .socks5(SSHProxyEndpoint(host: "127.0.0.1", port: proxy.port,
                                            username: nil, password: nil)),
            targetHost: "10.0.0.9", targetPort: 22)
        defer { bridge.stop() }

        let payload = Array("SSH-2.0-TermFlowProxyTest\r\n".utf8)
        let echoed = try await roundTrip(through: bridge.localPort, payload: payload,
                                         expectedCount: payload.count)
        #expect(echoed == payload)
    }

    @Test func SOCKS5用户名密码认证代理转发真实字节() async throws {
        let proxy = try await startTestServer { channel in
            channel.pipeline.addHandler(MockSOCKS5Handler(requiresAuth: true,
                                                          expectedUser: "alice",
                                                          expectedPassword: "s3cret"))
        }
        defer { proxy.channel.close(promise: nil) }

        let bridge = try await LocalProxyBridge.start(
            route: .socks5(SSHProxyEndpoint(host: "127.0.0.1", port: proxy.port,
                                            username: "alice", password: "s3cret")),
            targetHost: "example.internal", targetPort: 22)
        defer { bridge.stop() }

        let payload = Array("authenticated-bytes".utf8)
        let echoed = try await roundTrip(through: bridge.localPort, payload: payload,
                                         expectedCount: payload.count)
        #expect(echoed == payload)
    }

    @Test func HTTP_CONNECT带Basic认证代理转发真实字节() async throws {
        let expected = "Basic " + Data("bob:http-pass".utf8).base64EncodedString()
        let proxy = try await startTestServer { channel in
            channel.pipeline.addHandler(MockHTTPProxyHandler(expectedAuthorization: expected))
        }
        defer { proxy.channel.close(promise: nil) }

        let bridge = try await LocalProxyBridge.start(
            route: .http(SSHProxyEndpoint(host: "127.0.0.1", port: proxy.port,
                                          username: "bob", password: "http-pass")),
            targetHost: "example.internal", targetPort: 22)
        defer { bridge.stop() }

        let payload = Array("HTTP-CONNECT-PAYLOAD".utf8)
        let echoed = try await roundTrip(through: bridge.localPort, payload: payload,
                                         expectedCount: payload.count)
        #expect(echoed == payload)
    }

    @Test func ProxyCommand进程桥接真实执行() async throws {
        // /bin/cat 回显 stdin：验证 ProxyCommand 的进程 stdin/stdout 双向桥接。
        let bridge = try await LocalProxyBridge.start(
            route: .command("/bin/cat"),
            targetHost: "unused.internal", targetPort: 22)
        defer { bridge.stop() }

        let payload = Array("proxy-command-echo".utf8)
        let echoed = try await roundTrip(through: bridge.localPort, payload: payload,
                                         expectedCount: payload.count)
        #expect(echoed == payload)
    }

    // MARK: 测试工具

    private struct TestServer {
        let channel: Channel
        let port: Int
    }

    private func startTestServer(
        _ initializer: @escaping @Sendable (Channel) -> EventLoopFuture<Void>
    ) async throws -> TestServer {
        let channel = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .serverChannelOption(ChannelOptions.socket(SocketOptionLevel(SOL_SOCKET), SO_REUSEADDR), value: 1)
            .childChannelInitializer(initializer)
            .bind(host: "127.0.0.1", port: 0).get()
        let port = try #require(channel.localAddress?.port)
        return TestServer(channel: channel, port: port)
    }

    private func roundTrip(through localPort: Int, payload: [UInt8],
                           expectedCount: Int) async throws -> [UInt8] {
        let collector = ByteCollector()
        let channel = try await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .channelInitializer { channel in
                channel.pipeline.addHandler(collector)
            }
            .connect(host: "127.0.0.1", port: localPort).get()
        defer { channel.close(promise: nil) }
        try await channel.writeAndFlush(ByteBuffer(bytes: payload)).get()

        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            let bytes = collector.snapshot
            if bytes.count >= expectedCount { return bytes }
            try await Task.sleep(for: .milliseconds(20))
        }
        return collector.snapshot
    }
}

// MARK: - 收集器

private final class ByteCollector: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer

    private let lock = NSLock()
    private var bytes: [UInt8] = []

    var snapshot: [UInt8] {
        lock.lock()
        defer { lock.unlock() }
        return bytes
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let buffer = unwrapInboundIn(data)
        lock.lock()
        bytes.append(contentsOf: buffer.readableBytesView)
        lock.unlock()
    }
}

// MARK: - 模拟 SOCKS5 服务端（握手后回显）

private final class MockSOCKS5Handler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer

    private enum State {
        case greeting
        case auth
        case connect
        case relay
    }

    private let requiresAuth: Bool
    private let expectedUser: String?
    private let expectedPassword: String?
    private var state: State = .greeting
    private var buffer = ByteBuffer()

    init(requiresAuth: Bool, expectedUser: String?, expectedPassword: String?) {
        self.requiresAuth = requiresAuth
        self.expectedUser = expectedUser
        self.expectedPassword = expectedPassword
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var incoming = unwrapInboundIn(data)
        buffer.writeBuffer(&incoming)
        process(context: context)
    }

    private func process(context: ChannelHandlerContext) {
        switch state {
        case .greeting:
            guard buffer.readableBytes >= 2,
                  let count = buffer.getInteger(at: buffer.readerIndex + 1, as: UInt8.self),
                  buffer.readableBytes >= 2 + Int(count) else { return }
            var methods: [UInt8] = []
            for offset in 0..<Int(count) {
                if let method = buffer.getInteger(at: buffer.readerIndex + 2 + offset, as: UInt8.self) {
                    methods.append(method)
                }
            }
            buffer.moveReaderIndex(forwardBy: 2 + Int(count))
            if requiresAuth {
                guard methods.contains(0x02) else {
                    write([0x05, 0xFF], context: context)
                    state = .relay
                    return
                }
                write([0x05, 0x02], context: context)
                state = .auth
            } else {
                write([0x05, 0x00], context: context)
                state = .connect
            }

        case .auth:
            guard buffer.readableBytes >= 2,
                  let userLength = buffer.getInteger(at: buffer.readerIndex + 1, as: UInt8.self),
                  buffer.readableBytes >= 2 + Int(userLength) + 1 else { return }
            guard let passLength = buffer.getInteger(at: buffer.readerIndex + 2 + Int(userLength),
                                                     as: UInt8.self),
                  buffer.readableBytes >= 2 + Int(userLength) + 1 + Int(passLength) else { return }
            let userStart = buffer.readerIndex + 2
            let user = buffer.getString(at: userStart, length: Int(userLength)) ?? ""
            let passStart = userStart + Int(userLength) + 1
            let password = buffer.getString(at: passStart, length: Int(passLength)) ?? ""
            buffer.moveReaderIndex(forwardBy: 2 + Int(userLength) + 1 + Int(passLength))
            let ok = user == expectedUser && password == expectedPassword
            write([0x01, ok ? 0x00 : 0x01], context: context)
            if ok {
                state = .connect
            } else {
                context.close(promise: nil)
            }

        case .connect:
            guard buffer.readableBytes >= 4,
                  let addressType = buffer.getInteger(at: buffer.readerIndex + 3, as: UInt8.self) else { return }
            let addressLength: Int
            switch addressType {
            case 0x01: addressLength = 4
            case 0x04: addressLength = 16
            case 0x03:
                addressLength = Int(buffer.getInteger(at: buffer.readerIndex + 4, as: UInt8.self) ?? 0) + 1
            default:
                context.close(promise: nil)
                return
            }
            let total = 4 + addressLength + 2
            guard buffer.readableBytes >= total else { return }
            buffer.moveReaderIndex(forwardBy: total)
            write([0x05, 0x00, 0x00, 0x01, 0, 0, 0, 0, 0, 0], context: context)
            state = .relay
            relayBuffered(context: context)

        case .relay:
            relayBuffered(context: context)
        }
    }

    private func relayBuffered(context: ChannelHandlerContext) {
        guard buffer.readableBytes > 0 else { return }
        let copy = buffer
        buffer.moveReaderIndex(to: buffer.writerIndex)
        context.writeAndFlush(NIOAny(copy), promise: nil)
    }

    private func write(_ bytes: [UInt8], context: ChannelHandlerContext) {
        context.writeAndFlush(NIOAny(ByteBuffer(bytes: bytes)), promise: nil)
    }
}

// MARK: - 模拟 HTTP CONNECT 代理（握手后回显）

private final class MockHTTPProxyHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer

    private let expectedAuthorization: String
    private var relayMode = false
    private var buffer = ByteBuffer()

    init(expectedAuthorization: String) {
        self.expectedAuthorization = expectedAuthorization
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var incoming = unwrapInboundIn(data)
        if relayMode {
            context.writeAndFlush(NIOAny(incoming), promise: nil)
            return
        }
        buffer.writeBuffer(&incoming)
        guard let end = Self.headerEnd(in: buffer) else { return }
        let header = String(decoding: Array(buffer.readableBytesView.prefix(end)), as: UTF8.self)
        let leftover = Array(buffer.readableBytesView.dropFirst(end))
        buffer.moveReaderIndex(to: buffer.writerIndex)

        let authorized = header.contains("Authorization: \(expectedAuthorization)")
        guard header.hasPrefix("CONNECT "), authorized else {
            context.writeAndFlush(
                NIOAny(ByteBuffer(string: "HTTP/1.1 407 Proxy Authentication Required\r\n\r\n")),
                promise: nil)
            context.close(promise: nil)
            return
        }
        context.writeAndFlush(
            NIOAny(ByteBuffer(string: "HTTP/1.1 200 Connection Established\r\n\r\n")),
            promise: nil)
        relayMode = true
        if !leftover.isEmpty {
            context.writeAndFlush(NIOAny(ByteBuffer(bytes: leftover)), promise: nil)
        }
    }

    private static func headerEnd(in buffer: ByteBuffer) -> Int? {
        let bytes = Array(buffer.readableBytesView)
        guard bytes.count >= 4 else { return nil }
        var index = 0
        while index + 3 < bytes.count {
            if bytes[index] == 13, bytes[index + 1] == 10,
               bytes[index + 2] == 13, bytes[index + 3] == 10 {
                return index + 4
            }
            index += 1
        }
        return nil
    }
}
