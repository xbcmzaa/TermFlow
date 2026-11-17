import Foundation
import Combine

// MARK: - 健康分析（Phase 8A）
//
// 规则结论与 AI 推断严格分离：
// - 事实：来自真实采集样本（/proc、df、ss 等），标注来源与时间；
// - 规则：阈值/趋势判断，confidence 高且可复算；
// - 推断：AI 解释单独存放，不能改写事实或规则结论。
// Provider 不可用时，规则分析仍然完整可用。

struct OpsHealthContext {
    var configID: UUID
    var targetName: String
    var sample: OpsMetricSample?
    var history: [OpsMetricSample] = []
    var serviceFindings: [OpsHealthFinding] = []
    var now: Date = Date()
    var staleAfter: TimeInterval = 180
}

enum OpsHealthAnalyzer {

    static func analyze(_ context: OpsHealthContext) -> OpsHealthReport {
        let now = context.now
        guard let sample = context.sample, sample.hasCoreMetrics else {
            let finding = OpsHealthFinding(
                kind: .freshness,
                severity: .warning,
                title: "缺少核心监控数据",
                detail: "当前没有可用于健康分析的 CPU / 内存 / 磁盘 / 负载数据。可能尚未连接或采集尚未完成。",
                evidence: [],
                suggestion: "连接该服务器的 SSH 会话并等待一轮监控采集后重试。"
            )
            return OpsHealthReport(
                configID: context.configID,
                targetName: context.targetName,
                generatedAt: now,
                score: 0,
                grade: .insufficientData,
                findings: [finding],
                facts: [],
                summary: "数据不足，无法给出健康评分。",
                aiNarrative: nil,
                dataCollectedAt: context.sample?.collectedAt,
                freshnessNote: "缺少核心指标"
            )
        }

        var findings: [OpsHealthFinding] = []
        var facts: [OpsEvidence] = []
        let collectedAt = sample.collectedAt
        let age = max(0, now.timeIntervalSince(collectedAt))
        let source = "SSH 监控采集（/proc、df）"

        func fact(_ metric: String, _ value: String, confidence: Double = 1.0,
                  kind: OpsEvidenceKind = .realtime, at: Date? = nil) -> OpsEvidence {
            OpsEvidence(kind: kind, metric: metric, value: value,
                        observedAt: at ?? collectedAt, source: source, confidence: confidence)
        }

        // CPU
        if let cpu = sample.cpuPercent {
            facts.append(fact("CPU 使用率", String(format: "%.1f%%", cpu)))
            if cpu >= 95 {
                findings.append(OpsHealthFinding(
                    kind: .cpu, severity: .critical,
                    title: "CPU 接近饱和",
                    detail: String(format: "当前 CPU 使用率 %.1f%%，持续处于极限水平会显著拖慢服务响应。", cpu),
                    evidence: [fact("CPU 使用率", String(format: "%.1f%%", cpu))],
                    suggestion: "检查占用 CPU 最高的进程，确认是否为预期负载；必要时限流或扩容。"
                ))
            } else if cpu >= 80 {
                findings.append(OpsHealthFinding(
                    kind: .cpu, severity: .warning,
                    title: "CPU 使用率偏高",
                    detail: String(format: "当前 CPU 使用率 %.1f%%，高于 80%% 的告警线。", cpu),
                    evidence: [fact("CPU 使用率", String(format: "%.1f%%", cpu))],
                    suggestion: "查看进程占用榜，并确认是否存在短时峰值或持续高负载。"
                ))
            }
        }

        // 内存
        if let mem = sample.memPercent {
            facts.append(fact("内存使用率", String(format: "%.1f%%", mem)))
            if mem >= 95 {
                findings.append(OpsHealthFinding(
                    kind: .memory, severity: .critical,
                    title: "内存即将耗尽",
                    detail: String(format: "内存使用率 %.1f%%，可能触发 OOM 或服务异常。", mem),
                    evidence: [fact("内存使用率", String(format: "%.1f%%", mem))],
                    suggestion: "检查内存占用最高的进程与 swap 使用，确认是否存在泄漏。"
                ))
            } else if mem >= 85 {
                findings.append(OpsHealthFinding(
                    kind: .memory, severity: .warning,
                    title: "内存使用率偏高",
                    detail: String(format: "内存使用率 %.1f%%，已接近告警阈值。", mem),
                    evidence: [fact("内存使用率", String(format: "%.1f%%", mem))],
                    suggestion: "观察内存趋势，检查缓存与常驻进程是否合理。"
                ))
            }
            let growth = memoryGrowth(history: context.history, now: now)
            if let growth, growth >= 5 {
                facts.append(fact("内存 30 分钟增长", String(format: "+%.1f 个百分点", growth),
                                  confidence: 0.85, kind: .history,
                                  at: context.history.last?.collectedAt ?? collectedAt))
                findings.append(OpsHealthFinding(
                    kind: .memory, severity: growth >= 10 ? .warning : .info,
                    title: "内存持续增长",
                    detail: String(format: "最近 30 分钟内存使用率上升约 %.1f 个百分点，存在缓慢增长趋势。", growth),
                    evidence: [fact("内存 30 分钟增长", String(format: "+%.1f 个百分点", growth),
                                    confidence: 0.85, kind: .history)],
                    suggestion: "对比历史基线，确认增长是否来自业务流量或进程泄漏。"
                ))
            }
        }

        // 磁盘
        let diskPoints = sample.disks
        if !diskPoints.isEmpty {
            for disk in diskPoints {
                facts.append(fact("磁盘 \(disk.mount)",
                                  String(format: "%.1f%%（已用 %@ / %@）", disk.percent,
                                         formatBytes(disk.usedBytes), formatBytes(disk.totalBytes))))
            }
            for disk in diskPoints where disk.percent >= 85 {
                let severity: OpsSeverity = disk.percent >= 92 ? .critical : .warning
                findings.append(OpsHealthFinding(
                    kind: .disk, severity: severity,
                    title: disk.percent >= 92 ? "磁盘空间严重不足" : "磁盘空间不足",
                    detail: String(format: "挂载点 %@ 已使用 %.1f%%（%@ / %@）。",
                                   disk.mount, disk.percent,
                                   formatBytes(disk.usedBytes), formatBytes(disk.totalBytes)),
                    evidence: [fact("磁盘 \(disk.mount)",
                                    String(format: "%.1f%%", disk.percent))],
                    suggestion: "清理日志/缓存或扩容；清理前先确认不会删除业务数据。"
                ))
            }
        } else if let percent = sample.diskUsedPercent {
            facts.append(fact("磁盘使用率", String(format: "%.1f%%", percent)))
            if percent >= 85 {
                findings.append(OpsHealthFinding(
                    kind: .disk, severity: percent >= 92 ? .critical : .warning,
                    title: "根分区磁盘空间不足",
                    detail: String(format: "磁盘使用率 %.1f%%。", percent),
                    evidence: [fact("磁盘使用率", String(format: "%.1f%%", percent))],
                    suggestion: "检查日志与临时文件占用，确认可清理范围。"
                ))
            }
        }
        if let trend = diskTrend(history: context.history) {
            facts.append(OpsEvidence(kind: .history,
                                     metric: "磁盘使用趋势",
                                     value: String(format: "约 %+.1f 个百分点 / 24 小时", trend),
                                     observedAt: now,
                                     source: "历史指标聚合",
                                     confidence: 0.8))
            if trend >= 3 {
                findings.append(OpsHealthFinding(
                    kind: .disk, severity: .info,
                    title: "磁盘使用持续增长",
                    detail: String(format: "最近 24 小时最高磁盘使用率上升约 %.1f 个百分点。", trend),
                    evidence: [OpsEvidence(kind: .history, metric: "磁盘使用趋势",
                                           value: String(format: "%+.1f 个百分点 / 24 小时", trend),
                                           observedAt: now, source: "历史指标聚合", confidence: 0.8)],
                    suggestion: "按当前趋势估算剩余可用天数，提前规划清理或扩容。"
                ))
            }
        }

        // 负载（按核数归一）
        if let load = sample.load1, let cores = sample.cpuCount, cores > 0 {
            let normalized = load / Double(cores)
            facts.append(fact("系统负载", String(format: "%.2f（%.1f 核，单核 %.2f）", load, Double(cores), normalized)))
            if normalized >= 2.0 {
                findings.append(OpsHealthFinding(
                    kind: .load, severity: .critical,
                    title: "系统负载过高",
                    detail: String(format: "1 分钟负载 %.2f，单核负载 %.2f，远超处理能力。", load, normalized),
                    evidence: [fact("系统负载", String(format: "%.2f", load))],
                    suggestion: "检查阻塞进程、I/O 等待与是否发生资源争抢。"
                ))
            } else if normalized >= 1.0 {
                findings.append(OpsHealthFinding(
                    kind: .load, severity: .warning,
                    title: "系统负载偏高",
                    detail: String(format: "1 分钟负载 %.2f，单核负载 %.2f。", load, normalized),
                    evidence: [fact("系统负载", String(format: "%.2f", load))],
                    suggestion: "结合 CPU 与磁盘 I/O 判断瓶颈来源。"
                ))
            }
        } else if let load = sample.load1 {
            facts.append(fact("系统负载", String(format: "%.2f", load)))
        }

        // 网络错误累计
        let errors = (sample.netRxErrors ?? 0) + (sample.netTxErrors ?? 0)
        if errors > 0 {
            facts.append(fact("网卡错误计数", "\(errors)"))
            findings.append(OpsHealthFinding(
                kind: .network, severity: .warning,
                title: "网络接口存在错误计数",
                detail: "网卡累计错误/丢弃计数为 \(errors)，可能影响连接稳定性。",
                evidence: [fact("网卡错误计数", "\(errors)")],
                suggestion: "检查链路、驱动与交换机端口状态。"
            ))
        }

        // 进程
        if let top = sample.topByCPU.first, top.cpu >= 80 {
            facts.append(fact("最高 CPU 进程", "\(top.command)（pid \(top.pid)，\(String(format: "%.1f%%", top.cpu))）"))
            findings.append(OpsHealthFinding(
                kind: .process, severity: .info,
                title: "存在高 CPU 单进程",
                detail: "进程 \(top.command)（pid \(top.pid)）占用 \(String(format: "%.1f%%", top.cpu)) CPU。",
                evidence: [fact("最高 CPU 进程", "\(top.command)（\(String(format: "%.1f%%", top.cpu))）")],
                suggestion: "确认该进程是否为预期业务进程；必要时排查死循环或异常负载。"
            ))
        }

        findings.append(contentsOf: context.serviceFindings)
        for service in context.serviceFindings {
            facts.append(contentsOf: service.evidence)
        }

        // 数据新鲜度
        var freshnessNote = "数据采集于 \(Self.timeFormatter.string(from: collectedAt))"
        if age > context.staleAfter {
            freshnessNote += String(format: "（已过期 %.0f 秒）", age)
            findings.append(OpsHealthFinding(
                kind: .freshness, severity: .warning,
                title: "监控数据已过期",
                detail: String(format: "最近一次采集距今 %.0f 秒，当前分析基于过期数据。", age),
                evidence: [fact("采集时间", Self.timeFormatter.string(from: collectedAt), confidence: 1.0)],
                suggestion: "确认 SSH 连接与监控采集是否正常。"
            ))
        }

        // 评分
        var score = 100
        for finding in findings {
            switch finding.severity {
            case .critical: score -= 25
            case .warning: score -= 10
            case .info: score -= 3
            }
        }
        score = max(0, min(100, score))
        if findings.contains(where: { $0.severity == .critical }) {
            // 严重项不允许被其他小项稀释成「健康」
            score = min(score, 49)
        }
        let grade: OpsHealthGrade
        switch score {
        case 85...100: grade = .healthy
        case 70...84: grade = .attention
        case 50...69: grade = .degraded
        default: grade = .critical
        }

        let summary = summaryText(sample: sample, findings: findings)
        return OpsHealthReport(
            configID: context.configID,
            targetName: context.targetName,
            generatedAt: now,
            score: score,
            grade: grade,
            findings: findings.sorted { $0.severity > $1.severity },
            facts: facts,
            summary: summary,
            aiNarrative: nil,
            dataCollectedAt: collectedAt,
            freshnessNote: freshnessNote
        )
    }

    // MARK: - 趋势

    private static func memoryGrowth(history: [OpsMetricSample], now: Date) -> Double? {
        let window: TimeInterval = 30 * 60
        let points = history
            .filter { $0.memPercent != nil }
            .filter { now.timeIntervalSince($0.collectedAt) <= window * 2 }
            .sorted { $0.collectedAt < $1.collectedAt }
        guard points.count >= 3 else { return nil }
        let recent = points.filter { now.timeIntervalSince($0.collectedAt) <= window }
        let older = points.filter { now.timeIntervalSince($0.collectedAt) > window }
        guard let newValue = recent.last?.memPercent else { return nil }
        let baseline = older.first?.memPercent ?? points.first?.memPercent
        guard let baseline else { return nil }
        return newValue - baseline
    }

    private static func diskTrend(history: [OpsMetricSample]) -> Double? {
        let points = history
            .compactMap { sample -> (Date, Double)? in
                guard let percent = sample.maxDiskPercent else { return nil }
                return (sample.collectedAt, percent)
            }
            .sorted { $0.0 < $1.0 }
        guard points.count >= 5,
              let first = points.first,
              let last = points.last,
              last.0.timeIntervalSince(first.0) >= 60 * 60 else { return nil }
        return last.1 - first.1
    }

    private static func summaryText(sample: OpsMetricSample, findings: [OpsHealthFinding]) -> String {
        var parts: [String] = []
        if let cpu = sample.cpuPercent { parts.append(String(format: "CPU %.1f%%", cpu)) }
        if let mem = sample.memPercent { parts.append(String(format: "内存 %.1f%%", mem)) }
        if let disk = sample.maxDiskPercent { parts.append(String(format: "磁盘最高 %.1f%%", disk)) }
        if let load = sample.load1 { parts.append(String(format: "负载 %.2f", load)) }
        let counts = findings.filter { $0.kind != .freshness }.reduce(into: (0, 0, 0)) { acc, finding in
            switch finding.severity {
            case .critical: acc.0 += 1
            case .warning: acc.1 += 1
            case .info: acc.2 += 1
            }
        }
        var tail: String
        if counts.0 > 0 {
            tail = "发现 \(counts.0) 项严重问题"
        } else if counts.1 > 0 {
            tail = "发现 \(counts.1) 项需关注问题"
        } else if counts.2 > 0 {
            tail = "有 \(counts.2) 项提示"
        } else {
            tail = "未发现明显异常"
        }
        return parts.joined(separator: " · ") + "；" + tail + "。"
    }

    static func formatBytes(_ bytes: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }

    static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "MM-dd HH:mm:ss"
        return formatter
    }()
}

// MARK: - 健康分析服务

@MainActor
final class OpsHealthService: ObservableObject {

    @Published private(set) var latestReports: [UUID: OpsHealthReport] = [:]
    @Published private(set) var generatingConfigIDs: Set<UUID> = []
    @Published private(set) var lastError: String?

    private let repository: OpsRepository?
    /// 当前实时样本（来自 MonitorManager）；没有时回落到历史库
    var sampleProvider: ((UUID) -> OpsMetricSample?)?
    /// AI 解释（推断）；Provider 不可用返回 nil，不影响规则结论
    var narrativeProvider: ((OpsHealthReport) async -> String?)?

    init(repository: OpsRepository?) {
        self.repository = repository
    }

    func history(configID: UUID, now: Date = Date()) -> [OpsMetricSample] {
        guard let repository else { return [] }
        let raw = repository.samples(configID: configID, tier: "raw",
                                     from: now.addingTimeInterval(-24 * 3600), limit: 900)
        let minute = repository.rollups(configID: configID, bucketSeconds: 60,
                                        from: now.addingTimeInterval(-7 * 86_400), limit: 1_000)
        var seen = Set<Date>()
        return (raw + minute).filter { seen.insert($0.collectedAt).inserted }
            .sorted { $0.collectedAt < $1.collectedAt }
    }

    func currentSample(configID: UUID) -> OpsMetricSample? {
        sampleProvider?(configID) ?? repository?.latestSample(configID: configID)
    }

    @discardableResult
    func generate(configID: UUID,
                  targetName: String,
                  persist: Bool = true,
                  serviceFindings: [OpsHealthFinding] = []) async -> OpsHealthReport {
        generatingConfigIDs.insert(configID)
        defer { generatingConfigIDs.remove(configID) }

        let sample = currentSample(configID: configID)
        let report = OpsHealthAnalyzer.analyze(OpsHealthContext(
            configID: configID,
            targetName: targetName,
            sample: sample,
            history: history(configID: configID),
            serviceFindings: serviceFindings
        ))

        var final = report
        if let narrativeProvider, sample != nil {
            final.aiNarrative = await narrativeProvider(report)
        }
        latestReports[configID] = final
        if persist {
            try? repository?.insertReport(OpsReport(
                id: UUID(),
                kind: .health,
                configID: configID,
                configName: targetName,
                title: "\(targetName) 健康报告",
                body: reportBody(final),
                facts: final.facts,
                createdAt: Date()
            ))
        }
        return final
    }

    func report(configID: UUID) -> OpsHealthReport? {
        latestReports[configID]
    }

    func reportBody(_ report: OpsHealthReport) -> String {
        var lines = [
            "# \(report.targetName) 健康报告",
            "",
            "- 评分：\(report.score)（\(report.grade.label)）",
            "- 生成时间：\(OpsHealthAnalyzer.timeFormatter.string(from: report.generatedAt))",
            "- \(report.freshnessNote)",
            "",
            "## 结论（规则）",
            report.summary,
            ""
        ]
        if !report.findings.isEmpty {
            lines.append("## 发现")
            for finding in report.findings {
                lines.append("### [\(finding.severity.label)] \(finding.title)")
                lines.append(finding.detail)
                lines.append("建议：\(finding.suggestion)")
                lines.append("")
            }
        }
        if let narrative = report.aiNarrative, !narrative.isEmpty {
            lines.append("## AI 解释（推断，非服务器事实）")
            lines.append(narrative)
            lines.append("")
        }
        lines.append("## 事实数据")
        for fact in report.facts {
            lines.append("- \(fact.metric)：\(fact.value)（\(fact.kind.label)，\(fact.source)，\(OpsHealthAnalyzer.timeFormatter.string(from: fact.observedAt))）")
        }
        return lines.joined(separator: "\n")
    }
}
