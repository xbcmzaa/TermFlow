import Foundation
import Combine

// MARK: - 监控历史与数据生命周期（Phase 8A/8C）
//
// 采集：直接读取 MonitorManager 已建立的监控连接（不额外增加 SSH 连接）。
// 存储：原始采样 24h；60s 聚合 7d；1h 聚合 90d；1d 聚合 400d（可配置）。
// 维护：聚合、过期清理、容量监控、清理日志；历史数据不会无限增长。

@MainActor
final class MonitorHistoryService: ObservableObject {

    @Published private(set) var retention: OpsRetentionConfig
    @Published private(set) var stats: OpsDatabaseStats?
    @Published private(set) var storageWarning: String?
    @Published private(set) var lastMaintenanceAt: Date?
    @Published private(set) var maintenanceLogs: [OpsMaintenanceLog] = []
    @Published private(set) var lastCollectedAt: [UUID: Date] = [:]

    private let repository: OpsRepository?
    private weak var monitor: MonitorManager?
    private let alerts: AlertEngine?
    private let defaults: UserDefaults
    private static let retentionKey = "termflow.ops.retention.v1"

    private var timer: Timer?
    private var maintenanceTimer: Timer?
    private var staleTimer: Timer?
    private var recordedAt: [UUID: Date] = [:]
    private var knownConfigs: [UUID: String] = [:]
    private var cancellable: AnyCancellable?

    private static let minuteBucket = 60
    private static let hourBucket = 3_600
    private static let dayBucket = 86_400

    init(repository: OpsRepository?,
         monitor: MonitorManager?,
         alerts: AlertEngine?,
         defaults: UserDefaults = .standard) {
        self.repository = repository
        self.monitor = monitor
        self.alerts = alerts
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.retentionKey),
           let stored = try? JSONDecoder().decode(OpsRetentionConfig.self, from: data) {
            retention = stored
        } else {
            retention = .defaults
        }
    }

    func start() {
        guard timer == nil else { return }
        // 每 5 秒对账一次；只在 lastUpdated 变化时落库（不会重复写同样数据）
        timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.collectTick() }
        }
        staleTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.staleTick() }
        }
        maintenanceTimer = Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.rollupTick()
                self?.retentionTick()
            }
        }
        collectTick()
        maintenanceLogs = repository?.maintenanceLogs(limit: 20) ?? []
        refreshStats()
    }

    func stop() {
        timer?.invalidate(); timer = nil
        staleTimer?.invalidate(); staleTimer = nil
        maintenanceTimer?.invalidate(); maintenanceTimer = nil
    }

    func updateRetention(_ config: OpsRetentionConfig) {
        retention = config
        if let data = try? JSONEncoder().encode(config) {
            defaults.set(data, forKey: Self.retentionKey)
        }
        retentionTick()
        refreshStats()
    }

    func refreshStats() {
        stats = repository?.databaseStats()
        guard let stats else { storageWarning = nil; return }
        let budget = Int64(retention.storageBudgetMB * 1_048_576)
        storageWarning = stats.bytes > budget
            ? "数据库已占用 \(stats.formattedBytes)，超过 \(Int(retention.storageBudgetMB)) MB 预算。可在运维中心调整保留策略。"
            : nil
    }

    // MARK: - 采集

    private func collectTick() {
        guard let monitor else { return }
        for (configID, entry) in monitor.entries {
            knownConfigs[configID] = entry.session.config.displayName
            guard entry.session.phase == .connected,
                  let updated = entry.session.lastUpdated,
                  recordedAt[configID] != updated,
                  let sample = Self.makeSample(configID: configID,
                                               metrics: entry.session.metrics,
                                               collectedAt: updated,
                                               configName: entry.session.config.displayName) else {
                continue
            }
            recordedAt[configID] = updated
            lastCollectedAt[configID] = updated
            try? repository?.insertSample(sample, tier: "raw")
            alerts?.ingest(sample: sample,
                           configName: entry.session.config.displayName,
                           history: recentHistory(configID: configID))
        }
        refreshStats()
    }

    private func staleTick() {
        guard let alerts, let monitor else { return }
        var monitored: [UUID: (name: String, lastSampleAt: Date?)] = [:]
        for (configID, entry) in monitor.entries {
            let name = entry.session.config.displayName
            let last = lastCollectedAt[configID] ?? repository?.latestSample(configID: configID)?.collectedAt
            monitored[configID] = (name, last)
        }
        alerts.checkStale(monitored: monitored)
        alerts.autoCloseRecovered()
    }

    private func recentHistory(configID: UUID) -> [OpsMetricSample] {
        guard let repository else { return [] }
        return repository.samples(configID: configID, tier: "raw",
                                  from: Date().addingTimeInterval(-3600), limit: 240)
            .sorted { $0.collectedAt < $1.collectedAt }
    }

    // MARK: - 聚合

    private func rollupTick() {
        guard let repository else { return }
        let now = Date()
        var configIDs = Set<UUID>()
        if let monitor { configIDs.formUnion(monitor.entries.keys) }
        configIDs.formUnion(knownConfigs.keys)
        for configID in configIDs {
            rollup(configID: configID, bucketSeconds: Self.minuteBucket, current: now,
                   source: { from, to in
                       repository.samples(configID: configID, tier: "raw",
                                          from: from, to: to, limit: 2_000)
                   })
            rollup(configID: configID, bucketSeconds: Self.hourBucket, current: now,
                   source: { from, to in
                       repository.rollups(configID: configID, bucketSeconds: Self.minuteBucket,
                                          from: from, limit: 200)
                           .filter { $0.collectedAt <= to }
                   })
            rollup(configID: configID, bucketSeconds: Self.dayBucket, current: now,
                   source: { from, to in
                       repository.rollups(configID: configID, bucketSeconds: Self.hourBucket,
                                          from: from, limit: 100)
                           .filter { $0.collectedAt <= to }
                   })
        }
        lastMaintenanceAt = now
        refreshStats()
    }

    private func rollup(configID: UUID,
                        bucketSeconds: Int,
                        current: Date,
                        source: (Date, Date) -> [OpsMetricSample]) {
        guard let repository else { return }
        let interval = Double(bucketSeconds)
        let bucketStart = Date(timeIntervalSince1970:
            (current.timeIntervalSince1970 / interval).rounded(.down) * interval)
        // 当前桶 + 上一个桶（保证跨桶时上一桶被补全）
        for start in [bucketStart, bucketStart.addingTimeInterval(-interval)] {
            let end = start.addingTimeInterval(interval)
            let samples = source(start, end)
            guard !samples.isEmpty,
                  let aggregated = Self.aggregate(samples, configID: configID, at: start) else { continue }
            try? repository.insertRollup(configID: configID,
                                         bucketSeconds: bucketSeconds,
                                         bucketStart: start,
                                         sample: aggregated,
                                         sampleCount: samples.count)
        }
    }

    private static func aggregate(_ samples: [OpsMetricSample],
                                  configID: UUID,
                                  at date: Date) -> OpsMetricSample? {
        guard let latest = samples.max(by: { $0.collectedAt < $1.collectedAt }) else { return nil }

        func average(_ values: [Double?]) -> Double? {
            let list = values.compactMap { $0 }
            guard !list.isEmpty else { return nil }
            return list.reduce(0, +) / Double(list.count)
        }
        func averageUInt(_ values: [UInt64?]) -> UInt64? {
            let list = values.compactMap { $0 }
            guard !list.isEmpty else { return nil }
            return list.reduce(0, +) / UInt64(list.count)
        }

        return OpsMetricSample(
            configID: configID,
            collectedAt: date,
            connectionInstanceID: latest.connectionInstanceID,
            hostname: latest.hostname,
            osName: latest.osName,
            cpuCount: latest.cpuCount,
            load1: average(samples.map(\.load1)),
            load5: average(samples.map(\.load5)),
            load15: average(samples.map(\.load15)),
            cpuPercent: average(samples.map(\.cpuPercent)),
            memUsedBytes: averageUInt(samples.map(\.memUsedBytes)),
            memTotalBytes: latest.memTotalBytes,
            memUsedPercent: average(samples.map(\.memPercent)),
            swapUsedBytes: averageUInt(samples.map(\.swapUsedBytes)),
            swapTotalBytes: latest.swapTotalBytes,
            diskUsedPercent: average(samples.map(\.diskUsedPercent)),
            disks: latest.disks,
            netRxRate: average(samples.map(\.netRxRate)),
            netTxRate: average(samples.map(\.netTxRate)),
            netRxErrors: latest.netRxErrors,
            netTxErrors: latest.netTxErrors,
            diskReadRate: average(samples.map(\.diskReadRate)),
            diskWriteRate: average(samples.map(\.diskWriteRate)),
            processCount: latest.processCount,
            topByCPU: latest.topByCPU,
            topByMem: latest.topByMem
        )
    }

    // MARK: - 保留与清理

    private func retentionTick() {
        guard let repository else { return }
        let now = Date()
        var freed = 0
        var details: [String] = []
        do {
            let raw = try repository.purgeSamples(
                tier: "raw",
                before: now.addingTimeInterval(-retention.rawHours * 3_600),
                batchSize: retention.purgeBatchSize)
            freed += raw
            if raw > 0 { details.append("原始采样 \(raw) 条") }

            let minute = try repository.purgeRollups(
                bucketSeconds: Self.minuteBucket,
                before: now.addingTimeInterval(-retention.minuteDays * 86_400))
            freed += minute
            if minute > 0 { details.append("分钟聚合 \(minute) 条") }

            let hourly = try repository.purgeRollups(
                bucketSeconds: Self.hourBucket,
                before: now.addingTimeInterval(-retention.hourlyDays * 86_400))
            freed += hourly
            if hourly > 0 { details.append("小时聚合 \(hourly) 条") }

            let daily = try repository.purgeRollups(
                bucketSeconds: Self.dayBucket,
                before: now.addingTimeInterval(-retention.dailyDays * 86_400))
            freed += daily
            if daily > 0 { details.append("天聚合 \(daily) 条") }

            let alerts = try repository.purgeAlerts(before: now.addingTimeInterval(-30 * 86_400))
            freed += alerts
            if alerts > 0 { details.append("已恢复告警 \(alerts) 条") }

            let runs = try repository.purgeAutomationRuns(before: now.addingTimeInterval(-90 * 86_400))
            freed += runs
            if runs > 0 { details.append("自动化执行记录 \(runs) 条") }

            let reports = try repository.purgeReports(before: now.addingTimeInterval(-retention.dailyDays * 86_400))
            freed += reports
            if reports > 0 { details.append("旧报告 \(reports) 条") }

            let deployments = try repository.purgeDeploymentRuns(
                before: now.addingTimeInterval(-retention.dailyDays * 86_400))
            freed += deployments
            if deployments > 0 { details.append("部署执行记录 \(deployments) 条") }

            if freed > 0 {
                try repository.insertMaintenanceLog(OpsMaintenanceLog(
                    id: UUID(),
                    kind: "retention",
                    detail: details.joined(separator: "，"),
                    freedRows: freed,
                    createdAt: now
                ))
            }
        } catch {
            storageWarning = "数据清理失败：\(error.localizedDescription)"
        }
        lastMaintenanceAt = now
        maintenanceLogs = repository.maintenanceLogs(limit: 20)
        refreshStats()
    }

    // MARK: - 样本转换

    static func makeSample(configID: UUID,
                           metrics: MonitorSession.Metrics,
                           collectedAt: Date,
                           configName: String) -> OpsMetricSample? {
        var sample = OpsMetricSample(configID: configID, collectedAt: collectedAt)
        sample.hostname = metrics.host.hostname
        sample.osName = metrics.host.osName
        sample.cpuCount = metrics.cpuCount
        sample.load1 = metrics.load1
        sample.load5 = metrics.load5
        sample.load15 = metrics.load15
        sample.cpuPercent = metrics.cpuPercent
        sample.memUsedBytes = metrics.memUsedBytes
        sample.memTotalBytes = metrics.memTotalBytes
        if let used = metrics.memUsedBytes, let total = metrics.memTotalBytes, total > 0 {
            sample.memUsedPercent = Double(used) / Double(total) * 100
        }
        sample.swapUsedBytes = metrics.swapUsedBytes
        sample.swapTotalBytes = metrics.swapTotalBytes
        sample.diskUsedPercent = metrics.diskUsedPercent
        sample.disks = metrics.disks.map {
            OpsDiskPoint(mount: $0.mount, usedBytes: $0.usedBytes,
                         totalBytes: $0.totalBytes, percent: $0.percent)
        }
        sample.netRxRate = metrics.netRxRate
        sample.netTxRate = metrics.netTxRate
        sample.diskReadRate = metrics.diskReadRate
        sample.diskWriteRate = metrics.diskWriteRate
        sample.processCount = metrics.processCount
        sample.topByCPU = metrics.topByCPU.map {
            OpsProcessPoint(pid: $0.pid, cpu: $0.cpu, mem: $0.mem, command: $0.command)
        }
        sample.topByMem = metrics.topByMem.map {
            OpsProcessPoint(pid: $0.pid, cpu: $0.cpu, mem: $0.mem, command: $0.command)
        }
        let rxErrors = metrics.interfaces.reduce(UInt64(0)) { $0 + $1.rxErrors }
        let txErrors = metrics.interfaces.reduce(UInt64(0)) { $0 + $1.txErrors }
        sample.netRxErrors = rxErrors
        sample.netTxErrors = txErrors
        _ = configName
        return sample.hasCoreMetrics ? sample : nil
    }
}
