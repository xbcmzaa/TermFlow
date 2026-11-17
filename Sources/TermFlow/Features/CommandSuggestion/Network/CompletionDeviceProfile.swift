import Foundation

// MARK: - 补全设备画像（v0.32.0 技术方案 §2.1）
//
// 一次连接面向补全引擎的设备上下文。environment/vendor 的识别完全复用
// v0.31.1 命令中心探测链（手动指定 > SSH 实测回写 > 未识别）——补全系统
// 不重复实现探测，也不额外发任何探测命令（任务书红线）。
//
// 厂商判定红线：无法确认 → unknown，网络引擎不下发任何厂商专属候选。
// 提示符不参与厂商判定（仅作 CLI 模式证据，§2.3.3）。
//
// cliMode 由提示符被动检测器回写（Phase 2 接入）；本类型只承载状态，
// 检测逻辑在 PromptModeDetector。未确认恒 unknown（如实：未识别）。

/// 补全设备画像（会话级）
struct CompletionDeviceProfile: Equatable, Hashable, Sendable {

    let sessionProtocol: SessionProtocol
    let environment: TargetEnvironment
    let vendor: DeviceVendor
    /// 预留（探测链暂无信号，如实 nil）
    let platform: String?
    let softwareVersion: String?
    /// 当前 CLI 模式（提示符被动检测回写；未确认 unknown）
    var cliMode: CLIMode
    let sessionID: UUID?
    let isConnected: Bool
    let detectionSource: DetectionSource
    /// systemd 可用（命令中心 PID 1 实测回写；Linux Shell 引擎环境过滤用）
    let systemdAvailable: Bool

    // MARK: 引擎分派（§2.2）

    /// 该会话应使用的网络引擎厂商；nil = 不走网络引擎。
    /// 四厂商环境与厂商一一对应（network.cisco-ios ↔ cisco）——环境已唯一
    /// 确定厂商，此处为同一手动指定事实的确定性映射，不是探测或猜测。
    /// 未识别环境（genericTerminal）→ nil：零厂商专属候选。
    var networkEngineVendor: DeviceVendor? {
        guard environment.isNetworkCLI else { return nil }
        switch environment {
        case .ciscoIOS: return .cisco
        case .huaweiVRP: return .huawei
        case .h3cComware: return .h3c
        case .ruijieRGOS: return .ruijie
        default: return nil
        }
    }

    /// 是否应走 Linux Shell 引擎（现有 P1~P5 链路）
    var usesShellEngine: Bool {
        switch sessionProtocol {
        case .ssh:
            return !environment.isNetworkCLI
        case .telnet, .serial:
            // Raw 协议的 Shell 补全以 Phase A 输入重建验证结论为前提（§五 Phase B 门控）；
            // 画像层只标记环境，挂载决策在控制器
            return environment == .linuxPosix || environment == .linuxBusybox
        case .rdp, .vnc:
            return false
        }
    }

    // MARK: 解析（复用命令中心探测链）

    /// 由会话配置解析画像。
    /// 复用 CommandCenterContext.resolve 的全部识别逻辑（手动指定 > SSH 实测 > 未识别），
    /// 保证命令中心与补全系统对同一连接的判定完全一致。
    /// VNC / RDP 返回 nil（补全不挂载，§2.2 引擎分派表）——注意命令中心对 VNC
    /// 会产出桌面上下文（快捷栏需要），补全系统按自身边界自行排除。
    static func resolve(for config: SessionConfig, isConnected: Bool) -> CompletionDeviceProfile? {
        switch config.proto {
        case .rdp, .vnc:
            return nil   // 无引擎不挂载（任务书边界：VNC/RDP 不接入补全）
        case .ssh, .telnet, .serial:
            guard let center = CommandCenterContext.resolve(for: config, isConnected: isConnected) else {
                return nil
            }
            return CompletionDeviceProfile(
                sessionProtocol: center.sessionProtocol,
                environment: center.environment,
                vendor: center.vendor,
                platform: center.platform,
                softwareVersion: center.softwareVersion,
                cliMode: .unknown,          // 检测器未接入前恒 unknown；Phase 2 起由检测器回写
                sessionID: center.sessionID,
                isConnected: center.isConnected,
                detectionSource: center.detectionSource,
                systemdAvailable: center.systemdAvailable
            )
        }
    }
}
