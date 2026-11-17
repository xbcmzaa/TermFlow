import Foundation
import os

// MARK: - Snippet 风险字段策略（Phase B / B3-F）
//
// 架构依据：`docs/COMMAND_CENTER_DECISION_RECORD.md` **ADR-026**、
// `docs/PHASE_B_B3_AUDIT.md` §2.6 / §E-1。
//
// ## 要堵的洞
//
// `Snippet.risk` = `riskRaw.flatMap { CommandRisk(rawValue: $0) }`。
// 写入侧原本没有任何校验（`SnippetStore.write` 直接 `.text(riskRaw ?? "")`），
// 于是 `riskRaw = "danger"` 这类非法值会：
//   `risk` → nil → `CommandExecutionGate.decision(for: nil)` → `.proceed`（**不弹确认**）。
// 也就是说：**写坏一个字符串，就能让高风险命令静默绕过确认**。
//
// ## 三层处理（不迁移任何历史数据）
//
// | 层 | 行为 | 目的 |
// |---|---|---|
// | 写侧 `sanitizeForWrite` | 只放行 `nil` / 空串（→ `nil`）/ 合法 `rawValue`；非法值**不落库**并返回诊断 | 新数据不再产生坏值 |
// | 读侧 `assess` | 历史坏值**原样保留**（不迁移、不改写），判定为 `.invalid(raw)` | 可追踪「库里有坏值」，不掩盖 |
// | 执行侧 `riskForExecution` | `.invalid` → `.high`（从严），`.unspecified` → `nil`（保持既有语义） | 坏值不再等于「无需确认」 |
//
// **不改** `CommandExecutionGate`（SEC-B 回归义务）：它的判定函数仍然只看
// `CommandRisk?`。本策略只决定「喂给它什么值」——从严方向，不放松任何既有判定。

// MARK: - 判定结果

/// 风险字段的判定结果（**值 + 可信度**，与 `Snippet.risk` 的「尽力解析」互补）
enum SnippetRiskAssessment: Equatable, Sendable {
    /// 未标注（`nil` / 空串）—— 既有语义：不弹确认
    case unspecified
    /// 显式声明了合法风险等级
    case declared(CommandRisk)
    /// 有值但不是合法等级（历史坏数据）—— **不得**当作「未标注」
    case invalid(raw: String)

    /// 是否为「有值但读不懂」（历史坏数据）
    var isInvalid: Bool {
        if case .invalid = self { return true }
        return false
    }

    var label: String {
        switch self {
        case .unspecified: return "未标注"
        case .declared(let risk): return risk.label
        case .invalid: return "标注无效"
        }
    }
}

// MARK: - 策略

enum SnippetRiskPolicy {

    private static let log = Logger(subsystem: "com.termflow.mac", category: "snippet.risk")

    /// 写侧白名单。
    ///
    /// - Returns: `value` = 应落库的值（`nil` = 清空）；`rejected` = 被拒绝的原始值（非 nil 表示写入方给了非法值）
    ///
    /// 为什么「拒绝」而不是「修正为某个等级」：任何替代值都会让调用方以为写成功了，
    /// 而真实意图（用户/导入器想表达什么）已丢失。清空 + 返回诊断，
    /// 让写入方**看得见**失败，同时保证库里不会新增坏值。
    static func sanitizeForWrite(_ raw: String?) -> (value: String?, rejected: String?) {
        let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmed.isEmpty { return (nil, nil) }
        if CommandRisk(rawValue: trimmed) != nil { return (trimmed, nil) }
        log.error("拒绝非法风险值写入：\(trimmed, privacy: .public)")
        return (nil, trimmed)
    }

    /// 读侧判定：**永不改写**，只分类
    static func assess(_ raw: String?) -> SnippetRiskAssessment {
        let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmed.isEmpty { return .unspecified }
        guard let risk = CommandRisk(rawValue: trimmed) else { return .invalid(raw: trimmed) }
        return .declared(risk)
    }

    /// 执行侧应交给门控的风险值。
    ///
    /// - `.unspecified` → `nil`（既有行为：未标注不弹确认）
    /// - `.declared(x)` → `x`（既有行为）
    /// - `.invalid` → `.high`（**从严**：声明无法解读 ≠ 没有风险）
    static func riskForExecution(_ raw: String?) -> CommandRisk? {
        switch assess(raw) {
        case .unspecified: return nil
        case .declared(let risk): return risk
        case .invalid: return .high
        }
    }
}
