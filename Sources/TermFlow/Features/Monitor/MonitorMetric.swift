import Foundation

/// 自定义监控面板可选指标（TF-OPS-WORKBENCH-02 §6）。
///
/// rawValue 写入 `ops_monitor_panel.metricsJSON`，与已持久化数据兼容；
/// 所有指标都来自 `MonitorSession` 的真实 SSH 采集，无值时如实返回 nil。
enum MonitorMetric: String, CaseIterable, Identifiable, Hashable, Sendable {
    case cpu
    case memory
    case swap
    case load
    case diskUsage
    case diskIO
    case network
    case processes
    case uptime

    var id: String { rawValue }

    var label: String {
        switch self {
        case .cpu: return "CPU"
        case .memory: return "内存"
        case .swap: return "Swap"
        case .load: return "负载"
        case .diskUsage: return "磁盘"
        case .diskIO: return "磁盘 I/O"
        case .network: return "网络"
        case .processes: return "进程"
        case .uptime: return "运行时长"
        }
    }

    var symbol: String {
        switch self {
        case .cpu: return "cpu"
        case .memory: return "memorychip"
        case .swap: return "arrow.left.arrow.right"
        case .load: return "gauge.with.needle"
        case .diskUsage: return "internaldrive"
        case .diskIO: return "arrow.up.arrow.down"
        case .network: return "network"
        case .processes: return "list.bullet.rectangle"
        case .uptime: return "clock"
        }
    }

    /// 面板默认指标集（与「空 metrics = 默认」语义一致）。
    static let defaultSet: [MonitorMetric] = [.cpu, .memory, .load, .diskUsage, .network]

    /// 把持久化的 rawValue 列表解析为指标；空/未知值回退到默认集。
    static func resolve(_ rawValues: [String]) -> [MonitorMetric] {
        let parsed = rawValues.compactMap(MonitorMetric.init(rawValue:))
        return parsed.isEmpty ? defaultSet : parsed
    }

    /// 指标数值（用于列表 / 对比 / 排序）；无采集值返回 nil。
    func numericValue(_ metrics: MonitorSession.Metrics) -> Double? {
        switch self {
        case .cpu: return metrics.cpuPercent
        case .memory:
            guard let used = metrics.memUsedBytes, let total = metrics.memTotalBytes, total > 0
            else { return nil }
            return Double(used) / Double(total) * 100
        case .swap:
            guard let used = metrics.swapUsedBytes, let total = metrics.swapTotalBytes, total > 0
            else { return nil }
            return Double(used) / Double(total) * 100
        case .load: return metrics.load1
        case .diskUsage: return metrics.diskUsedPercent
        case .diskIO:
            guard metrics.diskReadRate != nil || metrics.diskWriteRate != nil else { return nil }
            return (metrics.diskReadRate ?? 0) + (metrics.diskWriteRate ?? 0)
        case .network:
            guard metrics.netRxRate != nil || metrics.netTxRate != nil else { return nil }
            return (metrics.netRxRate ?? 0) + (metrics.netTxRate ?? 0)
        case .processes: return metrics.processCount.map(Double.init)
        case .uptime: return metrics.uptimeSeconds.map(Double.init)
        }
    }

    /// 指标的展示文本（百分比 / 速率 / 计数 / 时长）。
    func displayText(_ metrics: MonitorSession.Metrics) -> String {
        switch self {
        case .cpu:
            guard let value = metrics.cpuPercent else { return "—" }
            return String(format: "%.1f%%", value)
        case .memory:
            guard let value = numericValue(metrics) else { return "—" }
            return String(format: "%.1f%%", value)
        case .swap:
            guard let value = numericValue(metrics) else { return "—" }
            return String(format: "%.1f%%", value)
        case .load:
            guard let value = metrics.load1 else { return "—" }
            if let load5 = metrics.load5, let load15 = metrics.load15 {
                return String(format: "%.2f / %.2f / %.2f", value, load5, load15)
            }
            return String(format: "%.2f", value)
        case .diskUsage:
            guard let value = metrics.diskUsedPercent else { return "—" }
            return String(format: "%.1f%%", value)
        case .diskIO:
            guard let value = numericValue(metrics) else { return "—" }
            return MonitorFormatting.rateText(value)
        case .network:
            guard let value = numericValue(metrics) else { return "—" }
            return MonitorFormatting.rateText(value)
        case .processes:
            guard let value = metrics.processCount else { return "—" }
            return "\(value)"
        case .uptime:
            guard let value = metrics.uptimeSeconds else { return "—" }
            return MonitorFormatting.uptimeText(value)
        }
    }

    /// 0–100 的比例（仅百分比类指标有；用于进度条）。
    func fraction(_ metrics: MonitorSession.Metrics) -> Double? {
        switch self {
        case .cpu, .memory, .swap, .diskUsage:
            guard let value = numericValue(metrics) else { return nil }
            return min(max(value / 100, 0), 1)
        default:
            return nil
        }
    }

    /// 采集来源说明（面板必须如实标注数据来源）。
    static let dataSourceDescription = "SSH 独立采集通道（/proc、df、free、uptime）"
}
