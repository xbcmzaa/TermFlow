import Foundation

// MARK: - CLI 模式观察值旁路表（Phase B / B3-C）
//
// 架构依据：`docs/COMMAND_CENTER_DECISION_RECORD.md` **ADR-023**、
// `docs/PHASE_B_B3_AUDIT.md` §2.4。
//
// ## 解决什么问题
//
// B2 审计 G-6：`CommandCenterContext.currentCLIMode` 恒 `.unknown`，原因是 `resolve`
// 里硬编码（`CommandContext.swift:331`），而事实等级（ADR-017）又要求「值」必须有来源可信度。
// 结果：81 条网络命令里只有 41 条（模式无关）在设备会话可见。
//
// 但「模式」这个事实**其实已经存在**：网络会话的 `PromptModeDetector` 在
// 输出空闲 + 光标行尾 + **跨输出代次**连续两次稳定匹配 + 回显排除之后确认模式，
// 经 `SuggestionController` 写进补全引擎自己的 `profile.cliMode` —— 只是从来没回传。
//
// 本表就是那个「出口」：按 `SessionConfig.id` 旁路一份**已确认**模式。
//
// ## 为什么不是「推断」
//
// 写入只发生在 `PromptSampleOutcome.confirmed`（检测器的最高证据等级）。
// 本表**不接受**任何来自命令文本、命令历史、厂商默认值或补全候选的推测值 ——
// 任务书 §5.2「禁止仅凭命令字符串猜测当前 CLI 模式」。
//
// ## 生命周期
//
// - 写入：模式确认时；
// - 清除：会话断开 / 重连（`resetDetectionState`）时；
// - 存储：**纯内存**，不落盘、不进 UserDefaults —— 这是「当前会话此刻的事实」，
//   重启后必须从 unknown 重新观察（否则等于把上次会话的猜测当事实）。

/// 会话级 CLI 模式观察值（主线程使用；纯内存）
@MainActor
final class ObservedCLIModeStore {

    static let shared = ObservedCLIModeStore()

    private var modes: [UUID: CLIMode] = [:]
    /// 写入次数（诊断 / 测试用）
    private(set) var updateCount = 0

    init() {}

    // MARK: 写入

    /// 记录一次已确认的模式（`.unknown` 等价于清除）
    func update(_ mode: CLIMode, for sessionID: UUID) {
        if mode == .unknown {
            modes.removeValue(forKey: sessionID)
        } else {
            modes[sessionID] = mode
        }
        updateCount += 1
    }

    /// 清除某会话的观察值（断开 / 重连 / 视图销毁）
    func clear(sessionID: UUID) {
        modes.removeValue(forKey: sessionID)
    }

    // MARK: 读取

    /// 某会话当前观察到的模式（未观察到 → `.unknown`，**不猜**）
    func mode(for sessionID: UUID?) -> CLIMode {
        guard let sessionID else { return .unknown }
        return modes[sessionID] ?? .unknown
    }

    /// 当前有观察值的会话数（诊断 / 测试用）
    var observedSessionCount: Int { modes.count }

    // MARK: 上下文叠加

    /// 把观察值叠加到上下文上（**唯一**允许写入 `currentCLIMode` 的生产路径）。
    ///
    /// 三道限制：
    /// 1. 只对**网络设备 CLI 环境**生效（Linux / 桌面 / 通用终端没有 CLI 模式概念）；
    /// 2. 观察值为 `.unknown` 时**不改**上下文（保持 `.unknown` + `cliModeObserved == false`）；
    /// 3. 只写 `currentCLIMode` / `cliModeObserved` 两个字段，其余字段逐项保持原值。
    func apply(to context: CommandCenterContext?, sessionID: UUID?) -> CommandCenterContext? {
        guard var context else { return nil }
        guard context.environment.isNetworkCLI else { return context }
        let observed = mode(for: sessionID)
        guard observed != .unknown else {
            // 明确复位：调用方可能拿到上一轮构造出的带值上下文
            context.currentCLIMode = .unknown
            context.cliModeObserved = false
            return context
        }
        context.currentCLIMode = observed
        context.cliModeObserved = true
        return context
    }
}
