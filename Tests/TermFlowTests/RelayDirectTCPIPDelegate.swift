import Foundation
import Citadel
import NIO
import NIOSSH

/// 自研 direct-tcpip 转发委托（测试与 Mock 调试服务器共用）
///
/// ⚠️ 不用 Citadel 自带 DirectTCPIPForwardingDelegate 的原因（实测，版本锁定 0.12.1）：
/// 1. 其 remote 侧 ProxyChannelHandler 是 ChannelOutboundHandler（只处理出站写），
///    echo 等目标主机的回程数据（remote 入站）永远到不了 SSH 通道
/// 2. 其 SSH 子通道侧重复添加 DataToBufferCodec（服务器侧 Citadel 已在
///    initializeSshChildChannel 自动添加，见 Server.swift:174），双重转换会崩溃
///
/// 本实现遵循"激活后交互"语义（同 TunnelSession.LocalRelayHandler 注释）：
/// SSH 子通道入站（经服务器自动添加的 codec 已转为 ByteBuffer）→ remote 出站 ByteBuffer；
/// remote 入站 ByteBuffer → SSH 子通道出站 ByteBuffer（服务器 codec 自动包装为 SSHChannelData）。
struct RelayDirectTCPIPDelegate: DirectTCPIPDelegate, Sendable {
    var whitelistedPorts: [Int]? = nil

    func initializeDirectTCPIPChannel(
        _ channel: Channel, request: SSHChannelType.DirectTCPIP, context: SSHContext
    ) -> EventLoopFuture<Void> {
        if let whitelistedPorts, !whitelistedPorts.contains(request.targetPort) {
            return channel.eventLoop.makeFailedFuture(RelayError.forbidden)
        }
        return ClientBootstrap(group: channel.eventLoop)
            .connect(host: request.targetHost, port: request.targetPort)
            .flatMap { remote in
                channel.pipeline.addHandlers([SSHToRemotePump(target: remote)]).flatMap {
                    remote.pipeline.addHandlers([RemoteToSSHPump(target: channel)])
                }
            }
    }

    enum RelayError: Error { case forbidden }
}

/// SSH 子通道入站（ByteBuffer，经服务器自动 codec 转换）→ remote 出站
private final class SSHToRemotePump: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer
    private let target: Channel

    init(target: Channel) {
        self.target = target
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        target.writeAndFlush(unwrapInboundIn(data), promise: nil)
    }

    func channelInactive(context: ChannelHandlerContext) {
        target.close(promise: nil)
    }
}

/// remote 入站（ByteBuffer）→ SSH 子通道出站（ByteBuffer，服务器 codec 自动包装）
private final class RemoteToSSHPump: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer
    private let target: Channel

    init(target: Channel) {
        self.target = target
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        target.writeAndFlush(unwrapInboundIn(data), promise: nil)
    }

    func channelInactive(context: ChannelHandlerContext) {
        target.close(promise: nil)
    }
}
