import Testing
import Foundation
@testable import TermFlow

// MARK: - 补全设备画像（v0.32.0 技术方案 §2.1 / §2.2）
//
// 覆盖测试映射：协议识别 19–21（SSH/Telnet/Serial 画像 resolve；
// 未识别 Telnet/Serial 仅历史候选）、VNC/RDP 24–25（不挂载断言）。

@Suite("设备画像·协议识别与引擎分派")
struct CompletionDeviceProfileTests {

    private func config(_ proto: SessionProtocol,
                        environment: String? = nil,
                        osName: String? = nil) -> SessionConfig {
        var config = SessionConfig()
        config.proto = proto
        if let environment { config.protoSettings.commandEnvironment = environment }
        config.osName = osName
        return config
    }

    @Test("SSH Linux（osName 实测回写）→ Shell 引擎，无网络厂商")
    func sshLinuxUsesShellEngine() {
        let profile = CompletionDeviceProfile.resolve(
            for: config(.ssh, osName: "Ubuntu 22.04 LTS"), isConnected: true)
        #expect(profile != nil)
        #expect(profile?.usesShellEngine == true)
        #expect(profile?.networkEngineVendor == nil)
        #expect(profile?.environment == .linuxPosix)
        #expect(profile?.detectionSource == .automatic)
    }

    @Test("SSH 手动指定 Cisco IOS → 网络引擎分派")
    func sshManualCisco() {
        let profile = CompletionDeviceProfile.resolve(
            for: config(.ssh, environment: "network.cisco-ios"), isConnected: true)
        #expect(profile?.networkEngineVendor == .cisco)
        #expect(profile?.environment == .ciscoIOS)
        #expect(profile?.detectionSource == .manual)
        #expect(profile?.usesShellEngine == false)
    }

    @Test("Telnet 手动指定 Huawei VRP → 网络引擎分派（网络设备经 Telnet 常见）")
    func telnetManualHuawei() {
        let profile = CompletionDeviceProfile.resolve(
            for: config(.telnet, environment: "network.huawei-vrp"), isConnected: true)
        #expect(profile?.networkEngineVendor == .huawei)
        #expect(profile?.sessionProtocol == .telnet)
    }

    @Test("Telnet/Serial 未识别 → 无网络厂商（零专属候选，仅历史候选）")
    func unidentifiedTelnetSerial() {
        let telnet = CompletionDeviceProfile.resolve(for: config(.telnet), isConnected: true)
        #expect(telnet?.networkEngineVendor == nil,
                "未识别 Telnet 不得默认设备类型——零厂商专属候选")
        #expect(telnet?.environment == .genericTerminal)
        #expect(telnet?.usesShellEngine == false,
                "未识别环境不猜 Shell——不出 Shell 命令族")

        let serial = CompletionDeviceProfile.resolve(for: config(.serial), isConnected: true)
        #expect(serial?.networkEngineVendor == nil)
    }

    @Test("Serial 手动指定 H3C Comware → 网络引擎分派")
    func serialManualH3C() {
        let profile = CompletionDeviceProfile.resolve(
            for: config(.serial, environment: "network.h3c-comware"), isConnected: true)
        #expect(profile?.networkEngineVendor == .h3c)
        #expect(profile?.sessionProtocol == .serial)
    }

    @Test("RDP → 画像 nil（本阶段不挂载补全，任务书边界）")
    func rdpNotSupported() {
        #expect(CompletionDeviceProfile.resolve(for: config(.rdp), isConnected: true) == nil)
    }

    @Test("VNC → 画像 nil（本阶段不挂载补全，任务书边界）")
    func vncNotSupported() {
        #expect(CompletionDeviceProfile.resolve(for: config(.vnc), isConnected: true) == nil)
    }

    @Test("画像与命令中心探测链判定一致（同一连接两系统不互相矛盾）")
    func consistentWithCommandCenter() {
        let cfg = config(.ssh, environment: "network.ruijie-rgos")
        let profile = CompletionDeviceProfile.resolve(for: cfg, isConnected: true)
        let center = CommandCenterContext.resolve(for: cfg, isConnected: true)
        #expect(profile?.vendor == center?.vendor)
        #expect(profile?.environment == center?.environment)
        #expect(profile?.detectionSource == center?.detectionSource)
        #expect(profile?.sessionID == center?.sessionID)
    }

    @Test("cliMode 初始为 unknown（检测器未确认前如实未识别）")
    func cliModeStartsUnknown() {
        let profile = CompletionDeviceProfile.resolve(
            for: config(.telnet, environment: "network.cisco-ios"), isConnected: true)
        #expect(profile?.cliMode == .unknown)
        // 检测器确认后由控制器回写（Phase 2 接入；画像本身可变）
        var mutable = profile
        mutable?.cliMode = .userView
        #expect(mutable?.cliMode == .userView)
    }
}
