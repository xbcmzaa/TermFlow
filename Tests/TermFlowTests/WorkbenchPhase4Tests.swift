import Testing
import Foundation
import Citadel
import Crypto
import NIO
import NIOSSH
@testable import TermFlow

/// Phase 4：-L / -R / -D 规则与运行实例。
@MainActor
struct WorkbenchPhase4Tests {

    // MARK: - 规则模型与仓储

    @Test func 三类转发规则校验() {
        let local = OpsForwardRule(name: "L", kind: .local, sessionID: UUID(),
                                   localHost: "127.0.0.1", localPort: 8080,
                                   remoteHost: "db.internal", remotePort: 5432)
        #expect(local.validationIssues().isEmpty)
        var badLocal = local
        badLocal.remoteHost = ""
        #expect(!badLocal.validationIssues().isEmpty)

        let remote = OpsForwardRule(name: "R", kind: .remote, sessionID: UUID(),
                                    localHost: "127.0.0.1", localPort: 3000,
                                    remoteHost: "0.0.0.0", remotePort: 9000)
        #expect(remote.validationIssues().isEmpty)
        var badRemote = remote
        badRemote.remotePort = 0
        #expect(!badRemote.validationIssues().isEmpty)

        let dynamic = OpsForwardRule(name: "D", kind: .dynamic, sessionID: UUID(),
                                     localHost: "127.0.0.1", localPort: 1080)
        #expect(dynamic.validationIssues().isEmpty)
    }

    @Test func 规则持久化与运行实例分离() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("xt-fwd-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let db = try AppDatabase.openDatabase(at: dir.appendingPathComponent("test.sqlite").path)
        let repository = WorkbenchRepository(db: db)
        let manager = TunnelManager(repository: repository)
        let sessionID = UUID()

        let rule = OpsForwardRule(name: "本地 Web", kind: .local, sessionID: sessionID,
                                  localHost: "127.0.0.1", localPort: 8080,
                                  remoteHost: "web.internal", remotePort: 80,
                                  autoStart: true, autoResume: true)
        try manager.save(rule)
        #expect(manager.rules.count == 1)
        let loaded = try repository.forwardRules(sessionID: sessionID)
        #expect(loaded.first?.autoStart == true)
        #expect(loaded.first?.autoResume == true)

        // 运行实例尚未创建 → 规则存在但不监听（规则与实例分离）
        #expect(manager.isRunning(rule) == false)

        try manager.delete(rule)
        #expect(manager.rules.isEmpty)
        #expect(try repository.allForwardRules().isEmpty)
    }

    // MARK: - -D 动态转发端到端

    @Test func 动态SOCKS5转发端到端() async throws {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let echoPort = 28600 + Int.random(in: 0...300)
        let echoServer = try await startEchoServer(group: group, port: echoPort)
        let (sshServer, sshPort) = try await startSSHServer()

        var config = SessionConfig()
        config.host = "127.0.0.1"
        config.port = sshPort
        config.username = "t"

        let localPort = 29600 + Int.random(in: 0...300)
        let rule = OpsForwardRule(name: "SOCKS", kind: .dynamic, sessionID: config.id,
                                  localHost: "127.0.0.1", localPort: localPort)
        let tunnel = TunnelSession(config: config, credentials: .password("p"),
                                   hostKeyDecider: { _ in true }, rules: [rule])
        tunnel.startRule(rule.id)

        let listening = await waitUntil { tunnel.forwardStates[rule.id]?.listening == true }
        #expect(listening, "动态转发应监听，实际: \(tunnel.phase) / \(String(describing: tunnel.forwardStates[rule.id]))")

        let payload = Data("dynamic-socks-payload".utf8)
        let echoed = try socks5RoundTrip(port: localPort,
                                         targetHost: "127.0.0.1",
                                         targetPort: echoPort,
                                         payload: payload)
        #expect(echoed == payload)

        tunnel.stop()
        // 停止后监听端口必须释放（安全审计：不能让旧 -D 监听在后台继续接受连接）。
        var released = false
        for _ in 0..<40 {
            do {
                let probe = try await ServerBootstrap(group: group)
                    .bind(host: "127.0.0.1", port: localPort).get()
                try? await probe.close()
                released = true
                break
            } catch {
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
        #expect(released, "动态转发停止后应释放监听端口")

        try? await echoServer.close()
        nonisolated(unsafe) let unsafeSSHServer = sshServer
        try? await unsafeSSHServer.close()
        try? await group.shutdownGracefully()
    }

    // MARK: - -R 远程转发端到端

    @Test func 远程转发端到端() async throws {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let echoPort = 28700 + Int.random(in: 0...300)
        let echoServer = try await startEchoServer(group: group, port: echoPort)

        let delegate = TestRemoteForwardDelegate(group: MultiThreadedEventLoopGroup.singleton)
        let hostKey = Curve25519.Signing.PrivateKey()
        let sshPort = 23000 + Int.random(in: 0...2000)
        let sshServer = try await SSHServer.host(
            host: "127.0.0.1",
            port: sshPort,
            hostKeys: [NIOSSHPrivateKey(ed25519Key: hostKey)],
            authenticationDelegate: MockAuth(username: "t", password: "p")
        )
        sshServer.enableDirectTCPIP(withDelegate: RelayDirectTCPIPDelegate())
        sshServer.enableRemotePortForward(withDelegate: delegate)

        var config = SessionConfig()
        config.host = "127.0.0.1"
        config.port = sshPort
        config.username = "t"

        let remotePort = 29700 + Int.random(in: 0...300)
        let rule = OpsForwardRule(name: "远程回连", kind: .remote, sessionID: config.id,
                                  localHost: "127.0.0.1", localPort: echoPort,
                                  remoteHost: "127.0.0.1", remotePort: remotePort)
        let tunnel = TunnelSession(config: config, credentials: .password("p"),
                                   hostKeyDecider: { _ in true }, rules: [rule])
        tunnel.startRule(rule.id)

        let listening = await waitUntil(timeout: 10) {
            tunnel.forwardStates[rule.id]?.listening == true
        }
        #expect(listening, "远程转发应监听，实际: \(tunnel.phase) / \(String(describing: tunnel.forwardStates[rule.id]))")

        let payload = Data("reverse-forward-payload".utf8)
        let echoed = try sendAndReceive(port: remotePort, payload: payload)
        #expect(echoed == payload)

        tunnel.stop()
        try? await echoServer.close()
        nonisolated(unsafe) let unsafeSSHServer = sshServer
        try? await unsafeSSHServer.close()
        try? await group.shutdownGracefully()
    }

    // MARK: - 辅助

    private func waitUntil(timeout: TimeInterval = 8,
                          _ condition: @MainActor () -> Bool) async -> Bool {
        let start = Date()
        while Date().timeIntervalSince(start) < timeout {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(30))
        }
        return condition()
    }

    private final class EchoHandler: ChannelInboundHandler, @unchecked Sendable {
        typealias InboundIn = ByteBuffer
        typealias OutboundOut = ByteBuffer

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            let buffer = unwrapInboundIn(data)
            context.channel.writeAndFlush(wrapOutboundOut(buffer), promise: nil)
        }
    }

    private func startEchoServer(group: MultiThreadedEventLoopGroup, port: Int) async throws -> Channel {
        try await ServerBootstrap(group: group)
            .childChannelInitializer { $0.pipeline.addHandler(EchoHandler()) }
            .bind(host: "127.0.0.1", port: port).get()
    }

    private func startSSHServer() async throws -> (SSHServer, Int) {
        let hostKey = Curve25519.Signing.PrivateKey()
        let port = 22500 + Int.random(in: 0...2000)
        let server = try await SSHServer.host(
            host: "127.0.0.1",
            port: port,
            hostKeys: [NIOSSHPrivateKey(ed25519Key: hostKey)],
            authenticationDelegate: MockAuth(username: "t", password: "p")
        )
        server.enableDirectTCPIP(withDelegate: RelayDirectTCPIPDelegate())
        return (server, port)
    }

    private func connect(port: Int) throws -> Int32 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw NSError(domain: "phase4", code: -1) }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = UInt16(port).bigEndian
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let connected = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 else {
            close(fd)
            throw NSError(domain: "phase4", code: -2,
                          userInfo: [NSLocalizedDescriptionKey: "连接 \(port) 失败 errno=\(errno)"])
        }
        var tv = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        return fd
    }

    private func readExactly(_ fd: Int32, _ count: Int) throws -> Data {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: max(count, 1))
        while data.count < count {
            let n = recv(fd, &buffer, count - data.count, 0)
            if n <= 0 { throw NSError(domain: "phase4", code: -3) }
            data.append(contentsOf: buffer[0..<n])
        }
        return data
    }

    private func socks5RoundTrip(port: Int, targetHost: String, targetPort: Int,
                                 payload: Data) throws -> Data {
        let fd = try connect(port: port)
        defer { close(fd) }

        _ = try sendAll(fd, Data([0x05, 0x01, 0x00]))
        let method = try readExactly(fd, 2)
        guard method == Data([0x05, 0x00]) else {
            throw NSError(domain: "phase4", code: -4,
                          userInfo: [NSLocalizedDescriptionKey: "SOCKS 方法协商失败"])
        }

        var request = Data([0x05, 0x01, 0x00])
        let hostBytes = Array(targetHost.utf8)
        request.append(0x03)
        request.append(UInt8(hostBytes.count))
        request.append(contentsOf: hostBytes)
        request.append(UInt8((targetPort >> 8) & 0xFF))
        request.append(UInt8(targetPort & 0xFF))
        _ = try sendAll(fd, request)
        let reply = try readExactly(fd, 10)
        guard reply[0] == 0x05, reply[1] == 0x00 else {
            throw NSError(domain: "phase4", code: -5,
                          userInfo: [NSLocalizedDescriptionKey: "SOCKS CONNECT 失败"])
        }

        _ = try sendAll(fd, payload)
        return try readExactly(fd, payload.count)
    }

    private func sendAll(_ fd: Int32, _ data: Data) throws -> Int {
        var sent = 0
        try data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard let base = raw.baseAddress else { return }
            while sent < data.count {
                let n = Darwin.send(fd, base + sent, data.count - sent, 0)
                if n <= 0 { throw NSError(domain: "phase4", code: -6) }
                sent += n
            }
        }
        return sent
    }

    private func sendAndReceive(port: Int, payload: Data) throws -> Data {
        let fd = try connect(port: port)
        defer { close(fd) }
        _ = try sendAll(fd, payload)
        return try readExactly(fd, payload.count)
    }
}

// MARK: - 测试用远程转发服务端委托

private final class TestRemoteForwardDelegate: RemotePortForwardDelegate, @unchecked Sendable {
    private let group: EventLoopGroup
    private let servers = LockedBox<[String: Channel]>([:])

    init(group: EventLoopGroup) {
        self.group = group
    }

    func startListening(host: String, port: Int, handler: NIOSSHHandler,
                        eventLoop: EventLoop, context: SSHContext) -> EventLoopFuture<Int?> {
        let bindHost = (host.isEmpty || host == "0.0.0.0") ? "127.0.0.1" : host
        return ServerBootstrap(group: group)
            .childChannelInitializer { inbound in
                let ready = inbound.eventLoop.makePromise(of: Void.self)
                eventLoop.execute {
                    let channelPromise = eventLoop.makePromise(of: Channel.self)
                    handler.createChannel(channelPromise,
                                          channelType: .forwardedTCPIP(.init(
                                              listeningHost: host,
                                              listeningPort: port,
                                              originatorAddress: inbound.remoteAddress
                                                  ?? (try! SocketAddress(ipAddress: "127.0.0.1", port: 0))
                                          ))) { sshChannel, _ in
                        inbound.pipeline.addHandler(RawToSSHDataPump(target: sshChannel)).flatMap {
                            sshChannel.pipeline.addHandler(SSHDataToRawPump(target: inbound))
                        }
                    }
                    channelPromise.futureResult.whenComplete { result in
                        switch result {
                        case .success: ready.succeed(())
                        case .failure(let error): ready.fail(error)
                        }
                    }
                }
                return ready.futureResult
            }
            .bind(host: bindHost, port: port)
            .map { channel in
                self.servers.withLockedValue { $0["\(bindHost):\(port)"] = channel }
                return channel.localAddress?.port
            }
            .flatMapError { _ in eventLoop.makeSucceededFuture(nil) }
    }

    func stopListening(host: String, port: Int, eventLoop: EventLoop,
                       context: SSHContext) -> EventLoopFuture<Void> {
        let channel = servers.withLockedValue { $0.removeValue(forKey: "\(host):\(port)") }
        guard let channel else { return eventLoop.makeSucceededVoidFuture() }
        return channel.close()
    }
}

private final class RawToSSHDataPump: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer

    private let target: Channel
    init(target: Channel) { self.target = target }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let buffer = unwrapInboundIn(data)
        target.writeAndFlush(SSHChannelData(type: .channel, data: .byteBuffer(buffer)),
                             promise: nil)
    }

    func channelInactive(context: ChannelHandlerContext) {
        target.close(promise: nil)
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        context.close(promise: nil)
    }
}

private final class SSHDataToRawPump: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = SSHChannelData

    private let target: Channel
    init(target: Channel) { self.target = target }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let data = unwrapInboundIn(data)
        guard case .byteBuffer(let buffer) = data.data else { return }
        target.writeAndFlush(buffer, promise: nil)
    }

    func channelInactive(context: ChannelHandlerContext) {
        target.close(promise: nil)
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        context.close(promise: nil)
    }
}
