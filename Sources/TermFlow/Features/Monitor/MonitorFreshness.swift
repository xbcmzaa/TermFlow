import Foundation

/// 监控采集档位（与 MonitorSession 的 fast / slow / capacity 分段一致）
enum MonitorTier: String, CaseIterable, Sendable {
    case fast
    case slow
    case capacity
}

/// 单个档位的只读新鲜度信息。
/// `isValid` 表示该档位是否有可用数据；`isExpired` 表示是否超过 AI 使用的过期阈值。
struct MonitorTierFreshness: Equatable, Sendable {
    let tier: MonitorTier
    /// 由单调时钟年龄换算的采集时刻；从未采集时为 nil
    let sampledAt: Date?
    /// 数据年龄（秒）；从未采集时为 nil
    let age: TimeInterval?
    /// 当前档位的 AI 过期阈值（秒）
    let staleAfter: TimeInterval
    /// 是否有该档位的数据
    let isValid: Bool
    /// 是否已超过 AI 过期阈值（无数据时也为 true）
    let isExpired: Bool
    /// 无法使用的原因（无数据 / 字段缺失）
    let invalidReason: String?
}

/// MonitorSession 的分档新鲜度快照（不含暂停/Stale 等条目级状态）
struct MonitorSessionFreshness: Equatable, Sendable {
    let fast: MonitorTierFreshness
    let slow: MonitorTierFreshness
    let capacity: MonitorTierFreshness
}

/// MonitorEntry 的分档新鲜度快照（含监控条目级状态）
struct MonitorFreshnessSnapshot: Equatable, Sendable {
    let fast: MonitorTierFreshness
    let slow: MonitorTierFreshness
    let capacity: MonitorTierFreshness
    let phaseConnected: Bool
    let isUserPaused: Bool
    let staleReason: String?
}

/// AI 数据新鲜度阈值策略。
/// 注意：这些阈值只用于 AI 判断，不参与 MonitorSession 的采集周期。
enum MonitorFreshnessPolicy {
    /// 快档基础阈值
    static let fastBaseStaleAfter: TimeInterval = 5
    /// 慢档阈值
    static let slowStaleAfter: TimeInterval = 60
    /// 容量档阈值
    static let capacityStaleAfter: TimeInterval = 300

    /// 快档动态阈值：至少 5 秒；监控间隔较长时按 2 倍间隔放宽，
    /// 避免 10 秒采集间隔下每轮都被判定为过期。
    static func fastStaleAfter(monitorInterval: TimeInterval) -> TimeInterval {
        max(fastBaseStaleAfter, max(0, monitorInterval) * 2)
    }
}

extension Duration {
    /// 转为秒；用于只读新鲜度计算，不参与采集时序。
    var timeIntervalSeconds: TimeInterval {
        let components = components
        return Double(components.seconds) + Double(components.attoseconds) / 1e18
    }
}
