import Foundation

// MARK: - SEC-B · Snippet 执行前风险确认门控
//
// 背景（`SEC-SNIPPET-IMPORT-RISK`，已勘误为「执行侧确认缺口」）：
// Snippet 的 `risk` 目前只影响**展示**（徽标），唯一真正执行入口
// `RawSessionQuickBar.run(_:)` 未做执行时确认，与预置命令路径
// （`RawSessionQuickBar.executeDirect(_:)` / `QuickCommandPanel` 直接执行）不一致。
//
// 本门控的职责：把「是否需要确认」的判断与「命令如何发送」解耦，集中在一处，
// 避免安全判断散落在执行入口里，也避免不同消费者各写一份。
//
// **明确不做的事**（SEC-B 任务书 §4.1 禁止项）：
//   - 不新增风险枚举 —— 复用 `CommandRisk`，`Decision` 只是**判定结果**，不是风险等级；
//   - 不改变 `CommandRisk` 语义 —— `requiresConfirmation` 仍是唯一判据；
//   - 不读取 `declaredRisk` —— 那是 B1-A 的**展示**字段，不参与安全判定；
//   - 不把「未标注」兜底成任何风险值 —— `nil` 与 `.readOnly` 输入不同（结果相同），
//     但代码中**不做** `risk ?? .readOnly` 这类归一，避免把两件事写成一件；
//   - 不提供任何「跳过确认」的开关 —— 普通批准 / 完全访问不是本层的概念。

enum CommandExecutionGate {

    /// 门控判定结果（**不是**风险枚举：只有「放行」与「需确认」两种形态）
    enum Decision: Equatable, Sendable {
        /// 无需确认，直接执行（未标注 / 只读 / 低 / 中风险）
        case proceed
        /// 需用户确认后才可执行（高风险）
        case confirm(riskLabel: String)
    }

    /// 纯函数：由**来源自己声明的风险**得出判定。
    ///
    /// - Parameter risk: `Snippet.risk`（`riskRaw` 为空时为 `nil`，表示「未标注」）
    /// - Returns: 未标注与非高风险 → `.proceed`；高风险 → `.confirm(riskLabel:)`
    ///
    /// 判定**只**看 `CommandRisk.requiresConfirmation`，不在本层重新定义哪些等级危险。
    static func decision(for risk: CommandRisk?) -> Decision {
        guard let risk else { return .proceed }     // 未标注：保持现有行为，不弹窗
        guard risk.requiresConfirmation else { return .proceed }
        return .confirm(riskLabel: risk.label)
    }

    /// 执行前授权：返回 `true` 才允许向终端写入任何字节。
    ///
    /// - Parameters:
    ///   - risk: 来源声明的风险（`nil` = 未标注）
    ///   - command: **将要发送的原始命令内容**（用于确认弹窗展示，不改写）
    ///   - confirm: 确认处理器（测试注入用）；`nil` = 走既有的 `HighRiskConfirmation`
    /// - Returns: 放行 / 用户确认通过 → `true`；用户取消 → `false`
    @MainActor
    static func authorize(risk: CommandRisk?,
                          command: String,
                          confirm: ((_ command: String, _ riskLabel: String) -> Bool)? = nil) -> Bool {
        switch decision(for: risk) {
        case .proceed:
            return true
        case .confirm(let riskLabel):
            // 复用既有确认机制，不新建第二套弹窗
            let handler = confirm ?? { HighRiskConfirmation.confirm(command: $0, riskLabel: $1) }
            return handler(command, riskLabel)
        }
    }

    /// 门控 + 执行：**唯一**把「确认」与「发送」串起来的入口。
    ///
    /// 三条结构性保证（不依赖调用方自觉）：
    /// 1. `execute` 只在 `authorize == true` 时被调用，**恰好一次**；
    /// 2. `authorize == false`（用户取消）时**一次都不调用** → 远端零字节；
    /// 3. 全同步、无状态、无延迟回调 → 不存在「取消后被迟到回调重新执行」的窗口。
    ///
    /// - Parameter execute: 真正写入终端的动作；入参与 `command` **逐字节相同**
    @MainActor
    @discardableResult
    static func perform(risk: CommandRisk?,
                        command: String,
                        confirm: ((_ command: String, _ riskLabel: String) -> Bool)? = nil,
                        execute: (String) -> Void) -> Bool {
        guard authorize(risk: risk, command: command, confirm: confirm) else { return false }
        execute(command)
        return true
    }
}
