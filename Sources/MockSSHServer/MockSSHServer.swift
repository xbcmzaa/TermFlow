import Foundation
import Citadel
import Crypto
import NIO
import NIOFoundationCompat
import NIOSSH

/// 本地 Mock SSH 服务器（开发调试用）：
/// 真实监听 127.0.0.1:2222，密码认证 test/test，shell 代理到真实 /bin/zsh。
/// 用途：让 TermFlow 走完整真实的跨进程 SSH 链路，复现/诊断 UI 层问题。

@main
enum MockSSHServerMain {

    static func main() async throws {
        let port = Int(ProcessInfo.processInfo.environment["MOCK_SSH_PORT"] ?? "2222") ?? 2222

        // 安全边界提示：本工具能执行命令与转发流量，只能用于本机开发。
        FileHandle.standardError.write(Data("""
        ⚠️  MockSSHServer 仅限本机开发调试，请勿用于生产或共享环境
            · 仅绑定 127.0.0.1:\(port)，不要通过端口转发/反向代理暴露到局域网或公网
            · 认证固定 test/test，且公钥认证接受任意密钥
            · shell / exec 通道会以当前本机用户身份执行任意命令
            · 测试请使用动态端口，用完立即退出

        """.utf8))

        let server = try await SSHServer.host(
            host: "127.0.0.1",
            port: port,
            hostKeys: [NIOSSHPrivateKey(ed25519Key: Curve25519.Signing.PrivateKey())],
            authenticationDelegate: StaticAuth(username: "test", password: "test")
        )
        server.enableShell(withDelegate: ProcessShell())
        // exec 通道：供监控采集等"执行只读命令"场景验证
        server.enableExec(withDelegate: ProcessExec())
        // direct-tcpip 转发：供隧道（SSH -L）场景真机调试
        server.enableDirectTCPIP(withDelegate: MockForwardDelegate())

        print("Mock SSH server listening on 127.0.0.1:\(port) (user=test pass=test)")
        fflush(stdout)

        try await server.closeFuture.get()
    }
}

struct StaticAuth: NIOSSHServerUserAuthenticationDelegate {
    let username: String
    let password: String

    var supportedAuthenticationMethods: NIOSSHAvailableUserAuthenticationMethods { [.password, .publicKey] }

    func requestReceived(
        request: NIOSSHUserAuthenticationRequest,
        responsePromise: EventLoopPromise<NIOSSHUserAuthenticationOutcome>
    ) {
        // NIOSSH 已在委托前验证客户端签名；公钥请求直接放行（本机调试工具，验证密钥认证用）
        if case .password(.init(password: password)) = request.request, request.username == username {
            responsePromise.succeed(.success)
        } else if case .publicKey = request.request {
            responsePromise.succeed(.success)
        } else {
            responsePromise.succeed(.failure)
        }
    }
}

/// shell 代理：SSH stdin → zsh stdin；zsh stdout/stderr → SSH stdout
struct ProcessShell: ShellDelegate {

    func startShell(
        inbound: AsyncStream<ShellClientEvent>,
        outbound: ShellOutboundWriter,
        context: SSHShellContext
    ) async throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-i"]

        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        try process.run()

        // stdout / stderr → SSH
        forwardPipe(stdoutPipe.fileHandleForReading, outbound: outbound)
        forwardPipe(stderrPipe.fileHandleForReading, outbound: outbound)

        // SSH stdin → zsh stdin
        for await event in inbound {
            if case .stdin(let buffer) = event {
                let bytes = [UInt8](buffer.readableBytesView)
                try? stdinPipe.fileHandleForWriting.write(contentsOf: bytes)
            }
        }
        // 客户端断开 → 结束 shell
        stdinPipe.fileHandleForWriting.closeFile()
        process.waitUntilExit()
    }

    private func forwardPipe(_ handle: FileHandle, outbound: ShellOutboundWriter) {
        handle.readabilityHandler = { fh in
            let data = fh.availableData
            if data.isEmpty {
                fh.readabilityHandler = nil
                return
            }
            outbound.write(ByteBuffer(bytes: data))
        }
    }
}

/// exec 通道代理：直接在本机执行命令（供监控采集验证）
final class ProcessExec: ExecDelegate {

    struct Context: ExecCommandContext {
        let process: Process

        func terminate() async throws {
            process.terminate()
        }
    }

    func start(command: String, outputHandler: ExecOutputHandler) async throws -> ExecCommandContext {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-c", command]
        process.standardInput = outputHandler.stdinPipe
        process.standardOutput = outputHandler.stdoutPipe
        process.standardError = outputHandler.stderrPipe
        // 命令结束后必须通知协议栈，否则客户端永远等不到 EOF。
        // 注意：子进程退出时 stdout 管道里可能还有未读完的数据，
        // 立刻 succeed 会关闭通道并丢掉末尾（表现为客户端只拿到半截输出），因此先等待管道排空。
        nonisolated(unsafe) let handler = outputHandler
        process.terminationHandler = { p in
            let code = Int(p.terminationStatus)
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.25) {
                handler.succeed(exitCode: code)
            }
        }
        try process.run()
        return Context(process: process)
    }

    func setEnvironmentValue(_ value: String, forKey key: String) async throws {}
}

// MARK: - direct-tcpip 转发（隧道调试）

/// 自研转发委托（Citadel 自带 ForwardingDelegate 的回程路径有缺陷 + 会重复添加服务器侧 codec，
/// 详见 TermFlow 工程 TunnelSession 注释）；遵循"激活后交互"语义
struct MockForwardDelegate: DirectTCPIPDelegate {
    func initializeDirectTCPIPChannel(
        _ channel: Channel, request: SSHChannelType.DirectTCPIP, context: SSHContext
    ) -> EventLoopFuture<Void> {
        ClientBootstrap(group: channel.eventLoop)
            .connect(host: request.targetHost, port: request.targetPort)
            .flatMap { remote in
                channel.pipeline.addHandlers([ForwardPump(target: remote)]).flatMap {
                    remote.pipeline.addHandlers([BackwardPump(target: channel)])
                }
            }
    }
}

/// SSH 子通道入站（ByteBuffer，经服务器自动 codec）→ remote
private final class ForwardPump: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer
    private let target: Channel
    init(target: Channel) { self.target = target }
    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        target.writeAndFlush(unwrapInboundIn(data), promise: nil)
    }
    func channelInactive(context: ChannelHandlerContext) { target.close(promise: nil) }
}

/// remote 入站 → SSH 子通道出站（ByteBuffer，服务器 codec 自动包装）
private final class BackwardPump: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer
    private let target: Channel
    init(target: Channel) { self.target = target }
    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        target.writeAndFlush(unwrapInboundIn(data), promise: nil)
    }
    func channelInactive(context: ChannelHandlerContext) { target.close(promise: nil) }
}
