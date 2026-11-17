import Foundation

// MARK: - Phase B 门控挂载（v0.32.0 技术方案 §2.6 两阶段门 + 验收补充审计修订）
//
// Phase A（RawInputReconstructionProbeTests 十类场景）已证：正常回显/多 token/
// Backspace/Delete/ANSI 重绘/快速连续输入可靠；密码态/分页/粘贴执行/折行保守不出；
// 半双工混叠由引擎树走查兜底。
//
// **Telnet 与 Serial 采用不同启用策略（验收补充要求）**：
//
//   Telnet（全双工）：
//     - 设备回显与用户输入严格顺序对应（TCP 全双工无本地/远端交错混叠）；
//     - network.* 环境 → 挂载实时补全（Phase A 场景①~⑩ 覆盖的正是这类字节流）。
//
//   Serial（半双工，默认禁用）：
//     - 半双工线路存在设备输出与回显不可分离的混叠（Phase A ⑦ 已如实承认：
//       重建可能被污染——树走查零匹配只保证「不产生错误候选」，**不等于输入重建可靠**）；
//     - 9600 波特率慢回显（字符间 > 150ms 输出守卫窗口）尚未完成实机验证，
//       守卫时序与回显分段行为在真实串口上不可预知；
//     - → **默认不挂载任何实时补全**（键盘 100% 直通，零补全注入）；
//       用户如需实验性使用，在会话编辑器「串口连接」卡片显式开启
//       「终端补全（实验性）」（ProtocolSettings.serialCommandSuggestionEnabled = true）。
//       该开关不会绕过 network.* 环境判定——非网络环境的串口会话始终不挂载。
//
// 其他环境（linux.* / 未识别）一律不挂载（不猜测输入内容；键盘完全直通）。
// 任务书边界：VNC/RDP 不挂载（CompletionDeviceProfile.resolve 恒 nil）。
//
// 对原有串口行为零影响（验收补充要求）：默认禁用时 RawTerminalSurface 不接线
// （view.suggestionController = nil）——keyDown 全部直通 super，补全层零字节注入；
// 串口输入/发送/历史命令/连接行为不经本文件任何代码。

/// Raw（Telnet/Serial）会话补全挂载门控
enum RawSuggestionController {

    /// 按设备画像与协议判定是否允许挂载实时补全（Phase A → Phase B 门控落点）。
    ///
    /// 门控只看**环境与协议**：视图创建早于连接（makeNSView 时会话多为「连接中」），
    /// 连接状态由会话适配器 isConnected 在 refresh 守卫挡住——未连接时挂载
    /// 预接线、候选自然不出。
    /// - Returns: true = 挂载；false = 不挂载（不接线，键盘 100% 直通）
    @MainActor
    static func isEligible(config: SessionConfig) -> Bool {
        guard let profile = CompletionDeviceProfile.resolve(for: config, isConnected: true),
              profile.networkEngineVendor != nil else { return false }
        switch config.proto {
        case .telnet:
            // 全双工回显：Phase A 十类场景覆盖范围内，默认挂载
            return true
        case .serial:
            // 半双工混叠 / 慢回显未实机验证：默认禁用，仅显式手动启用（实验性）
            return config.protoSettings.serialCommandSuggestionEnabled == true
        default:
            return false
        }
    }
}