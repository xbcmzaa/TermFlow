import Testing
import Foundation
import Citadel
import Crypto
import NIO
import NIOSSH
@testable import TermFlow

/// 端到端隧道集成测试：本地 echo TCP 服务 + mock SSH 服务器（direct-tcpip 转发）
/// 验证 TermFlow TunnelSession 全链路：SSH 连接 → 本地监听 → 数据经 SSH 穿透往返 → 停止后拒绝新连接
@MainActor
struct TunnelIntegrationTests {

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

    /// 原样回显 TCP 服务器
    private final class EchoHandler: ChannelInboundHandler, @unchecked Sendable {
        typealias InboundIn = ByteBuffer
        typealias OutboundOut = ByteBuffer

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            let buffer = unwrapInboundIn(data)
            context.channel.writeAndFlush(wrapOutboundOut(buffer), promise: nil)
        }
    }

    private func startEchoServer(group: MultiThreadedEventLoopGroup, port: Int) async throws -> Channel {
        let bootstrap = ServerBootstrap(group: group)
            .childChannelInitializer { $0.pipeline.addHandlers([EchoHandler()]) }
        return try await bootstrap.bind(host: "127.0.0.1", port: port).get()
    }

    private func startSSHServer(username: String, password: String) async throws -> (SSHServer, Int) {
        let hostKey = Curve25519.Signing.PrivateKey()
        let port = 22000 + Int.random(in: 0...3000)
        let server = try await SSHServer.host(
            host: "127.0.0.1",
            port: port,
            hostKeys: [NIOSSHPrivateKey(ed25519Key: hostKey)],
            authenticationDelegate: MockAuth(username: username, password: password)
        )
        // direct-tcpip 请求 → 自研回程修复的转发委托（Citadel 自带 ForwardingDelegate 回程有缺陷，
        // 见 RelayDirectTCPIPDelegate.swift 头部注释）
        server.enableDirectTCPIP(withDelegate: RelayDirectTCPIPDelegate())
        return (server, port)
    }

    /// POSIX 阻塞客户端：连接 → 发送 → 带 5s 超时收满回显
    private func sendAndReceive(port: Int, payload: Data) throws -> Data {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw NSError(domain: "tunnel-test", code: -1) }
        defer { close(fd) }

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
            throw NSError(domain: "tunnel-test", code: -2,
                          userInfo: [NSLocalizedDescriptionKey: "连接 127.0.0.1:\(port) 失败（errno=\(errno)）"])
        }

        var tv = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var sent = 0
        try payload.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard let base = raw.baseAddress else { return }
            sent = Darwin.send(fd, base, payload.count, 0)
        }
        guard sent == payload.count else {
            throw NSError(domain: "tunnel-test", code: -3, userInfo: [NSLocalizedDescriptionKey: "发送不完整"])
        }

        var collected = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while collected.count < payload.count {
            let n = recv(fd, &buffer, buffer.count, 0)
            if n <= 0 { break }
            collected.append(contentsOf: buffer[0..<n])
        }
        guard collected == payload else {
            throw NSError(domain: "tunnel-test", code: -4,
                          userInfo: [NSLocalizedDescriptionKey: "回显不完整：\(collected.count)/\(payload.count) 字节"])
        }
        return collected
    }

    // MARK: - 测试用例

    @Test func 隧道端到端数据穿透与停止() async throws {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)

        // 目标 echo 服务（远端视角的目标主机）
        let echoPort = 28200 + Int.random(in: 0...600)
        let echoServer = try await startEchoServer(group: group, port: echoPort)

        // mock SSH 服务器（支持 direct-tcpip 转发）
        let (sshServer, sshPort) = try await startSSHServer(username: "t", password: "p")

        // 隧道会话：本地 localPort → (经 SSH) → echoPort
        let localPort = 28900 + Int.random(in: 0...600)
        let rule = ForwardRule(localPort: localPort, remoteHost: "127.0.0.1", remotePort: echoPort)
        var config = SessionConfig()
        config.host = "127.0.0.1"
        config.port = sshPort
        config.username = "t"
        config.forwards = [rule]

        let tunnel = TunnelSession(config: config, credentials: .password("p"), hostKeyDecider: { _ in true })
        tunnel.start()

        // SSH 连接成功 + 监听就绪
        let active = await waitUntil { tunnel.phase == .active }
        #expect(active, "隧道应进入 active，实际: \(tunnel.phase)")
        let listening = await waitUntil { tunnel.forwardStates[rule.id]?.listening == true }
        #expect(listening, "转发应处于监听状态，实际: \(String(describing: tunnel.forwardStates[rule.id]))")

        // 数据穿透：本地端口 → SSH 隧道 → echo 服务器 → 原样返回
        let payload = Data("ping-tunnel-echo-穿透验证".utf8)
        let echoed = try sendAndReceive(port: localPort, payload: payload)
        #expect(echoed == payload, "数据应经 SSH 隧道往返原样回显")

        // 第二个连接（SSH 连接复用，每连接独立 direct-tcpip 通道）
        let echoed2 = try sendAndReceive(port: localPort, payload: Data("second-round-2".utf8))
        #expect(echoed2 == Data("second-round-2".utf8))

        // 停止 → 监听关闭，新连接被拒
        tunnel.stop()
        #expect(tunnel.phase == .closed)
        try? await Task.sleep(for: .milliseconds(400))
        var refused = false
        do {
            _ = try sendAndReceive(port: localPort, payload: Data("x".utf8))
        } catch {
            refused = true
        }
        #expect(refused, "隧道停止后本地端口应拒绝新连接")

        // 清理
        try? await echoServer.close()
        nonisolated(unsafe) let unsafeSSHServer = sshServer
        try? await unsafeSSHServer.close()
        try? await group.shutdownGracefully()
    }

    @Test func 隧道连接失败进入failed不残留监听() async throws {
        // 指向必然拒绝的端口 → failed；不应产生任何本地监听
        var config = SessionConfig()
        config.host = "127.0.0.1"
        config.port = 1
        config.username = "t"
        config.forwards = [ForwardRule(localPort: 29500, remoteHost: "127.0.0.1", remotePort: 80)]

        let tunnel = TunnelSession(config: config, credentials: .password("p"), hostKeyDecider: { _ in true })
        tunnel.start()

        let failed = await waitUntil(timeout: 12) {
            if case .failed = tunnel.phase { return true }
            return false
        }
        #expect(failed, "连不上服务器应进入 failed，实际: \(tunnel.phase)")

        // 失败后无监听（转发规则保持未监听状态）
        for (_, state) in tunnel.forwardStates {
            #expect(state.listening == false)
        }

        tunnel.stop()
    }
}
