import Foundation

// MARK: - 统一命令中心 · 事实等级投影（Phase A）
//
// 架构依据：`docs/COMMAND_CENTER_ARCHITECTURE.md` §5.1 / §5.2 / §5.3（ADR-014 / ADR-017）。
//
// 核心约束：**唯一基础上下文 = 现有 `CommandCenterContext`**。
// 本文件**不新增任何存储字段**，事实等级全部由既有字段**纯计算投影**得出。

// MARK: - 事实等级

/// 事实等级：这条信息的可信度来源
enum ContextFactLevel: String, Hashable, Sendable, CaseIterable {
    /// 用户明确指定或配置
    case observed
    /// 可靠探测结果
    case probed
    /// 推断结果
    case inferred
    /// 未知（**不是「没有值」，而是「有值但来源不可辨」**）
    case unknown

    /// 是否可用于**确定性过滤**
    ///
    /// | 等级 | 确定性过滤 | 搜索 / 排序 / 辅助提示 |
    /// |---|---|---|
    /// | `.observed` | ✅ | ✅ |
    /// | `.probed` | ✅（须满足有效性条件） | ✅ |
    /// | `.inferred` | ❌ | ✅ |
    /// | `.unknown` | ❌ | ✅（弱信号） |
    var supportsDeterministicFiltering: Bool {
        switch self {
        case .observed, .probed: return true
        case .inferred, .unknown: return false
        }
    }

    var label: String {
        switch self {
        case .observed: return "已确认"
        case .probed: return "已探测"
        case .inferred: return "推断"
        case .unknown: return "不确定"
        }
    }
}

// MARK: - 事实等级投影

/// 事实等级投影：由 `CommandCenterContext` 的现有字段**计算**得出（**不新增存储**）。
///
/// ## 「值」与「事实等级」是两个不同的轴
///
/// | | 含义 | 例 |
/// |---|---|---|
/// | **值** | `CommandCenterContext` 里那个字段当前是什么 | `context.shell == .unknown`（`ShellType.unknown`，表示没识别出 Shell） |
/// | **事实等级** | 这个值的**来源可信度** | `factLevels.shell == .unknown`（有值，但分不清是用户填的还是采集回写的） |
///
/// 两者都可能出现 `unknown`，但**意思完全不同**，**不得混用**。
struct CommandFactLevels: Hashable, Sendable {
    /// 操作系统环境
    let environment: ContextFactLevel
    /// 设备厂商
    let vendor: ContextFactLevel
    /// Shell 类型（**恒 `.unknown`**：`commandShell` 双生产者）
    let shell: ContextFactLevel
    /// CLI 模式（**条件投影**：仅「提示符已确认」时为 `.observed`，否则 `.unknown`）
    let cliMode: ContextFactLevel
    /// systemd 可用性（**恒 `.unknown`**：`commandInit` 双生产者）
    let systemd: ContextFactLevel

    // MARK: 推导

    /// 由唯一基础上下文投影事实等级（纯函数，无副作用、无缓存）
    static func project(from context: CommandCenterContext) -> CommandFactLevels {
        CommandFactLevels(
            environment: environmentLevel(of: context),
            vendor: vendorLevel(of: context),
            // 以下三项**恒为 `.unknown`**（ADR-017，第 2 轮修正）：
            // 字段值仍可读、可用于搜索 / 排序 / 辅助提示，
            // 但**不得**作为确定性过滤依据。
            shell: .unknown,
            // B3-C（ADR-023）：唯一例外 —— 提示符被动检测器**已确认**的模式是 observed 级证据。
            // 判据是 `cliModeObserved` 标记（写入方只有 `ObservedCLIModeStore`），
            // **不是**「值非 unknown」：否则将来任何写值路径都会自动获得过滤权。
            cliMode: cliModeLevel(of: context),
            systemd: .unknown
        )
    }

    /// CLI 模式等级：已确认观察 → `.observed`；其余（含值为未知 / 来源不可辨）→ `.unknown`
    ///
    /// 注意 `.inferred` **永不**在 CLI 模式上出现 —— 本字段没有任何推断来源
    /// （任务书 §5.2：禁止仅凭命令字符串猜测模式）。
    private static func cliModeLevel(of context: CommandCenterContext) -> ContextFactLevel {
        guard context.currentCLIMode != .unknown, context.cliModeObserved else { return .unknown }
        return .observed
    }

    /// 环境等级：手动指定 = `.observed`；SSH 探测 = `.probed`；其余（含通用终端）= `.unknown`
    private static func environmentLevel(of context: CommandCenterContext) -> ContextFactLevel {
        guard context.environment != .genericTerminal else { return .unknown }
        switch context.detectionSource {
        case .manual: return .observed
        case .automatic: return .probed
        case .none: return .unknown
        }
    }

    /// 厂商等级：`unknown` 厂商 → `.unknown`；手动 = `.observed`；`osName` 推导 = **`.inferred`**
    ///
    /// **关键修正**：`config.osName` 是 Linux 发行版的探测量，
    /// 它能推出「这是一台 Linux 主机」，**推不出任何网络设备厂商**，
    /// 因此该路径的厂商事实等级是 `.inferred`（不是 `.probed`）。
    private static func vendorLevel(of context: CommandCenterContext) -> ContextFactLevel {
        guard context.vendor != .unknown else { return .unknown }
        switch context.detectionSource {
        case .manual: return .observed
        case .automatic: return .inferred
        case .none: return .unknown
        }
    }

    // MARK: 使用边界（供消费者自查，**不是过滤器**）

    /// 某个维度是否可用于确定性过滤
    func permitsDeterministicFiltering(_ dimension: KeyPath<CommandFactLevels, ContextFactLevel>) -> Bool {
        self[keyPath: dimension].supportsDeterministicFiltering
    }
}
