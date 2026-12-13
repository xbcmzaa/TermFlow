import Foundation
import NIOCore
import NIOPosix
import Darwin
import os

// MARK: - TF-OPS-01 / Phase 3：本地 loopback 代理桥
//
// 工作方式：
//   1. 在 127.0.0.1 上随机端口起一个一次性监听器；
//   2. SSH 客户端连到该本地端口（Citadel 照常做目标主机密钥校验）；
//   3. 每个本地连接由桥负责完成 HTTP CONNECT / SOCKS5 / ProxyCommand 握手，
//      再把两端字节双向转发。
//
// 为什么用 loopback 桥而不是直接接管 Citadel 的连接：
// - Citadel 的 `connect(on:)` 在非 EventLoop 线程调用内部 `syncOperations` 不安全；
// - loopback 桥让代理协议完全隔离在 SSH 栈之外，关闭顺序也简单（关闭 SSH → 关闭桥）。

/// 本地桥的“上游”抽象：TCP 代理连接或 ProxyCommand 进程。
protocol LocalProxyPeer: AnyObject, Sendable {
    func write(_ buffer: ByteBuffer)
    func close()
}

// MARK: - 桥

/// 一次连接使用的本地代理桥；生命周期与 SSHConnection 绑定。
final class LocalProxyBridge: @unchecked Sendable {

    let localPort: Int
    private let serverChannel: Channel
    private let lock = NSLock()
    private var stopped = false

    private init(serverChannel: Channel, localPort: Int) {
        self.serverChannel = serverChannel
        self.localPort = localPort
    }

    /// 启动本地桥（尚未有连接）。代理握手在每个入站连接建立后进行。
    static func start(route: SSHProxyRoute,
                      targetHost: String,
                      targetPort: Int,
                      timeout: TimeAmount = .seconds(10)) async throws -> LocalProxyBridge {
        switch route {
        case .direct:
            throw SSHProxyError.invalidRoute("直连模式无需代理桥")
        case .broken(let reason):
            throw SSHProxyError.invalidRoute(reason)
        case .http, .socks5, .command:
            break
        }

        let group = MultiThreadedEventLoopGroup.singleton
        let bootstrap = ServerBootstrap(group: group)
            .serverChannelOption(ChannelOptions.socket(SocketOptionLevel(SOL_SOCKET), SO_REUSEADDR), value: 1)
            .childChannelOption(ChannelOptions.socket(SocketOptionLevel(IPPROTO_TCP), TCP_NODELAY), value: 1)
            .childChannelInitializer { channel in
                let handler = LocalBridgeHandler(timeout: timeout) { onData, onClose in
                    try await SSHProxyTunnel.openPeer(route: route,
                                                      targetHost: targetHost,
                                                      targetPort: targetPort,
                                                      timeout: timeout,
                                                      onData: onData,
                                                      onClose: onClose)
                }
                return channel.pipeline.addHandler(handler)
            }

        let channel = try await bootstrap.bind(host: "127.0.0.1", port: 0).get()
        guard let port = channel.localAddress?.port else {
            try? await channel.close()
            throw SSHProxyError.connectFailed("无法获取本地桥接端口")
        }
        return LocalProxyBridge(serverChannel: channel, localPort: port)
    }

    /// 关闭监听器；已建立的连接由 SSH 关闭时各自结束。
    func stop() {
        lock.lock()
        if stopped {
            lock.unlock()
            return
        }
        stopped = true
        lock.unlock()
        serverChannel.close(promise: nil)
    }

    deinit {
        serverChannel.close(promise: nil)
    }
}

// MARK: - 本地入站处理（SSH 客户端 → 上游）

/// loopback 服务端 handler：
/// - 收到 SSH 客户端的字节时，若上游尚未就绪则缓存，就绪后按序转发；
/// - 上游返回的字节由 `onUpstreamData` 写回本地连接。
private final class LocalBridgeHandler: ChannelInboundHandler, RemovableChannelHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer

    private let timeout: TimeAmount
    private let makePeer: @Sendable (@escaping @Sendable (ByteBuffer) -> Void,
                                     @escaping @Sendable () -> Void) async throws -> LocalProxyPeer

    private var context: ChannelHandlerContext?
    private var peer: LocalProxyPeer?
    private var pending: [ByteBuffer] = []
    private var openTask: Task<Void, Never>?
    private var timeoutTask: Scheduled<Void>?
    private var finished = false

    init(timeout: TimeAmount,
         makePeer: @escaping @Sendable (@escaping @Sendable (ByteBuffer) -> Void,
                                        @escaping @Sendable () -> Void) async throws -> LocalProxyPeer) {
        self.timeout = timeout
        self.makePeer = makePeer
    }

    func channelActive(context: ChannelHandlerContext) {
        self.context = context
        let eventLoop = context.eventLoop
        let channel = context.channel

        timeoutTask = eventLoop.scheduleTask(in: timeout) { [weak self] in
            self?.finish(error: SSHProxyError.timedOut)
        }

        let onData: @Sendable (ByteBuffer) -> Void = { buffer in
            eventLoop.execute {
                guard channel.isActive else { return }
                channel.writeAndFlush(buffer, promise: nil)
            }
        }
        let onClose: @Sendable () -> Void = { [weak self] in
            guard let self else { return }
            eventLoop.execute { self.peerClosed() }
        }
        let makePeer = self.makePeer
        openTask = Task { [weak self] in
            guard let self else { return }
            do {
                let peer = try await makePeer(onData, onClose)
                eventLoop.execute { self.attach(peer) }
            } catch {
                eventLoop.execute { self.finish(error: error) }
            }
        }
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let buffer = unwrapInboundIn(data)
        guard !finished else { return }
        if let peer {
            peer.write(buffer)
        } else {
            pending.append(buffer)
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        cleanup()
        peer?.close()
        peer = nil
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        finish(error: error)
    }

    // MARK: 状态（全部在 channel 的 EventLoop 上）

    private func attach(_ newPeer: LocalProxyPeer) {
        guard !finished else {
            newPeer.close()
            return
        }
        peer = newPeer
        timeoutTask?.cancel()
        timeoutTask = nil
        for buffer in pending {
            newPeer.write(buffer)
        }
        pending.removeAll()
    }

    private func peerClosed() {
        guard !finished else { return }
        cleanup()
        context?.close(promise: nil)
    }

    private func finish(error: Error) {
        guard !finished else { return }
        cleanup()
        SSHTunnelLog.message("代理桥失败：\(error.localizedDescription)")
        peer?.close()
        peer = nil
        context?.close(promise: nil)
    }

    private func cleanup() {
        finished = true
        timeoutTask?.cancel()
        timeoutTask = nil
        openTask?.cancel()
        openTask = nil
    }
}

// MARK: - 上游转发（上游 → SSH 客户端）

private final class UpstreamRelayHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer

    private let onData: @Sendable (ByteBuffer) -> Void
    private let onClose: @Sendable () -> Void

    init(onData: @escaping @Sendable (ByteBuffer) -> Void,
         onClose: @escaping @Sendable () -> Void) {
        self.onData = onData
        self.onClose = onClose
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        onData(unwrapInboundIn(data))
    }

    func channelInactive(context: ChannelHandlerContext) {
        onClose()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        onClose()
        context.close(promise: nil)
    }
}

// MARK: - 上游打开

enum SSHProxyTunnel {

    static func openPeer(route: SSHProxyRoute,
                         targetHost: String,
                         targetPort: Int,
                         timeout: TimeAmount,
                         onData: @escaping @Sendable (ByteBuffer) -> Void,
                         onClose: @escaping @Sendable () -> Void) async throws -> LocalProxyPeer {
        // 目标地址是所有代理协议的公共输入：端口必须是合法 TCP 端口，
        // 主机不得包含 CR/LF/NUL（防止 HTTP CONNECT 请求头注入）。
        guard !targetHost.isEmpty,
              !targetHost.unicodeScalars.contains(where: {
                  $0.value == 13 || $0.value == 10 || $0.value == 0
              }),
              (1...65535).contains(targetPort) else {
            throw SSHProxyError.invalidRoute("目标主机或端口非法")
        }
        switch route {
        case .direct:
            throw SSHProxyError.invalidRoute("直连模式无需代理")
        case .broken(let reason):
            throw SSHProxyError.invalidRoute(reason)
        case .http(let endpoint):
            return try await openTCP(mode: .http(endpoint),
                                     targetHost: targetHost,
                                     targetPort: targetPort,
                                     timeout: timeout,
                                     onData: onData,
                                     onClose: onClose)
        case .socks5(let endpoint):
            return try await openTCP(mode: .socks5(endpoint),
                                     targetHost: targetHost,
                                     targetPort: targetPort,
                                     timeout: timeout,
                                     onData: onData,
                                     onClose: onClose)
        case .command(let command):
            return try ProcessProxyPeer.start(template: command,
                                              targetHost: targetHost,
                                              targetPort: targetPort,
                                              onData: onData,
                                              onClose: onClose)
        }
    }

    private static func openTCP(mode: ProxyHandshakeHandler.Mode,
                                targetHost: String,
                                targetPort: Int,
                                timeout: TimeAmount,
                                onData: @escaping @Sendable (ByteBuffer) -> Void,
                                onClose: @escaping @Sendable () -> Void) async throws -> LocalProxyPeer {
        let group = MultiThreadedEventLoopGroup.singleton
        let ready = group.next().makePromise(of: Void.self)
        let endpoint = mode.endpoint

        let bootstrap = ClientBootstrap(group: group)
            .connectTimeout(timeout)
            .channelOption(ChannelOptions.socket(SocketOptionLevel(IPPROTO_TCP), TCP_NODELAY), value: 1)
            .channelInitializer { channel in
                let handshake = ProxyHandshakeHandler(mode: mode,
                                                      targetHost: targetHost,
                                                      targetPort: targetPort,
                                                      timeout: timeout,
                                                      ready: ready)
                let relay = UpstreamRelayHandler(onData: onData, onClose: onClose)
                return channel.pipeline.addHandlers([handshake, relay])
            }

        let channel: Channel
        do {
            channel = try await bootstrap.connect(host: endpoint.host, port: endpoint.port).get()
        } catch {
            throw SSHProxyError.connectFailed(error.localizedDescription)
        }

        do {
            try await ready.futureResult.get()
        } catch {
            try? await channel.close()
            throw error
        }
        return ChannelProxyPeer(channel: channel)
    }
}

// MARK: - TCP 上游 peer

private final class ChannelProxyPeer: LocalProxyPeer, @unchecked Sendable {
    private let channel: Channel

    init(channel: Channel) {
        self.channel = channel
    }

    func write(_ buffer: ByteBuffer) {
        channel.writeAndFlush(buffer, promise: nil)
    }

    func close() {
        channel.close(promise: nil)
    }
}

// MARK: - ProxyCommand 上游 peer

/// ProxyCommand 的 stdin/stdout 双向转发。
///
/// TF-OPS-WORKBENCH-02 §6.3：
/// - 无 Shell 语法的模板走 argv 直启（`ProxyCommandSpec.argv`），不存在命令拼接；
/// - 仅有真正需要 Shell 的模板才回退 `/bin/sh -c`，且 `%h` 单引号转义、环境被裁剪；
/// - 子进程登记在 `ProxyCommandProcessRegistry`，会话关闭与 App 退出时统一回收（含 SIGKILL 兜底）。
final class ProcessProxyPeer: LocalProxyPeer, @unchecked Sendable {

    private let process: Process
    private let input: FileHandle
    private let output: FileHandle
    private let stderrHandle: FileHandle
    private let lock = NSLock()
    private var closed = false
    private var stderrTail = Data()

    /// stderr 只保留尾部，够定位失败原因即可，不无界增长。
    private static let stderrLimit = 4 * 1024

    private init(process: Process, input: FileHandle, output: FileHandle, stderr: FileHandle) {
        self.process = process
        self.input = input
        self.output = output
        self.stderrHandle = stderr
    }

    deinit {
        // 兜底：上层忘记 close 时也不留下 ProxyCommand 子进程
        close()
    }

    static func start(template: String,
                      targetHost: String,
                      targetPort: Int,
                      onData: @escaping @Sendable (ByteBuffer) -> Void,
                      onClose: @escaping @Sendable () -> Void) throws -> ProcessProxyPeer {
        let spec = try ProxyCommandSpec.parse(template: template,
                                               host: targetHost,
                                               port: targetPort)
        let process = Process()
        switch spec {
        case .argv(let argv):
            // `/usr/bin/env` 负责按受限 PATH 查找程序；argv 原样传递，不经任何 Shell。
            process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            process.arguments = argv
        case .shell(let command):
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", command]
        }
        process.environment = ProxyCommandSpec.restrictedEnvironment()
        process.currentDirectoryURL = URL(fileURLWithPath: NSHomeDirectory())

        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        let peer = ProcessProxyPeer(process: process,
                                    input: stdinPipe.fileHandleForWriting,
                                    output: stdoutPipe.fileHandleForReading,
                                    stderr: stderrPipe.fileHandleForReading)
        stdoutPipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                onClose()
            } else {
                onData(ByteBuffer(bytes: data))
            }
        }
        stderrPipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                peer.logStderrTail()
                return
            }
            peer.appendStderr(data)
        }
        process.terminationHandler = { [weak peer] finished in
            peer?.logStderrTail()
            if finished.terminationStatus != 0 {
                TunnelSession.log.error(
                    "ProxyCommand 退出码 \(finished.terminationStatus, privacy: .public) stderr=\(peer?.stderrText ?? "", privacy: .public)"
                )
            }
            onClose()
        }

        do {
            try process.run()
        } catch {
            stdoutPipe.fileHandleForReading.readabilityHandler = nil
            stderrPipe.fileHandleForReading.readabilityHandler = nil
            throw SSHProxyError.commandFailed(error.localizedDescription)
        }
        ProxyCommandProcessRegistry.register(peer)
        return peer
    }

    func write(_ buffer: ByteBuffer) {
        lock.lock()
        let isClosed = closed
        lock.unlock()
        guard !isClosed else { return }
        do {
            try input.write(contentsOf: Data(buffer.readableBytesView))
        } catch {
            close()
        }
    }

    func close() {
        lock.lock()
        if closed {
            lock.unlock()
            return
        }
        closed = true
        lock.unlock()
        output.readabilityHandler = nil
        stderrHandle.readabilityHandler = nil
        logStderrTail()
        try? input.close()
        ProxyCommandProcessRegistry.unregister(self)
        guard process.isRunning else { return }
        process.terminate()
        // terminate() 只发 SIGTERM：不响应时补 SIGKILL，确保不残留代理进程。
        let pid = process.processIdentifier
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self, self.isRunning else { return }
            kill(pid, SIGKILL)
        }
    }

    /// 由 App 退出路径统一调用：立即结束子进程（不等待 SIGTERM 宽限）。
    func terminateNow() {
        let pid = process.processIdentifier
        if process.isRunning { kill(pid, SIGTERM) }
        close()
    }

    var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return process.isRunning
    }

    var stderrText: String {
        lock.lock()
        defer { lock.unlock() }
        return String(decoding: stderrTail, as: UTF8.self)
    }

    private func appendStderr(_ data: Data) {
        lock.lock()
        stderrTail.append(data)
        if stderrTail.count > Self.stderrLimit {
            stderrTail = stderrTail.suffix(Self.stderrLimit)
        }
        lock.unlock()
    }

    private func logStderrTail() {
        let text = stderrText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        TunnelSession.log.error("ProxyCommand stderr: \(text, privacy: .public)")
    }
}

/// ProxyCommand 子进程登记表：App 退出与异常路径的兜底回收。
enum ProxyCommandProcessRegistry {

    /// 共享可变状态放在 @unchecked Sendable 的容器里，由锁保护
    /// （Swift 6 不允许 nonisolated 的 static var）。
    private final class Storage: @unchecked Sendable {
        let lock = NSLock()
        var peers: [ObjectIdentifier: ProcessProxyPeer] = [:]
    }

    private static let storage = Storage()

    static func register(_ peer: ProcessProxyPeer) {
        storage.lock.lock()
        storage.peers[ObjectIdentifier(peer)] = peer
        storage.lock.unlock()
    }

    static func unregister(_ peer: ProcessProxyPeer) {
        storage.lock.lock()
        storage.peers.removeValue(forKey: ObjectIdentifier(peer))
        storage.lock.unlock()
    }

    /// 应用退出前结束全部 ProxyCommand 子进程。
    static func terminateAll() {
        storage.lock.lock()
        let all = Array(storage.peers.values)
        storage.peers.removeAll()
        storage.lock.unlock()
        for peer in all { peer.terminateNow() }
    }

    /// 当前存活的代理子进程数（测试与诊断用）。
    static var liveCount: Int {
        storage.lock.lock()
        defer { storage.lock.unlock() }
        return storage.peers.count
    }
}

// MARK: - 握手

/// HTTP CONNECT / SOCKS5 客户端握手。
/// 成功后移除自身，剩余字节（可能已包含 SSH banner）交给后续 relay。
private final class ProxyHandshakeHandler: ChannelInboundHandler, RemovableChannelHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer

    enum Mode {
        case http(SSHProxyEndpoint)
        case socks5(SSHProxyEndpoint)

        var endpoint: SSHProxyEndpoint {
            switch self {
            case .http(let endpoint), .socks5(let endpoint): return endpoint
            }
        }
    }

    private enum State {
        case httpHeaders
        case socksMethod
        case socksAuth
        case socksConnectReply
    }

    private let mode: Mode
    private let targetHost: String
    private let targetPort: Int
    private let timeout: TimeAmount
    private let ready: EventLoopPromise<Void>

    private var state: State
    private var buffer = ByteBuffer()
    private var timeoutTask: Scheduled<Void>?
    private var finished = false
    private var ctx: ChannelHandlerContext?

    init(mode: Mode, targetHost: String, targetPort: Int, timeout: TimeAmount,
         ready: EventLoopPromise<Void>) {
        self.mode = mode
        self.targetHost = targetHost
        self.targetPort = targetPort
        self.timeout = timeout
        self.ready = ready
        switch mode {
        case .http: state = .httpHeaders
        case .socks5: state = .socksMethod
        }
    }

    func channelActive(context: ChannelHandlerContext) {
        ctx = context
        timeoutTask = context.eventLoop.scheduleTask(in: timeout) { [weak self] in
            self?.fail(SSHProxyError.timedOut)
        }
        switch mode {
        case .http(let endpoint):
            sendHTTPConnect(endpoint, context: context)
        case .socks5(let endpoint):
            sendSOCKSGreeting(endpoint, context: context)
        }
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var incoming = unwrapInboundIn(data)
        buffer.writeBuffer(&incoming)
        process(context: context)
    }

    func channelInactive(context: ChannelHandlerContext) {
        fail(SSHProxyError.connectFailed("代理连接被关闭"), context: context)
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        fail(SSHProxyError.connectFailed(error.localizedDescription), context: context)
    }

    // MARK: 解析

    private func process(context: ChannelHandlerContext) {
        switch state {
        case .httpHeaders:
            guard let end = Self.headerEnd(in: buffer) else { return }
            let total = buffer.readableBytes
            let headerBytes = Array(buffer.readableBytesView.prefix(end))
            let leftover = total > end ? Array(buffer.readableBytesView.dropFirst(end)) : []
            buffer.moveReaderIndex(forwardBy: total)
            let header = String(decoding: headerBytes, as: UTF8.self)
            let statusLine = header.split(separator: "\r\n", maxSplits: 1,
                                          omittingEmptySubsequences: false).first.map(String.init) ?? ""
            let parts = statusLine.split(separator: " ")
            guard parts.count >= 2, let code = Int(parts[1]) else {
                fail(SSHProxyError.httpRejected("无法解析响应：\(statusLine)"), context: context)
                return
            }
            guard (200...299).contains(code) else {
                fail(SSHProxyError.httpRejected("HTTP \(code)"), context: context)
                return
            }
            succeed(leftover: leftover, context: context)

        case .socksMethod:
            // 服务端方法选择响应固定为 [VER, METHOD]（不是客户端的 [VER, NMETHODS, ...]）
            guard buffer.readableBytes >= 2,
                  let version = buffer.getInteger(at: buffer.readerIndex, as: UInt8.self),
                  let method = buffer.getInteger(at: buffer.readerIndex + 1, as: UInt8.self) else { return }
            guard version == 5 else {
                fail(SSHProxyError.socksRejected("不支持的 SOCKS 版本 \(version)"), context: context)
                return
            }
            buffer.moveReaderIndex(forwardBy: 2)
            guard case .socks5(let endpoint) = mode else { return }
            switch method {
            case 0x00:
                sendSOCKSConnect(context: context)
                state = .socksConnectReply
            case 0x02:
                guard endpoint.hasCredentials else {
                    fail(SSHProxyError.authenticationRequired, context: context)
                    return
                }
                sendSOCKSAuth(endpoint, context: context)
                state = .socksAuth
            case 0xFF:
                fail(SSHProxyError.socksRejected("代理不接受客户端提供的认证方式"), context: context)
            default:
                fail(SSHProxyError.socksRejected("代理选择了不支持的认证方式 \(method)"), context: context)
            }

        case .socksAuth:
            guard buffer.readableBytes >= 2,
                  let version = buffer.getInteger(at: buffer.readerIndex, as: UInt8.self),
                  let status = buffer.getInteger(at: buffer.readerIndex + 1, as: UInt8.self) else { return }
            buffer.moveReaderIndex(forwardBy: 2)
            guard version == 1, status == 0 else {
                fail(SSHProxyError.socksRejected("用户名/密码认证失败"), context: context)
                return
            }
            sendSOCKSConnect(context: context)
            state = .socksConnectReply

        case .socksConnectReply:
            guard buffer.readableBytes >= 4,
                  let version = buffer.getInteger(at: buffer.readerIndex, as: UInt8.self),
                  let reply = buffer.getInteger(at: buffer.readerIndex + 1, as: UInt8.self),
                  let addressType = buffer.getInteger(at: buffer.readerIndex + 3, as: UInt8.self) else { return }
            guard version == 5 else {
                fail(SSHProxyError.socksRejected("CONNECT 响应版本错误"), context: context)
                return
            }
            var addressLength = 0
            switch addressType {
            case 0x01: addressLength = 4
            case 0x04: addressLength = 16
            case 0x03:
                guard buffer.readableBytes >= 5,
                      let length = buffer.getInteger(at: buffer.readerIndex + 4, as: UInt8.self) else { return }
                addressLength = Int(length)
            default:
                fail(SSHProxyError.socksRejected("未知地址类型 \(addressType)"), context: context)
                return
            }
            let total = 4 + addressLength + 2
            guard buffer.readableBytes >= total else { return }
            let leftover = buffer.readableBytes > total
                ? Array(buffer.readableBytesView.dropFirst(total)) : []
            buffer.moveReaderIndex(forwardBy: total)
            guard reply == 0 else {
                fail(SSHProxyError.socksRejected(Self.socksReplyText(reply)), context: context)
                return
            }
            succeed(leftover: leftover, context: context)
        }
    }

    // MARK: 发送

    private func sendHTTPConnect(_ endpoint: SSHProxyEndpoint, context: ChannelHandlerContext) {
        let authority = Self.authority(host: targetHost, port: targetPort)
        var request = "CONNECT \(authority) HTTP/1.1\r\n"
        request += "Host: \(authority)\r\n"
        request += "Proxy-Connection: Keep-Alive\r\n"
        if let username = endpoint.username, !username.isEmpty {
            let raw = "\(username):\(endpoint.password ?? "")"
            let encoded = Data(raw.utf8).base64EncodedString()
            request += "Authorization: Basic \(encoded)\r\n"
        }
        request += "\r\n"
        context.writeAndFlush(NIOAny(ByteBuffer(string: request)), promise: nil)
    }

    private func sendSOCKSGreeting(_ endpoint: SSHProxyEndpoint, context: ChannelHandlerContext) {
        let methods: [UInt8] = endpoint.hasCredentials ? [0x02, 0x00] : [0x00]
        var bytes: [UInt8] = [0x05, UInt8(methods.count)]
        bytes.append(contentsOf: methods)
        context.writeAndFlush(NIOAny(ByteBuffer(bytes: bytes)), promise: nil)
    }

    private func sendSOCKSAuth(_ endpoint: SSHProxyEndpoint, context: ChannelHandlerContext) {
        let username = Array((endpoint.username ?? "").utf8.prefix(255))
        let password = Array((endpoint.password ?? "").utf8.prefix(255))
        var bytes: [UInt8] = [0x01, UInt8(username.count)]
        bytes.append(contentsOf: username)
        bytes.append(UInt8(password.count))
        bytes.append(contentsOf: password)
        context.writeAndFlush(NIOAny(ByteBuffer(bytes: bytes)), promise: nil)
    }

    private func sendSOCKSConnect(context: ChannelHandlerContext) {
        var bytes: [UInt8] = [0x05, 0x01, 0x00]
        bytes.append(contentsOf: Self.addressField(host: targetHost))
        bytes.append(UInt8((targetPort >> 8) & 0xFF))
        bytes.append(UInt8(targetPort & 0xFF))
        context.writeAndFlush(NIOAny(ByteBuffer(bytes: bytes)), promise: nil)
    }

    // MARK: 完成

    private func succeed(leftover: [UInt8], context: ChannelHandlerContext) {
        guard !finished else { return }
        finished = true
        timeoutTask?.cancel()
        timeoutTask = nil
        ready.succeed(())
        if !leftover.isEmpty {
            context.fireChannelRead(NIOAny(ByteBuffer(bytes: leftover)))
        }
        _ = context.pipeline.removeHandler(self)
    }

    private func fail(_ error: Error) {
        guard let context = ctx else { return }
        fail(error, context: context)
    }

    private func fail(_ error: Error, context: ChannelHandlerContext) {
        guard !finished else { return }
        finished = true
        timeoutTask?.cancel()
        timeoutTask = nil
        ready.fail(error)
        context.close(promise: nil)
    }

    // MARK: 工具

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

    private static func authority(host: String, port: Int) -> String {
        if host.contains(":"), !host.hasPrefix("[") {
            return "[\(host)]:\(port)"
        }
        return "\(host):\(port)"
    }

    private static func addressField(host: String) -> [UInt8] {
        var ipv4 = in_addr()
        if inet_pton(AF_INET, host, &ipv4) == 1 {
            return [0x01] + withUnsafeBytes(of: ipv4) { Array($0) }
        }
        var ipv6 = in6_addr()
        if inet_pton(AF_INET6, host, &ipv6) == 1 {
            return [0x04] + withUnsafeBytes(of: ipv6) { Array($0) }
        }
        let name = Array(host.utf8.prefix(255))
        return [0x03, UInt8(name.count)] + name
    }

    private static func socksReplyText(_ reply: UInt8) -> String {
        switch reply {
        case 1: return "一般性失败"
        case 2: return "连接不被允许"
        case 3: return "网络不可达"
        case 4: return "主机不可达"
        case 5: return "连接被拒绝"
        case 6: return "TTL 过期"
        case 7: return "不支持的命令"
        case 8: return "不支持的地址类型"
        default: return "错误码 \(reply)"
        }
    }
}

// MARK: - 日志

private enum SSHTunnelLog {
    static let logger = Logger(subsystem: "com.termflow.mac", category: "proxy")
    static func message(_ text: String) {
        logger.notice("\(text, privacy: .public)")
    }
}
