import Foundation

/// 监控数值展示格式化
/// v0.9.1 自旧 MonitorPanelView 迁出（旧 UI 清理）；测试 MonitorTests 直接引用此处，
/// Phase 3 监控接真实数据后由工作台监控视图复用。
enum MonitorFormatting {

    /// 运行时长：1043000 秒 → "12 天 1 小时"（无小时省略；不足 1 天按 时/分）
    static func uptimeText(_ seconds: Int) -> String {
        let days = seconds / 86_400
        let hours = (seconds % 86_400) / 3_600
        let minutes = (seconds % 3_600) / 60
        if days > 0 {
            return hours > 0 ? "\(days) 天 \(hours) 小时" : "\(days) 天"
        }
        if hours > 0 { return "\(hours) 小时 \(minutes) 分" }
        return "\(minutes) 分"
    }

    /// 速率：1234.5 字节/秒 → "1.2KB/s"（B 档取整数）
    static func rateText(_ bytesPerSecond: Double) -> String {
        let units: [(Double, String)] = [
            (Double(1 << 30), "GB/s"), (Double(1 << 20), "MB/s"),
            (Double(1 << 10), "KB/s")
        ]
        for (threshold, unit) in units where bytesPerSecond >= threshold {
            return String(format: "%.1f%@", bytesPerSecond / threshold, unit)
        }
        return String(format: "%.0fB/s", bytesPerSecond)
    }

    /// 累计字节：123456789 → "117.7MB"（v0.10.0 自旧 UI 的 UInt64.displaySize 迁入）
    static func bytesText(_ bytes: UInt64) -> String {
        if bytes >= 1 << 30 { return String(format: "%.1fGB", Double(bytes) / Double(1 << 30)) }
        if bytes >= 1 << 20 { return String(format: "%.1fMB", Double(bytes) / Double(1 << 20)) }
        if bytes >= 1 << 10 { return String(format: "%.1fKB", Double(bytes) / Double(1 << 10)) }
        return "\(bytes)B"
    }
}
