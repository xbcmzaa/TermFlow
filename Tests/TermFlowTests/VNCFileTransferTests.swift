import Testing
import Foundation
@testable import TermFlow

// MARK: - VNC 文件传输能力检测与 SSH/SFTP 备用（P8-G）
//
// 任务书要求：
//  - 必须先做能力检测，四态（原生 / 服务端扩展不支持 / 不支持 / 未知）；
//  - 不得因为"某个客户端支持"就认定所有服务端支持；
//  - 不支持时给用户**显式配置**的 SSH/SFTP 备用，不自动猜地址/端口/账号，
//    也不把备用连接伪装成 SFTP 连接；
//  - Mac ↔ Mac 同样走这套检测（不因同为 macOS 就假定支持）。

@Suite struct VNCFileTransferProbeTests {

    @Test func 协议层面没有标准文件通道() {
        #expect(VNCFileTransferProbe.protocolHasStandardFileChannel == false,
                "RFB 3.3–3.8 只定义帧缓冲/输入/剪贴板文本，没有文件消息类型")
    }

    @Test func 当前客户端一份通道都没实现_结论是不支持() {
        let capability = VNCFileTransferProbe.evaluate(
            .init(serverVersion: "3.8", serverExtension: nil, clientChannels: []))
        #expect(!capability.isUsable)
        #expect(capability.needsFallback)
        #expect(capability.detail.contains("没有标准文件传输通道"))
    }

    @Test func 服务端声明私有扩展但客户端没实现_依然不可用() {
        let capability = VNCFileTransferProbe.evaluate(
            .init(serverVersion: "3.8", serverExtension: "RealVNC ExtMsg", clientChannels: []))
        #expect(!capability.isUsable, "某个服务端/客户端支持不等于我们支持")
        #expect(capability.detail.contains("RealVNC ExtMsg"))
        #expect(capability.needsFallback)
    }

    @Test func 服务端版本未知时如实返回未知而不是假装支持() {
        let capability = VNCFileTransferProbe.evaluate(
            .init(serverVersion: nil, serverExtension: nil, clientChannels: []))
        guard case .unknown = capability else {
            Issue.record("版本未知应返回 .unknown，实际 \(capability)")
            return
        }
        #expect(!capability.isUsable)
    }

    @Test func Mac到Mac也按同一套检测_不因同平台假定支持() {
        // Apple Remote Desktop 的 3.889 版本号不代表有标准文件通道
        let capability = VNCFileTransferProbe.evaluate(
            .init(serverVersion: "3.889", serverExtension: "Apple Remote Desktop", clientChannels: []))
        #expect(!capability.isUsable)
        #expect(capability.needsFallback)
    }

    @Test func 客户端实现且服务端匹配才算原生可用() {
        let capability = VNCFileTransferProbe.evaluate(
            .init(serverVersion: "3.8", serverExtension: "RealVNC ExtMsg",
                  clientChannels: ["RealVNC ExtMsg"]))
        #expect(capability.isUsable)
        #expect(!capability.needsFallback)
    }

    @Test func 客户端实现但服务端扩展对不上_仍然不可用() {
        let capability = VNCFileTransferProbe.evaluate(
            .init(serverVersion: "3.8", serverExtension: "UltraVNC",
                  clientChannels: ["RealVNC ExtMsg"]))
        guard case .serverExtensionUnsupported(let name) = capability else {
            Issue.record("应返回服务端扩展不支持，实际 \(capability)")
            return
        }
        #expect(name == "UltraVNC")
        #expect(capability.needsFallback)
    }
}

@Suite struct VNCFallbackResolverTests {

    private func session(_ name: String,
                         proto: SessionProtocol = .ssh,
                         host: String = "10.0.0.8",
                         port: Int = 22) -> SessionConfig {
        var config = SessionConfig()
        config.name = name
        config.host = host
        config.port = port
        config.proto = proto
        return config
    }

    @Test func 未配置备用连接_不给猜测() {
        let vnc = session("Mac 桌面", proto: .vnc, port: 5900)
        let resolution = VNCFallbackResolver.resolve(for: vnc, sessions: [vnc, session("同主机 SSH")])
        #expect(resolution.session == nil)
        #expect(!resolution.isConfigured)
        #expect(!resolution.brokenLink, "没配置不等于配置坏了")
    }

    @Test func 同主机同端口也不会自动匹配() {
        // 即使列表里有一台 host 完全相同的 SSH，未显式关联就绝不采用
        let vnc = session("Mac 桌面", proto: .vnc, port: 5900)
        let ssh = session("同主机 SSH", host: "10.0.0.8")
        let resolution = VNCFallbackResolver.resolve(for: vnc, sessions: [vnc, ssh])
        #expect(resolution.session == nil, "自动按主机名匹配会把用户带到身份不明的机器")
    }

    @Test func 显式配置的SSH被采用() {
        var vnc = session("Mac 桌面", proto: .vnc, port: 5900)
        let ssh = session("跳板 SSH", host: "10.0.0.9", port: 2222)
        vnc.protoSettings.fileFallbackSessionID = ssh.id

        let resolution = VNCFallbackResolver.resolve(for: vnc, sessions: [vnc, ssh])
        #expect(resolution.session?.id == ssh.id)
        #expect(resolution.session?.proto == .ssh)
        #expect(!resolution.brokenLink)
    }

    @Test func 备用连接被删除后如实标记断链() {
        var vnc = session("Mac 桌面", proto: .vnc, port: 5900)
        vnc.protoSettings.fileFallbackSessionID = UUID()

        let resolution = VNCFallbackResolver.resolve(for: vnc, sessions: [vnc])
        #expect(resolution.session == nil)
        #expect(resolution.brokenLink, "链接指向的会话不在了，必须提示而不是静默失效")
    }

    @Test func 备用连接指向非SSH会话时不冒充SFTP() {
        var vnc = session("Mac 桌面", proto: .vnc, port: 5900)
        let anotherVNC = session("另一台 VNC", proto: .vnc, port: 5901)
        vnc.protoSettings.fileFallbackSessionID = anotherVNC.id

        let resolution = VNCFallbackResolver.resolve(for: vnc, sessions: [vnc, anotherVNC])
        #expect(resolution.session == nil)
        #expect(resolution.brokenLink)
    }

    @Test func 备用连接字段默认为空且可随配置编码往返() throws {
        var vnc = session("Mac 桌面", proto: .vnc, port: 5900)
        #expect(vnc.protoSettings.fileFallbackSessionID == nil, "默认必须是未配置，不能有隐式默认值")

        let ssh = session("构建机 SSH")
        vnc.protoSettings.fileFallbackSessionID = ssh.id
        let data = try JSONEncoder().encode(vnc)
        let decoded = try JSONDecoder().decode(SessionConfig.self, from: data)
        #expect(decoded.protoSettings.fileFallbackSessionID == ssh.id)
    }
}
