/// 执行策略 —— 命令在统一层中的「程序自主发起执行」许可。
///
/// ## 约束
///
/// - **禁止**声明 `Codable` / `Decodable`：
///   本策略由 `safety.risk` **计算派生**、**从不持久化**，
///   序列化能力只会凭空多出一条凭证构造路径；
/// - **禁止** `String` raw value：
///   `init(rawValue:)` 会成为第二个构造入口，与「派生是唯一合法来源」相悖；
/// - `.autoExecuteAllowed(AutoExecutionGrant)` 保留**策略表达能力**，
///   但 `AutoExecutionGrant` 是 uninhabited 枚举 → Phase A **编译期不可产出**。
///
/// ## `neverAutoExecute` 的确切语义（**不得**误读为 `neverExecute`）
///
/// `neverAutoExecute` 禁止的是
/// **「程序在没有针对该条命令的即时用户决策的情况下自主发起执行」**。
///
/// 它**不**禁止：
/// - 用户**主动发起**执行请求（如右键「直接执行」）—— 该路径仍须满足
///   来源专属门禁（如 `PresetCommand.allowsDirectExecution(context:)`）
///   **与** 风险确认义务；
/// - 用户**确认**高风险操作之后的执行 —— 该路径仍须满足
///   消费者自身的权限门禁（如 AI 的 `AIPermissionPolicy.decide(...)`）
///   **与** 统一层的风险确认义务。
///
/// 三类执行请求的完整区分见 ADR-008。
enum CommandExecutionPolicy: Hashable, Sendable {
    /// 永不自动执行 —— **禁止程序自主发起执行**（知识库来源默认）。
    ///
    /// **不等于**「永不执行」：用户主动发起、用户确认后执行**不受此策略阻断**。
    case neverAutoExecute

    /// 程序若要发起执行，**必须**先经用户确认（高风险）。
    case requireConfirmation

    /// 允许程序自主发起执行 —— **Phase A 无任何构造路径**（凭证为 uninhabited 枚举）。
    case autoExecuteAllowed(AutoExecutionGrant)
}
