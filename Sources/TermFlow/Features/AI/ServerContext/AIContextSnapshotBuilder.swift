import Foundation

// MARK: - 上下文数据项（预览与注入共用）

enum AIContextSource: String, Equatable, Sendable {
    case monitor = "Monitor"
    case independentProbe = "independent_probe"
}

/// 一条服务器只读数据及其来源、采集时间、新鲜度与有效性。
/// 预览与 Provider 注入共用同一结构，避免两套新鲜度判定。
struct AIContextPreviewItem: Identifiable, Equatable, Sendable {
    let id: String
    let title: String
    let value: String
    let source: AIContextSource
    let capturedAt: Date?
    let age: TimeInterval?
    let isStale: Bool
    let isValid: Bool
    let reason: String?
}

/// 把 Monitor 快照与独立探针快照转换为统一数据项。
/// 只读取既有数据，不触发采集，不写入 MonitorSession。
@MainActor
struct AIContextSnapshotBuilder {
    let monitor: MonitorManager

    func items(configID: UUID,
               snapshot: AIProbeSnapshot?,
               now: Date = Date()) -> [AIContextPreviewItem] {
        var items: [AIContextPreviewItem] = []
        items.append(contentsOf: monitorItems(configID: configID))
        items.append(contentsOf: probeItems(snapshot: snapshot, now: now))
        return items
    }

    // MARK: Monitor

    private func monitorItems(configID: UUID) -> [AIContextPreviewItem] {
        guard let entry = monitor.entry(for: configID) else {
            return [AIContextPreviewItem(
                id: "monitor.missing",
                title: "监控快照",
                value: "无可用监控数据",
                source: .monitor,
                capturedAt: nil,
                age: nil,
                isStale: true,
                isValid: false,
                reason: "该服务器当前没有监控会话（未打开监控或已断开）"
            )]
        }
        let freshness = entry.freshness()
        let metrics = entry.session.metrics
        let paused = freshness.isUserPaused
        let staleReason = freshness.staleReason

        return [
            monitorItem(id: "monitor.fast",
                        title: "快档指标",
                        value: fastValue(metrics),
                        tier: freshness.fast,
                        paused: paused,
                        staleReason: staleReason),
            monitorItem(id: "monitor.slow",
                        title: "慢档指标",
                        value: slowValue(metrics),
                        tier: freshness.slow,
                        paused: paused,
                        staleReason: staleReason),
            monitorItem(id: "monitor.capacity",
                        title: "容量档指标",
                        value: capacityValue(metrics),
                        tier: freshness.capacity,
                        paused: paused,
                        staleReason: staleReason)
        ]
    }

    private func monitorItem(id: String,
                             title: String,
                             value: String,
                             tier: MonitorTierFreshness,
                             paused: Bool,
                             staleReason: String?) -> AIContextPreviewItem {
        let reason = tier.invalidReason
            ?? staleReason
            ?? (paused ? "监控已暂停" : nil)
            ?? (tier.isExpired ? "已超过 AI 新鲜度阈值（\(Int(tier.staleAfter)) 秒）" : nil)
        let valid = tier.isValid && !tier.isExpired && !paused && staleReason == nil
        return AIContextPreviewItem(
            id: id,
            title: title,
            value: value,
            source: .monitor,
            capturedAt: tier.sampledAt,
            age: tier.age,
            isStale: tier.isExpired,
            isValid: valid,
            reason: valid ? nil : reason
        )
    }

    // MARK: 独立探针

    private func probeItems(snapshot: AIProbeSnapshot?, now: Date) -> [AIContextPreviewItem] {
        guard let snapshot else {
            return [AIContextPreviewItem(
                id: "probe.missing",
                title: "独立探针数据",
                value: "未获取",
                source: .independentProbe,
                capturedAt: nil,
                age: nil,
                isStale: true,
                isValid: false,
                reason: "没有可用的只读探针快照，请重新附加"
            )]
        }
        let identityTime = snapshot.groupCapturedAt[.identity]
        let identityAge = identityTime.map { now.timeIntervalSince($0) }
        let staleAfter = MonitorFreshnessPolicy.slowStaleAfter
        let identityStale = (identityAge ?? .infinity) > staleAfter

        var items: [AIContextPreviewItem] = []
        if let identity = snapshot.identity {
            var parts: [String] = []
            if let hostname = identity.hostname { parts.append(hostname) }
            if let os = identity.systemName { parts.append(os) }
            if let kernel = identity.kernelRelease { parts.append(kernel) }
            if let boot = identity.bootTime { parts.append("启动于 \(boot)") }
            items.append(AIContextPreviewItem(
                id: "probe.identity",
                title: "主机身份",
                value: parts.isEmpty ? "未提供身份字段" : parts.joined(separator: " · "),
                source: .independentProbe,
                capturedAt: identityTime,
                age: identityAge,
                isStale: identityStale,
                isValid: true,
                reason: nil
            ))
        } else {
            items.append(AIContextPreviewItem(
                id: "probe.identity",
                title: "主机身份",
                value: "未获取",
                source: .independentProbe,
                capturedAt: identityTime,
                age: identityAge,
                isStale: identityStale,
                isValid: false,
                reason: Self.probeErrorText(snapshot.errors[.identity]) ?? "探针未返回主机身份"
            ))
        }

        items.append(AIContextPreviewItem(
            id: "probe.hostkey",
            title: "Host Key 指纹",
            value: snapshot.hostKeyFingerprint ?? "未获取",
            source: .independentProbe,
            capturedAt: identityTime,
            age: identityAge,
            isStale: identityStale,
            isValid: snapshot.hostKeyFingerprint != nil,
            reason: snapshot.hostKeyFingerprint == nil ? "握手阶段未捕获到目标主机公钥" : nil
        ))

        let machineIDHash = snapshot.identity?.machineIDHash
        items.append(AIContextPreviewItem(
            id: "probe.machineid",
            title: "machine-id（仅本地）",
            value: machineIDHash == nil ? "缺失" : "已本地校验，不展示原值或哈希",
            source: .independentProbe,
            capturedAt: identityTime,
            age: identityAge,
            isStale: identityStale,
            isValid: machineIDHash != nil,
            reason: machineIDHash == nil ? "machine-id 不可用，身份降级" : "仅用于本地身份比较，不发送给 AI"
        ))

        let failedTime = snapshot.groupCapturedAt[.failedUnits]
        let failedAge = failedTime.map { now.timeIntervalSince($0) }
        items.append(failedUnitsItem(snapshot: snapshot,
                                     capturedAt: failedTime,
                                     age: failedAge,
                                     staleAfter: staleAfter))
        return items
    }

    private func failedUnitsItem(snapshot: AIProbeSnapshot,
                                 capturedAt: Date?,
                                 age: TimeInterval?,
                                 staleAfter: TimeInterval) -> AIContextPreviewItem {
        guard let failed = snapshot.failedUnits else {
            return AIContextPreviewItem(
                id: "probe.failedUnits",
                title: "失败服务（systemctl --failed）",
                value: "未获取",
                source: .independentProbe,
                capturedAt: capturedAt,
                age: age,
                isStale: (age ?? .infinity) > staleAfter,
                isValid: false,
                reason: Self.probeErrorText(snapshot.errors[.failedUnits]) ?? "探针未返回失败服务结果"
            )
        }
        let valid = failed.status == .available
        let value: String
        if failed.status == .available {
            value = failed.units.isEmpty
                ? "0 个失败服务"
                : "\(failed.units.count) 个失败服务：\(failed.units.prefix(8).joined(separator: ", "))"
        } else {
            value = "无法确认失败服务（\(failed.status.rawValue)）"
        }
        return AIContextPreviewItem(
            id: "probe.failedUnits",
            title: "失败服务（systemctl --failed）",
            value: value,
            source: .independentProbe,
            capturedAt: capturedAt,
            age: age,
            isStale: (age ?? .infinity) > staleAfter,
            isValid: valid,
            reason: valid ? failed.message : (failed.message ?? Self.failedStatusText(failed.status))
        )
    }

    // MARK: 格式化

    private func fastValue(_ metrics: MonitorSession.Metrics) -> String {
        var parts: [String] = []
        if let load = metrics.load1 { parts.append("负载 \(String(format: "%.2f", load))") }
        if let cpu = metrics.cpuPercent { parts.append("CPU \(String(format: "%.0f", cpu))%") }
        if let rx = metrics.netRxRate, let tx = metrics.netTxRate {
            parts.append("网络 ↓\(Self.byteText(rx))/s ↑\(Self.byteText(tx))/s")
        }
        return parts.isEmpty ? "暂无数据" : parts.joined(separator: " · ")
    }

    private func slowValue(_ metrics: MonitorSession.Metrics) -> String {
        var parts: [String] = []
        if let used = metrics.memUsedBytes, let total = metrics.memTotalBytes, total > 0 {
            parts.append("内存 \(Self.byteText(Double(used)))/\(Self.byteText(Double(total)))")
        }
        if let swapUsed = metrics.swapUsedBytes, let swapTotal = metrics.swapTotalBytes, swapTotal > 0 {
            parts.append("交换 \(Self.byteText(Double(swapUsed)))/\(Self.byteText(Double(swapTotal)))")
        }
        if let uptime = metrics.uptimeSeconds {
            parts.append("运行 \(Self.durationText(TimeInterval(uptime)))")
        }
        return parts.isEmpty ? "暂无数据" : parts.joined(separator: " · ")
    }

    private func capacityValue(_ metrics: MonitorSession.Metrics) -> String {
        guard !metrics.disks.isEmpty else { return "暂无数据" }
        return metrics.disks
            .map { "\($0.mount) \(String(format: "%.0f", $0.percent))%" }
            .joined(separator: " · ")
    }

    static func byteText(_ value: Double) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(value), countStyle: .memory)
    }

    static func durationText(_ seconds: TimeInterval) -> String {
        let total = Int(seconds)
        let days = total / 86_400
        let hours = (total % 86_400) / 3_600
        let minutes = (total % 3_600) / 60
        if days > 0 { return "\(days) 天 \(hours) 小时" }
        if hours > 0 { return "\(hours) 小时 \(minutes) 分钟" }
        return "\(minutes) 分钟"
    }

    static func probeErrorText(_ error: AIProbeError?) -> String? {
        guard let error else { return nil }
        switch error {
        case .connectionTimeout: return "连接超时"
        case .commandTimeout: return "命令超时"
        case .connectionFailed: return "连接失败"
        case .authenticationFailed: return "认证失败"
        case .hostKeyRejected: return "主机密钥被拒绝"
        case .missingCredential: return "缺少凭据"
        case .invalidConfiguration: return "连接配置无效"
        case .rateLimited(let retryAfter): return "触发限流，请 \(Int(ceil(retryAfter))) 秒后重试"
        case .invalidOutput: return "输出无法解析"
        case .commandFailed: return "命令执行失败"
        }
    }

    static func failedStatusText(_ status: ProbeFailedUnitsStatus) -> String {
        switch status {
        case .available: return ""
        case .unsupported: return "systemd 不可用，无法确认失败服务"
        case .permissionDenied: return "权限不足，无法确认失败服务"
        case .failed: return "查询失败，不能视为 0 个故障"
        case .timeout: return "查询超时，不能视为 0 个故障"
        }
    }
}

// MARK: - Provider 注入文本

enum AIContextPromptBuilder {

    private static let timestampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter
    }()

    /// 只根据已授权数据生成受控系统消息；不包含 machine-id 原值或哈希。
    static func systemContent(serverName: String,
                              host: String,
                              username: String,
                              port: Int,
                              hostKeyFingerprint: String?,
                              items: [AIContextPreviewItem],
                              generatedAt: Date = Date()) -> String {
        var lines: [String] = []
        lines.append("[服务器只读上下文]")
        lines.append("目标服务器：\(serverName)（\(username)@\(host):\(port)）")
        if let hostKeyFingerprint {
            lines.append("Host Key 指纹：\(hostKeyFingerprint)")
        }
        lines.append("数据来源：本机监控快照（Monitor）与独立只读探针（independent_probe）。")
        lines.append("采集时间为本机时间，年龄为本次请求时的数据年龄；已过期、无效或缺失的数据必须如实说明，不得当作实时或正常数据。")
        lines.append("该上下文不包含日志、配置文件、环境变量、凭据，也不包含 machine-id 原值或哈希。")
        lines.append("")

        for item in items {
            lines.append("## \(item.title)")
            lines.append("来源：\(item.source.rawValue)")
            lines.append("值：\(item.value)")
            lines.append(metadata(item, now: generatedAt))
            lines.append("")
        }

        lines.append("[上下文使用约束]")
        lines.append("- 只能基于以上只读数据分析，不得声称执行过任何命令或修改过服务器。")
        lines.append("- 缺失或无效的数据必须明确说明无法确认，不得推测补全，也不得把缺失当作 0。")
        lines.append("- 过期数据必须标注为过期，不得当作当前状态。")
        return lines.joined(separator: "\n")
    }

    private static func metadata(_ item: AIContextPreviewItem, now: Date) -> String {
        var parts: [String] = []
        if let capturedAt = item.capturedAt {
            parts.append("采集：\(timestampFormatter.string(from: capturedAt))")
        } else {
            parts.append("采集：未采集")
        }
        parts.append("年龄：\(ageText(item.age))")
        parts.append("新鲜度：\(item.isStale ? "已过期" : "新鲜")")
        parts.append("状态：\(item.isValid ? "有效" : "无效")")
        if let reason = item.reason, !reason.isEmpty {
            parts.append("说明：\(reason)")
        }
        return parts.joined(separator: " · ")
    }

    private static func ageText(_ age: TimeInterval?) -> String {
        guard let age else { return "未知" }
        if age < 1 { return "刚采集" }
        if age < 60 { return "\(Int(age)) 秒" }
        if age < 3_600 { return "\(Int(age / 60)) 分钟" }
        return "\(Int(age / 3_600)) 小时"
    }
}
