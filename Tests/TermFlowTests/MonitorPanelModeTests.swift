import Testing
import AppKit
@testable import TermFlow

/// V2.0 阶段 3：右栏监控的协议隔离（验收 T04 / T06 / T07 / T08）
@Suite("监控面板协议隔离")
@MainActor
struct MonitorPanelModeTests {

    private func makeConfig(_ name: String, proto: SessionProtocol = .ssh) -> SessionConfig {
        var config = SessionConfig()
        config.name = name
        config.host = "192.0.2.10"
        config.port = proto.defaultPort ?? 22
        config.proto = proto
        return config
    }

    private func makeTerminal(_ config: SessionConfig) -> TerminalSession {
        TerminalSession(config: config, credentials: .password("p"),
                        hostKeyDecider: { _ in true })
    }

    private func makeFiles(_ config: SessionConfig) -> SFTPSession {
        SFTPSession(config: config, credentials: .password("p"),
                    hostKeyDecider: { _ in true })
    }

    private func makeRDP(_ config: SessionConfig) -> RDPNativeSession {
        RDPNativeSession(config: config, username: "u", domain: nil, password: "p",
                         fingerprint: nil, initialSize: CGSize(width: 640, height: 480),
                         deferredStart: true)
    }

    @Test("SSH 标签：只解析出自身的运行时 id 与配置 id")
    func resolvesSSH() {
        let config = makeConfig("ssh-a")
        let terminal = makeTerminal(config)
        let mode = MonitorPanelMode.resolve(activeID: terminal.id,
                                            tabs: [.terminal(terminal)])
        #expect(mode == .ssh(runtimeSessionID: terminal.id, configID: config.id))
        #expect(!mode.hidesMonitorPanel, "SSH 标签应展示右栏监控")
    }

    @Test("两个 SSH 连接各自隔离，不串用另一条连接的数据")
    func twoSSHConnectionsAreIsolated() {
        let configA = makeConfig("ssh-a")
        let configB = makeConfig("ssh-b")
        let terminalA = makeTerminal(configA)
        let terminalB = makeTerminal(configB)
        let tabs: [OpenTab] = [.terminal(terminalA), .terminal(terminalB)]

        #expect(MonitorPanelMode.resolve(activeID: terminalA.id, tabs: tabs)
                == .ssh(runtimeSessionID: terminalA.id, configID: configA.id))
        #expect(MonitorPanelMode.resolve(activeID: terminalB.id, tabs: tabs)
                == .ssh(runtimeSessionID: terminalB.id, configID: configB.id))
    }

    @Test("RDP 标签：返回协议不支持，且不携带任何 SSH 配置 id")
    func rdpIsUnsupportedAndDoesNotLeakSSH() {
        let sshConfig = makeConfig("ssh-a")
        let terminal = makeTerminal(sshConfig)
        let rdpConfig = makeConfig("rdp-a", proto: .rdp)
        let rdp = makeRDP(rdpConfig)
        defer { rdp.close() }

        let mode = MonitorPanelMode.resolve(activeID: rdp.id,
                                            tabs: [.terminal(terminal), .rdp(rdp)])
        #expect(mode == .remoteDesktop(.rdp))
        #expect(mode.hidesMonitorPanel, "RDP 标签必须整体隐藏右栏监控（不展示占位、不保留展开入口）")
        if case .ssh = mode {
            Issue.record("RDP 标签不得解析为 SSH 监控（会读取其他连接数据）")
        }
    }

    @Test("文件标签：返回文件会话模式，不进入监控链路")
    func filesIsNotMonitored() {
        let config = makeConfig("sftp-a")
        let files = makeFiles(config)
        let terminal = makeTerminal(makeConfig("ssh-a"))

        let mode = MonitorPanelMode.resolve(activeID: files.id,
                                            tabs: [.terminal(terminal), .files(files)])
        #expect(mode == .files(configID: config.id))
        #expect(!mode.hidesMonitorPanel, "文件标签仍展示右栏说明（仅 RDP 整体隐藏）")
    }

    @Test("协议切换：SSH → RDP → SSH 每次都只看当前标签，无残留")
    func switchingProtocolsHasNoResidue() {
        let config = makeConfig("ssh-a")
        let terminal = makeTerminal(config)
        let rdp = makeRDP(makeConfig("rdp-a", proto: .rdp))
        defer { rdp.close() }
        let tabs: [OpenTab] = [.terminal(terminal), .rdp(rdp)]

        #expect(MonitorPanelMode.resolve(activeID: terminal.id, tabs: tabs)
                == .ssh(runtimeSessionID: terminal.id, configID: config.id))
        #expect(MonitorPanelMode.resolve(activeID: rdp.id, tabs: tabs) == .remoteDesktop(.rdp))
        #expect(MonitorPanelMode.resolve(activeID: terminal.id, tabs: tabs)
                == .ssh(runtimeSessionID: terminal.id, configID: config.id))
    }

    @Test("VNC / Telnet / 串口标签：协议隔离，不进入 SSH 监控链路")
    func protocolTabsAreIsolated() {
        let vncModel = VNCWindowModel(config: makeConfig("vnc-a", proto: .vnc), password: "")
        let telnet = TelnetSession(config: makeConfig("telnet-a", proto: .telnet), password: nil)
        let serialConfig = makeConfig("serial-a", proto: .serial)
        let serial = SerialSession(config: serialConfig)
        let tabs: [OpenTab] = [.vnc(vncModel), .telnet(telnet), .serial(serial)]

        #expect(MonitorPanelMode.resolve(activeID: vncModel.id, tabs: tabs) == .remoteDesktop(.vnc))
        #expect(MonitorPanelMode.resolve(activeID: telnet.id, tabs: tabs) == .remoteDesktop(.telnet))
        #expect(MonitorPanelMode.resolve(activeID: serial.id, tabs: tabs) == .remoteDesktop(.serial))
        #expect(MonitorPanelMode.resolve(activeID: vncModel.id, tabs: tabs).hidesMonitorPanel,
                "远程桌面 / 终端型非 SSH 协议不得读取 SSH 监控数据")
    }

    @Test("工作区标签：标题、配置 id 与图标按协议区分")
    func protocolTabMetadata() {
        let vncModel = VNCWindowModel(config: makeConfig("vnc-a", proto: .vnc), password: "")
        let telnet = TelnetSession(config: makeConfig("telnet-a", proto: .telnet), password: nil)
        let serial = SerialSession(config: makeConfig("serial-a", proto: .serial))

        #expect(OpenTab.vnc(vncModel).title == "VNC · vnc-a")
        #expect(OpenTab.telnet(telnet).title == "Telnet · telnet-a")
        #expect(OpenTab.serial(serial).title == "串口 · serial-a")
        #expect(OpenTab.vnc(vncModel).id == vncModel.id)
        #expect(OpenTab.vnc(vncModel).configID == vncModel.config.id)
        #expect(OpenTab.vnc(vncModel).systemImage == "rectangle.on.rectangle")
        #expect(OpenTab.telnet(telnet).systemImage == "network")
        #expect(OpenTab.serial(serial).systemImage == "cable.connector")
    }

    @Test("活动标签失效或为空：返回空态，不残留上一连接")
    func missingOrStaleActiveIDIsEmpty() {
        let terminal = makeTerminal(makeConfig("ssh-a"))
        let tabs: [OpenTab] = [.terminal(terminal)]

        #expect(MonitorPanelMode.resolve(activeID: nil, tabs: tabs) == .none)
        #expect(MonitorPanelMode.resolve(activeID: UUID(), tabs: tabs) == .none)
        #expect(MonitorPanelMode.resolve(activeID: terminal.id, tabs: []) == .none)
    }
}
