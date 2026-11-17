import Foundation

// MARK: - 统一命令中心 · 安全信息与可用性（Phase A）
//
// 架构依据：`docs/COMMAND_CENTER_ARCHITECTURE.md` §3.3 / §3.4（ADR-008）。
//
// 三个正交维度必须分开，不得互相推断：
//   ① 风险（`CommandSafety.risk`）—— 这条命令有多危险
//   ② 可用性（`CommandAvailabilityPolicy`）—— 能不能展示 / 能不能插入
//   ③ 执行策略（`CommandExecutionPolicy`）—— 能不能被程序**自主发起**执行
//
// 「权限」（`requiredCLIMode`）与「模式可见性」（`allowedModes`）**不是安全信息**，
// 分别落在 `PresetAttributes` / `NetworkAttributes` 中（§3.3）。

// MARK: - 安全信息

/// 命令安全信息（**仅**来源无关的两项）
struct CommandSafety: Hashable, Sendable {
    /// 风险等级（沿用现有 `CommandRisk`；`.high` 时 `requiresConfirmation == true`）
    let risk: CommandRisk
    /// 输出敏感度（沿用现有 `OutputSensitivity`）
    let outputSensitivity: OutputSensitivity

    init(risk: CommandRisk, outputSensitivity: OutputSensitivity) {
        self.risk = risk
        self.outputSensitivity = outputSensitivity
    }

    /// 是否存在**风险确认义务**。
    ///
    /// 该义务**独立于执行策略**存活：无论 `CommandExecutionPolicy` 取哪个值，
    /// 只要此值为 `true`，消费者就必须走确认流程（ADR-008 子规则①）。
    var requiresConfirmation: Bool { risk.requiresConfirmation }
}

// MARK: - 可用性策略

/// 可用性策略：这条命令**能不能出现在面板里 / 能不能被插入**。
///
/// 注意：`insertAllowed` **不构成执行授权** —— 插入只是把文本放进输入行，
/// 回车与否由用户决定。执行许可由 `CommandExecutionPolicy` 与消费者自身门禁另行判定。
enum CommandAvailabilityPolicy: String, Hashable, Sendable {
    /// 仅展示，不可插入
    case displayOnly
    /// 允许插入终端（**不自动执行**）
    case insertAllowed
}

extension CommandAvailabilityPolicy {
    /// 可否插入终端（函数名与 ADR-008 的三个类型级判定一致）
    var permitsInsertion: Bool { self == .insertAllowed }
}
