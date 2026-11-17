import Foundation
import Combine
import UserNotifications

// MARK: - 规则告警引擎（Phase 8C）
//
// 分工：
// - 规则引擎判定「是否异常」（可复算、可追溯）；
// - AI 只解释异常，不修改告警事实；
// - 告警有完整生命周期，持久化后应用重启可恢复。
// 系统通知不可用时，告警记录与告警中心仍然工作。

@MainActor
final class AlertEngine: ObservableObject {

    @Published private(set) var activeEvents: [OpsAlertEvent] = []
    @Published private(set) var recentEvents: [OpsAlertEvent] = []
    @Published private(set) var rules: [OpsAlertRule]

    private let repository: OpsRepository?
    private let defaults: UserDefaults
    private static let rulesKey = "termflow.ops.alertRules.v1"

    /// 规则条件首次满足的时间（用于持续时间判断）
    private var pendingSince: [String: Date] = [:]
    /// 最近一次恢复/关闭时间（用于抑制短时抖动重复告警）
    private var lastResolvedAt: [String: Date] = [:]
    /// 已通知过的事件（避免持续异常每次评估都重复通知）
    private var notifiedEventIDs: Set<UUID> = []

    /// 发布通知（应用内/系统）；不可用时不影响记录
    var onNotify: ((OpsAlertEvent) -> Void)?

    init(repository: OpsRepository?, defaults: UserDefaults = .standard) {
        self.repository = repository
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.rulesKey),
           let stored = try? JSONDecoder().decode([OpsAlertRule].self, from: data),
           !stored.isEmpty {
            rules = stored
        } else {
            rules = OpsAlertRule.defaults
        }
        recentEvents = repository?.recentAlerts(limit: 300) ?? []
        activeEvents = recentEvents.filter { $0.state.isActive }
        for event in activeEvents {
            lastResolvedAt[event.dedupKey] = event.recoveredAt ?? event.closedAt
        }
    }

    // MARK: - 规则配置

    func updateRules(_ newRules: [OpsAlertRule]) {
        rules = newRules
        if let data = try? JSONEncoder().encode(newRules) {
            defaults.set(data, forKey: Self.rulesKey)
        }
    }

    func resetRules() {
        updateRules(OpsAlertRule.defaults)
    }

    func rule(id: String) -> OpsAlertRule? {
        rules.first { $0.id == id }
    }

    // MARK: - 指标评估

    /// 新样本进入后评估所有基于指标的规则。
    func ingest(sample: OpsMetricSample,
                configName: String,
                history: [OpsMetricSample],
                now: Date = Date()) {
        for rule in rules where rule.enabled {
            switch rule.kind {
            case .disk:
                let disks = sample.disks
                if disks.isEmpty, let percent = sample.diskUsedPercent {
                    evaluate(key: "\(sample.configID.uuidString)|\(rule.id)|/",
                             rule: rule,
                             triggered: percent >= rule.threshold,
                             configID: sample.configID,
                             configName: configName,
                             title: rule.severity == .critical ? "磁盘空间严重不足" : "磁盘空间不足",
                             detail: String(format: "磁盘使用率 %.1f%%，阈值 %.1f%%。", percent, rule.threshold),
                             evidence: [OpsEvidence(kind: .realtime, metric: "磁盘使用率",
                                                    value: String(format: "%.1f%%", percent),
                                                    observedAt: sample.collectedAt,
                                                    source: "SSH 监控采集（df）", confidence: 1.0)],
                             now: now)
                } else {
                    for disk in disks {
                        evaluate(key: "\(sample.configID.uuidString)|\(rule.id)|\(disk.mount)",
                                 rule: rule,
                                 triggered: disk.percent >= rule.threshold,
                                 configID: sample.configID,
                                 configName: configName,
                                 title: "磁盘空间\(rule.severity == .critical ? "严重不足" : "不足")",
                                 detail: String(format: "挂载点 %@ 使用率 %.1f%%（阈值 %.1f%%）。",
                                                disk.mount, disk.percent, rule.threshold),
                                 evidence: [OpsEvidence(kind: .realtime,
                                                        metric: "磁盘 \(disk.mount)",
                                                        value: String(format: "%.1f%%（%@ / %@）",
                                                                      disk.percent,
                                                                      OpsHealthAnalyzer.formatBytes(disk.usedBytes),
                                                                      OpsHealthAnalyzer.formatBytes(disk.totalBytes)),
                                                        observedAt: sample.collectedAt,
                                                        source: "SSH 监控采集（df）", confidence: 1.0)],
                                 now: now)
                    }
                }

            case .cpu:
                if let cpu = sample.cpuPercent {
                    evaluate(key: "\(sample.configID.uuidString)|\(rule.id)",
                             rule: rule,
                             triggered: cpu >= rule.threshold,
                             configID: sample.configID,
                             configName: configName,
                             title: "CPU 持续高负载",
                             detail: String(format: "CPU 使用率 %.1f%%，阈值 %.1f%%。", cpu, rule.threshold),
                             evidence: [OpsEvidence(kind: .realtime, metric: "CPU 使用率",
                                                    value: String(format: "%.1f%%", cpu),
                                                    observedAt: sample.collectedAt,
                                                    source: "SSH 监控采集（/proc/stat）",
                                                    confidence: 1.0)],
                             now: now)
                }

            case .load:
                if let load = sample.load1 {
                    evaluate(key: "\(sample.configID.uuidString)|\(rule.id)",
                             rule: rule,
                             triggered: load >= rule.threshold,
                             configID: sample.configID,
                             configName: configName,
                             title: "系统负载过高",
                             detail: String(format: "1 分钟负载 %.2f，阈值 %.2f。", load, rule.threshold),
                             evidence: [OpsEvidence(kind: .realtime, metric: "系统负载",
                                                    value: String(format: "%.2f", load),
                                                    observedAt: sample.collectedAt,
                                                    source: "SSH 监控采集（/proc/loadavg）",
                                                    confidence: 1.0)],
                             now: now)
                }

            case .memoryGrowth:
                if let growth = memoryGrowth(history: history, now: now) {
                    evaluate(key: "\(sample.configID.uuidString)|\(rule.id)",
                             rule: rule,
                             triggered: growth >= rule.threshold,
                             configID: sample.configID,
                             configName: configName,
                             title: "内存持续增长",
                             detail: String(format: "30 分钟内存使用率上升 %.1f 个百分点，阈值 %.1f。", growth, rule.threshold),
                             evidence: [OpsEvidence(kind: .history, metric: "内存 30 分钟增长",
                                                    value: String(format: "+%.1f 个百分点", growth),
                                                    observedAt: now, source: "历史指标对比",
                                                    confidence: 0.85)],
                             now: now)
                }

            case .network:
                let errors = (sample.netRxErrors ?? 0) + (sample.netTxErrors ?? 0)
                let rate = networkErrorRate(history: history, current: errors)
                evaluate(key: "\(sample.configID.uuidString)|\(rule.id)",
                         rule: rule,
                         triggered: Double(errors) >= rule.threshold,
                         configID: sample.configID,
                         configName: configName,
                         title: "网络错误计数异常",
                         detail: "网卡累计错误/丢弃 \(errors)（最近一轮新增 \(rate)）。",
                         evidence: [OpsEvidence(kind: .realtime, metric: "网卡错误计数",
                                                value: "\(errors)", observedAt: sample.collectedAt,
                                                source: "SSH 监控采集（/proc/net/dev）",
                                                confidence: 1.0)],
                         now: now)

            case .suddenChange:
                if let previous = history.last {
                    let deltas: [(String, Double)] = [
                        ("CPU", abs((sample.cpuPercent ?? 0) - (previous.cpuPercent ?? 0))),
                        ("内存", abs((sample.memPercent ?? 0) - (previous.memPercent ?? 0))),
                        ("磁盘", abs((sample.maxDiskPercent ?? 0) - (previous.maxDiskPercent ?? 0)))
                    ]
                    if let largest = deltas.max(by: { $0.1 < $1.1 }) {
                        pendingSince["\(sample.configID.uuidString)|\(rule.id)"] =
                            pendingSince["\(sample.configID.uuidString)|\(rule.id)"] ?? now
                        evaluate(key: "\(sample.configID.uuidString)|\(rule.id)",
                                 rule: rule,
                                 triggered: largest.1 >= rule.threshold,
                                 configID: sample.configID,
                                 configName: configName,
                                 title: "资源使用突然变化",
                                 detail: String(format: "%@ 使用率在最近一轮变化 %.1f 个百分点（阈值 %.1f）。",
                                                largest.0, largest.1, rule.threshold),
                                 evidence: [
                                    OpsEvidence(kind: .realtime, metric: "\(largest.0) 使用率",
                                                value: String(format: "%.1f%%", largest.0 == "CPU"
                                                              ? (sample.cpuPercent ?? 0)
                                                              : (largest.0 == "内存" ? (sample.memPercent ?? 0)
                                                                 : (sample.maxDiskPercent ?? 0))),
                                                observedAt: sample.collectedAt,
                                                source: "SSH 监控采集", confidence: 0.9),
                                    OpsEvidence(kind: .history, metric: "上一轮变化幅度",
                                                value: String(format: "%.1f 个百分点", largest.1),
                                                observedAt: previous.collectedAt,
                                                source: "历史指标对比", confidence: 0.85)
                                 ],
                                 now: now)
                    }
                }

            case .serviceDown, .serviceRestart, .certificate, .staleData,
                 .processMissing, .custom:
                break
            }
        }

        // 数据恢复新鲜后自动恢复 stale 告警
        let staleKey = "\(sample.configID.uuidString)|stale"
        if activeEvents.contains(where: { $0.dedupKey == staleKey }) {
            resolve(key: staleKey, now: now, detail: "监控数据已恢复更新。")
        }
    }

    /// 检查「监控数据长时间失效」。由维护定时器调用。
    func checkStale(monitored: [UUID: (name: String, lastSampleAt: Date?)],
                    now: Date = Date()) {
        guard let rule = rules.first(where: { $0.kind == .staleData && $0.enabled }) else { return }
        for (configID, info) in monitored {
            let key = "\(configID.uuidString)|stale"
            guard let last = info.lastSampleAt else { continue }
            let age = now.timeIntervalSince(last)
            evaluate(key: key,
                     rule: rule,
                     triggered: age >= rule.threshold,
                     configID: configID,
                     configName: info.name,
                     title: "监控数据长时间未更新",
                     detail: String(format: "最近一次指标采集距今 %.0f 秒（阈值 %.0f 秒）。", age, rule.threshold),
                     evidence: [OpsEvidence(kind: .realtime, metric: "最后采集时间",
                                            value: OpsHealthAnalyzer.timeFormatter.string(from: last),
                                            observedAt: now, source: "监控采集时间戳",
                                            confidence: 1.0)],
                     now: now)
        }
    }

    // MARK: - 服务 / 证书

    func reportServiceCheck(configID: UUID,
                            configName: String,
                            unit: String,
                            isActive: Bool,
                            restartCount: Int,
                            output: String,
                            now: Date = Date()) {
        let downRule = rules.first { $0.kind == .serviceDown && $0.enabled }
        if let downRule {
            evaluate(key: "\(configID.uuidString)|service|\(unit)|down",
                     rule: downRule,
                     triggered: !isActive,
                     configID: configID,
                     configName: configName,
                     title: "服务未运行：\(unit)",
                     detail: isActive ? "服务 \(unit) 运行正常。" : "服务 \(unit) 未处于 active 状态。",
                     evidence: [OpsEvidence(kind: .realtime, metric: "systemctl is-active \(unit)",
                                            value: isActive ? "active" : "inactive",
                                            observedAt: now, source: "SSH 服务检查",
                                            confidence: 1.0),
                                OpsEvidence(kind: .realtime, metric: "检查输出",
                                            value: String(output.prefix(300)),
                                            observedAt: now, source: "SSH 服务检查",
                                            confidence: 0.9)],
                     now: now)
        }
        let restartRule = rules.first { $0.kind == .serviceRestart && $0.enabled }
        if let restartRule, restartCount >= Int(restartRule.threshold) {
            evaluate(key: "\(configID.uuidString)|service|\(unit)|restart",
                     rule: restartRule,
                     triggered: true,
                     configID: configID,
                     configName: configName,
                     title: "服务频繁重启：\(unit)",
                     detail: "服务 \(unit) 重启次数 \(restartCount)，阈值 \(Int(restartRule.threshold))。",
                     evidence: [OpsEvidence(kind: .realtime, metric: "重启次数",
                                            value: "\(restartCount)", observedAt: now,
                                            source: "SSH 服务检查", confidence: 0.9)],
                     now: now)
        }
    }

    func reportProcessCheck(configID: UUID,
                            configName: String,
                            process: String,
                            running: Bool,
                            output: String,
                            now: Date = Date()) {
        guard let rule = rules.first(where: { $0.kind == .processMissing && $0.enabled }) else { return }
        evaluate(key: "\(configID.uuidString)|process|\(process)",
                 rule: rule,
                 triggered: !running,
                 configID: configID,
                 configName: configName,
                 title: "关键进程未运行：\(process)",
                 detail: running ? "进程 \(process) 正在运行。" : "未检测到进程 \(process)。",
                 evidence: [OpsEvidence(kind: .realtime, metric: "pgrep -x \(process)",
                                        value: running ? "running" : "missing",
                                        observedAt: now, source: "SSH 进程检查",
                                        confidence: 1.0),
                            OpsEvidence(kind: .realtime, metric: "检查输出",
                                        value: String(output.prefix(300)),
                                        observedAt: now, source: "SSH 进程检查",
                                        confidence: 0.9)],
                 now: now)
    }

    func reportCertificate(configID: UUID,                           configName: String,
                           subject: String,
                           expiresAt: Date,
                           now: Date = Date()) {
        guard let rule = rules.first(where: { $0.kind == .certificate && $0.enabled }) else { return }
        let days = expiresAt.timeIntervalSince(now) / 86_400
        evaluate(key: "\(configID.uuidString)|cert|\(subject)",
                 rule: rule,
                 triggered: days <= rule.threshold,
                 configID: configID,
                 configName: configName,
                 title: days < 0 ? "证书已过期" : "证书即将到期",
                 detail: String(format: "%@ 剩余 %.1f 天（阈值 %.0f 天）。", subject, days, rule.threshold),
                 evidence: [OpsEvidence(kind: .realtime, metric: "证书到期时间",
                                        value: OpsHealthAnalyzer.timeFormatter.string(from: expiresAt),
                                        observedAt: now, source: "SSH 证书检查",
                                        confidence: 1.0)],
                 now: now)
    }

    // MARK: - 用户操作

    func acknowledge(_ id: UUID, now: Date = Date()) {
        guard var event = event(id: id), event.state.isActive else { return }
        event.state = .acknowledged
        event.acknowledgedAt = now
        persist(event)
    }

    func ignore(_ id: UUID, hours: Double = 4, now: Date = Date()) {
        guard var event = event(id: id), event.state.isActive else { return }
        event.state = .ignored
        event.ignoredUntil = now.addingTimeInterval(max(1, hours) * 3_600)
        persist(event)
    }

    func close(_ id: UUID, now: Date = Date()) {
        guard var event = event(id: id) else { return }
        event.state = .closed
        event.closedAt = now
        persist(event)
        lastResolvedAt[event.dedupKey] = now
    }

    /// 回收已恢复较久的告警（避免历史无限增长）
    func autoCloseRecovered(olderThan: TimeInterval = 24 * 3600, now: Date = Date()) {
        for var event in recentEvents where event.state == .recovered {
            guard let recoveredAt = event.recoveredAt,
                  now.timeIntervalSince(recoveredAt) >= olderThan else { continue }
            event.state = .closed
            event.closedAt = now
            persist(event)
        }
    }

    func event(id: UUID) -> OpsAlertEvent? {
        activeEvents.first { $0.id == id } ?? recentEvents.first { $0.id == id }
    }

    func events(configID: UUID?) -> [OpsAlertEvent] {
        guard let configID else { return recentEvents }
        return recentEvents.filter { $0.configID == configID }
    }

    // MARK: - 内部

    private func evaluate(key: String,
                          rule: OpsAlertRule,
                          triggered: Bool,
                          configID: UUID,
                          configName: String,
                          title: String,
                          detail: String,
                          evidence: [OpsEvidence],
                          now: Date) {
        if triggered {
            let since = pendingSince[key] ?? now
            if pendingSince[key] == nil { pendingSince[key] = now }
            guard now.timeIntervalSince(since) >= rule.durationSeconds else { return }
            if let resolvedAt = lastResolvedAt[key],
               now.timeIntervalSince(resolvedAt) < rule.suppressSeconds {
                return
            }
            fire(key: key, rule: rule, configID: configID, configName: configName,
                 title: title, detail: detail, evidence: evidence, now: now)
        } else {
            pendingSince[key] = nil
            if activeEvents.contains(where: { $0.dedupKey == key }) {
                resolve(key: key, now: now, detail: "指标已恢复：" + title)
            }
        }
    }

    private func fire(key: String,
                      rule: OpsAlertRule,
                      configID: UUID,
                      configName: String,
                      title: String,
                      detail: String,
                      evidence: [OpsEvidence],
                      now: Date) {
        if var existing = activeEvents.first(where: { $0.dedupKey == key }) {
            existing.lastSeenAt = now
            existing.evidence = evidence
            existing.detail = detail
            existing.severity = rule.severity
            // 用户忽略到期后重新视为异常（仍需人工处理）
            if existing.state == .ignored, let until = existing.ignoredUntil, now >= until {
                existing.state = .firing
                existing.ignoredUntil = nil
                notifiedEventIDs.remove(existing.id)
            }
            persist(existing)
            notifyIfNeeded(existing)
            return
        }

        let event = OpsAlertEvent(
            id: UUID(),
            configID: configID,
            configName: configName,
            ruleID: rule.id,
            kind: rule.kind,
            severity: rule.severity,
            state: .firing,
            title: title,
            detail: detail,
            dedupKey: key,
            evidence: evidence,
            firstSeenAt: now,
            lastSeenAt: now,
            acknowledgedAt: nil,
            ignoredUntil: nil,
            recoveredAt: nil,
            closedAt: nil
        )
        activeEvents.insert(event, at: 0)
        recentEvents.insert(event, at: 0)
        if recentEvents.count > 300 { recentEvents.removeLast(recentEvents.count - 300) }
        persist(event)
        notifyIfNeeded(event)
    }

    private func resolve(key: String, now: Date, detail: String) {
        guard let index = activeEvents.firstIndex(where: { $0.dedupKey == key }) else { return }
        var event = activeEvents.remove(at: index)
        event.state = .recovered
        event.recoveredAt = now
        event.lastSeenAt = now
        event.detail += "\n" + detail
        lastResolvedAt[key] = now
        pendingSince[key] = nil
        persist(event)
    }

    private func persist(_ event: OpsAlertEvent) {
        try? repository?.upsertAlert(event)
        if let index = recentEvents.firstIndex(where: { $0.id == event.id }) {
            recentEvents[index] = event
        } else {
            recentEvents.insert(event, at: 0)
        }
        if event.state.isActive {
            if let index = activeEvents.firstIndex(where: { $0.id == event.id }) {
                activeEvents[index] = event
            } else {
                activeEvents.insert(event, at: 0)
            }
        } else {
            activeEvents.removeAll { $0.id == event.id }
        }
        objectWillChange.send()
    }

    private func notifyIfNeeded(_ event: OpsAlertEvent) {
        guard !notifiedEventIDs.contains(event.id) else { return }
        notifiedEventIDs.insert(event.id)
        onNotify?(event)
    }

    private func memoryGrowth(history: [OpsMetricSample], now: Date) -> Double? {
        let window: TimeInterval = 30 * 60
        let points = history
            .filter { $0.memPercent != nil }
            .filter { now.timeIntervalSince($0.collectedAt) <= window * 2 }
            .sorted { $0.collectedAt < $1.collectedAt }
        guard points.count >= 3 else { return nil }
        let recent = points.filter { now.timeIntervalSince($0.collectedAt) <= window }
        let older = points.filter { now.timeIntervalSince($0.collectedAt) > window }
        guard let newValue = recent.last?.memPercent else { return nil }
        guard let baseline = older.first?.memPercent ?? points.first?.memPercent else { return nil }
        return newValue - baseline
    }

    private func networkErrorRate(history: [OpsMetricSample], current: UInt64) -> UInt64 {
        guard let previous = history.last(where: { ($0.netRxErrors != nil || $0.netTxErrors != nil) }),
              let previousValue = combinedErrors(previous) else { return 0 }
        return current >= previousValue ? current - previousValue : 0
    }

    private func combinedErrors(_ sample: OpsMetricSample) -> UInt64? {
        guard let rx = sample.netRxErrors, let tx = sample.netTxErrors else { return nil }
        return rx + tx
    }
}

// MARK: - 系统通知（权限缺失不影响告警记录）

@MainActor
final class OpsNotificationCenter {

    static let shared = OpsNotificationCenter()
    private var authorized = false
    private var requested = false

    private init() {}

    func requestAuthorizationIfNeeded() {
        guard !requested else { return }
        requested = true
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { [weak self] granted, _ in
            Task { @MainActor in self?.authorized = granted }
        }
    }

    func deliver(_ event: OpsAlertEvent) {
        deliver(title: "\(event.severity.label)：\(event.configName)",
                body: event.title + "\n" + event.detail,
                critical: event.severity == .critical)
    }

    func deliver(title: String, body: String, critical: Bool = false) {
        requestAuthorizationIfNeeded()
        guard authorized else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = critical ? .defaultCritical : .default
        let request = UNNotificationRequest(identifier: "termflow.ops.\(UUID().uuidString)",
                                            content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }
}
