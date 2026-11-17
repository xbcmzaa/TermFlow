import Testing
import Foundation
@testable import TermFlow

/// 第四阶段 A：目标服务器选择状态（纯 UI 状态，不触发探针或上下文绑定）
struct AIServerTargetTests {

    private func makeConfig(proto: SessionProtocol) -> SessionConfig {
        var config = SessionConfig()
        config.name = proto.label
        config.host = "192.0.2.10"
        config.username = "tester"
        config.proto = proto
        return config
    }

    @Test("未选择服务器")
    func unselected() {
        #expect(AIServerTargetStatus.resolve(configID: nil, config: nil,
                                             isOnline: false) == .unselected)
    }

    @Test("已选择但配置被删除")
    func missingConfiguration() {
        let status = AIServerTargetStatus.resolve(configID: UUID(), config: nil,
                                                  isOnline: true)
        #expect(status == .missingConfiguration)
    }

    @Test("SSH 未连接 / 已连接可附加（与活动标签无关）")
    func sshConnectionStates() {
        let config = makeConfig(proto: .ssh)
        #expect(AIServerTargetStatus.resolve(configID: config.id, config: config,
                                             isOnline: false) == .disconnected)
        #expect(AIServerTargetStatus.resolve(configID: config.id, config: config,
                                             isOnline: true) == .readyToAttach)
    }

    @Test("RDP / VNC 明确不支持，不通过 SSH 代采")
    func remoteDesktopUnsupported() {
        for proto in [SessionProtocol.rdp, .vnc] {
            let config = makeConfig(proto: proto)
            let status = AIServerTargetStatus.resolve(configID: config.id, config: config,
                                                      isOnline: true)
            #expect(status == .unsupportedProtocol(proto))
        }
    }

    @Test("Telnet / 串口默认不支持自动采集")
    func terminalProtocolsUnsupported() {
        for proto in [SessionProtocol.telnet, .serial] {
            let config = makeConfig(proto: proto)
            let status = AIServerTargetStatus.resolve(configID: config.id, config: config,
                                                      isOnline: true)
            #expect(status == .unsupportedProtocol(proto))
        }
    }
}
