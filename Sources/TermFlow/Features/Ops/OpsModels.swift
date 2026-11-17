import Foundation

// MARK: - Phase 8 运维数据模型
//
// 约定：
// - 指标快照是「事实」；规则结论是「规则」；AI 文本是「推断」，三者不可混写。
// - 所有记录都带时间与来源，便于追溯。
// - 本层不做任何服务器操作。

// MARK: 指标快照

struct OpsDiskPoint: Codable, Equatable, Sendable {
    var mount: String
    var usedBytes: UInt64
    var totalBytes: UInt64
    var percent: Double
}

struct OpsProcessPoint: Codable, Equatable, Sendable {
    var pid: Int
    var cpu: Double
    var mem: Double
    var command: String
}

struct OpsMetricSample: Codable, Equatable, Sendable {
    var configID: UUID
    var collectedAt: Date
    var connectionInstanceID: UUID?
    var hostname: String?
    var osName: String?
    var cpuCount: Int?
    var load1: Double?
    var load5: Double?
    var load15: Double?
    var cpuPercent: Double?
    var memUsedBytes: UInt64?
    var memTotalBytes: UInt64?
    var memUsedPercent: Double?
    var swapUsedBytes: UInt64?
    var swapTotalBytes: UInt64?
    var diskUsedPercent: Double?
    var disks: [OpsDiskPoint] = []
    var netRxRate: Double?
    var netTxRate: Double?
    var netRxErrors: UInt64?
    var netTxErrors: UInt64?
    var diskReadRate: Double?
    var diskWriteRate: Double?
    var processCount: Int?
    var topByCPU: [OpsProcessPoint] = []
    var topByMem: [OpsProcessPoint] = []

    var memPercent: Double? {
        if let memUsedPercent { return memUsedPercent }
        guard let used = memUsedBytes, let total = memTotalBytes, total > 0 else { return nil }
        return Double(used) / Double(total) * 100
    }

    var maxDiskPercent: Double? {
        disks.map(\.percent).max() ?? diskUsedPercent
    }

    /// 健康分析可用的最小数据条件
    var hasCoreMetrics: Bool {
        cpuPercent != nil || load1 != nil || memPercent != nil || maxDiskPercent != nil
    }
}

// MARK: 健康分析

enum OpsFindingKind: String, Codable, CaseIterable, Sendable {
    case cpu
    case memory
    case disk
    case load
    case network
    case process
    case service
    case freshness

    var label: String {
        switch self {
        case .cpu: return "CPU"
        case .memory: return "内存"
        case .disk: return "磁盘"
        case .load: return "负载"
        case .network: return "网络"
        case .process: return "进程"
        case .service: return "服务"
        case .freshness: return "数据新鲜度"
        }
    }
}

enum OpsSeverity: String, Codable, CaseIterable, Sendable, Comparable {
    case info
    case warning
    case critical

    var label: String {
        switch self {
        case .info: return "提示"
        case .warning: return "警告"
        case .critical: return "严重"
        }
    }

    var order: Int {
        switch self {
        case .info: return 0
        case .warning: return 1
        case .critical: return 2
        }
    }

    static func < (lhs: OpsSeverity, rhs: OpsSeverity) -> Bool { lhs.order < rhs.order }
}

/// 事实类型：明确区分实时指标、历史统计、规则判断、AI 推断。
enum OpsEvidenceKind: String, Codable, Sendable {
    case realtime
    case history
    case rule
    case aiInference

    var label: String {
        switch self {
        case .realtime: return "实时指标"
        case .history: return "历史指标"
        case .rule: return "规则判断"
        case .aiInference: return "AI 推断"
        }
    }
}

struct OpsEvidence: Codable, Equatable, Sendable, Identifiable {
    var id: UUID = UUID()
    var kind: OpsEvidenceKind
    var metric: String
    var value: String
    var observedAt: Date
    var source: String
    /// 证据充分程度（0–1）；规则结论通常 1.0，AI 推断必须更低
    var confidence: Double
    var note: String = ""
}

enum OpsHealthGrade: String, Codable, Sendable {
    case healthy
    case attention
    case degraded
    case critical
    case insufficientData

    var label: String {
        switch self {
        case .healthy: return "健康"
        case .attention: return "需关注"
        case .degraded: return "降级"
        case .critical: return "严重"
        case .insufficientData: return "数据不足"
        }
    }

    var scoreRange: ClosedRange<Int> {
        switch self {
        case .healthy: return 85...100
        case .attention: return 70...84
        case .degraded: return 50...69
        case .critical: return 0...49
        case .insufficientData: return 0...0
        }
    }
}

struct OpsHealthFinding: Codable, Equatable, Sendable, Identifiable {
    var id: UUID = UUID()
    var kind: OpsFindingKind
    var severity: OpsSeverity
    var title: String
    var detail: String
    var evidence: [OpsEvidence]
    var suggestion: String
    /// 是否为 AI 生成（规则结论恒为 false）
    var isInference: Bool = false

    var confidence: Double {
        evidence.map(\.confidence).min() ?? 0
    }
}

struct OpsHealthReport: Codable, Equatable, Sendable, Identifiable {
    var id: UUID = UUID()
    var configID: UUID
    var targetName: String
    var generatedAt: Date
    var score: Int
    var grade: OpsHealthGrade
    var findings: [OpsHealthFinding]
    var facts: [OpsEvidence]
    var summary: String
    /// AI 解释（推断）；Provider 不可用时为空
    var aiNarrative: String?
    var dataCollectedAt: Date?
    var freshnessNote: String
}

// MARK: 告警

enum OpsAlertKind: String, Codable, CaseIterable, Sendable {
    case disk
    case cpu
    case memoryGrowth
    case load
    case serviceDown
    case serviceRestart
    case network
    case certificate
    case staleData
    case processMissing
    case suddenChange
    case custom

    var label: String {
        switch self {
        case .disk: return "磁盘空间"
        case .cpu: return "CPU 高负载"
        case .memoryGrowth: return "内存持续增长"
        case .load: return "系统负载"
        case .serviceDown: return "服务停止"
        case .serviceRestart: return "服务频繁重启"
        case .network: return "网络异常"
        case .certificate: return "证书到期"
        case .staleData: return "监控数据失效"
        case .processMissing: return "关键进程退出"
        case .suddenChange: return "资源使用突变"
        case .custom: return "自定义"
        }
    }
}

enum OpsAlertState: String, Codable, CaseIterable, Sendable {
    case firing
    case acknowledged
    case ignored
    case recovered
    case closed

    var label: String {
        switch self {
        case .firing: return "异常"
        case .acknowledged: return "已确认"
        case .ignored: return "已忽略"
        case .recovered: return "已恢复"
        case .closed: return "已关闭"
        }
    }

    var isActive: Bool {
        self == .firing || self == .acknowledged || self == .ignored
    }
}

struct OpsAlertRule: Codable, Equatable, Sendable, Identifiable {
    var id: String
    var kind: OpsAlertKind
    var enabled: Bool = true
    var threshold: Double
    var durationSeconds: Double
    var severity: OpsSeverity
    var suppressSeconds: Double

    static let defaults: [OpsAlertRule] = [
        OpsAlertRule(id: "disk", kind: .disk, threshold: 85, durationSeconds: 0,
                     severity: .warning, suppressSeconds: 1_800),
        OpsAlertRule(id: "disk-critical", kind: .disk, threshold: 92, durationSeconds: 0,
                     severity: .critical, suppressSeconds: 900),
        OpsAlertRule(id: "cpu", kind: .cpu, threshold: 90, durationSeconds: 300,
                     severity: .warning, suppressSeconds: 900),
        OpsAlertRule(id: "load", kind: .load, threshold: 4, durationSeconds: 300,
                     severity: .warning, suppressSeconds: 900),
        OpsAlertRule(id: "memory-growth", kind: .memoryGrowth, threshold: 10,
                     durationSeconds: 1_800, severity: .warning, suppressSeconds: 3_600),
        OpsAlertRule(id: "network", kind: .network, threshold: 1, durationSeconds: 0,
                     severity: .warning, suppressSeconds: 900),
        OpsAlertRule(id: "sudden-change", kind: .suddenChange, threshold: 40, durationSeconds: 0,
                     severity: .warning, suppressSeconds: 900),
        OpsAlertRule(id: "service-down", kind: .serviceDown, threshold: 0, durationSeconds: 0,
                     severity: .critical, suppressSeconds: 600),
        OpsAlertRule(id: "service-restart", kind: .serviceRestart, threshold: 3, durationSeconds: 0,
                     severity: .warning, suppressSeconds: 900),
        OpsAlertRule(id: "process-missing", kind: .processMissing, enabled: false, threshold: 0,
                     durationSeconds: 0, severity: .critical, suppressSeconds: 600),
        OpsAlertRule(id: "certificate", kind: .certificate, threshold: 7, durationSeconds: 0,
                     severity: .warning, suppressSeconds: 3_600),
        OpsAlertRule(id: "stale", kind: .staleData, threshold: 120,
                     durationSeconds: 0, severity: .warning, suppressSeconds: 600)
    ]
}

struct OpsAlertEvent: Codable, Equatable, Sendable, Identifiable {
    var id: UUID
    var configID: UUID
    var configName: String
    var ruleID: String
    var kind: OpsAlertKind
    var severity: OpsSeverity
    var state: OpsAlertState
    var title: String
    var detail: String
    var dedupKey: String
    var evidence: [OpsEvidence]
    var firstSeenAt: Date
    var lastSeenAt: Date
    var acknowledgedAt: Date?
    var ignoredUntil: Date?
    var recoveredAt: Date?
    var closedAt: Date?
}

// MARK: 自动化

enum OpsScheduleKind: String, Codable, CaseIterable, Sendable {
    case interval
    case daily

    var label: String {
        switch self {
        case .interval: return "按间隔"
        case .daily: return "每天定时"
        }
    }
}

enum OpsTaskPreset: String, Codable, CaseIterable, Sendable, Identifiable {
    case healthCheck
    case diskCheck
    case serviceCheck
    case processCheck
    case certificateCheck
    case logCleanup
    case backup

    var id: String { rawValue }

    var label: String {
        switch self {
        case .healthCheck: return "健康巡检（只读）"
        case .diskCheck: return "磁盘空间检查（只读）"
        case .serviceCheck: return "服务健康检查（只读）"
        case .processCheck: return "关键进程检查（只读）"
        case .certificateCheck: return "证书到期检查（只读）"
        case .logCleanup: return "日志清理"
        case .backup: return "目录备份"
        }
    }

    var isMutating: Bool {
        self == .logCleanup || self == .backup
    }
}

enum OpsRunState: String, Codable, Sendable {
    case running
    case completed
    case partial
    case failed
    case blocked
    case skipped
    case interrupted
    case awaitingApproval

    var label: String {
        switch self {
        case .running: return "运行中"
        case .completed: return "完成"
        case .partial: return "部分成功"
        case .failed: return "失败"
        case .blocked: return "被阻止"
        case .skipped: return "已跳过"
        case .interrupted: return "已中断"
        case .awaitingApproval: return "待批准"
        }
    }
}

/// 创建任务时冻结的权限与范围；后续对话修改不得影响它。
struct OpsPermissionSnapshot: Codable, Equatable, Sendable {
    var mode: AIApprovalMode
    var preset: OpsTaskPreset
    var unit: String
    var path: String
    var port: Int
    var allowedMutation: Bool
    var riskCeiling: AIRiskLevel
    /// 允许使用的工具/操作名（创建时冻结；后续新增工具不会自动获得授权）
    var allowedTools: [String]
    var frozenAt: Date

    var summary: String {
        "\(mode.label) · \(preset.label) · 变更\(allowedMutation ? "允许" : "禁止") · 风险上限 \(riskCeiling.label)"
    }

    /// 是否覆盖某个预设；未冻结在允许列表内的操作一律拒绝。
    func allows(_ tool: String) -> Bool {
        allowedTools.isEmpty ? tool == preset.rawValue : allowedTools.contains(tool)
    }
}

struct OpsAutomationTask: Codable, Equatable, Sendable, Identifiable {
    var id: UUID
    var name: String
    var enabled: Bool
    var configID: UUID
    var configName: String
    var scheduleKind: OpsScheduleKind
    var intervalSeconds: Double
    var nextRunAt: Date?
    var permission: OpsPermissionSnapshot
    /// 创建时冻结的 Host Key 指纹；变化时任务必须暂停并要求重新确认
    var frozenFingerprint: String?
    var createdAt: Date
    var updatedAt: Date
    var lastRunAt: Date?
    var lastState: OpsRunState?
}

struct OpsAutomationRun: Codable, Equatable, Sendable, Identifiable {
    var id: UUID
    var automationTaskID: UUID
    var aiTaskID: UUID?
    var startedAt: Date
    var finishedAt: Date?
    var state: OpsRunState
    var summary: String
    var errorText: String
    var attempt: Int
    /// 实际下发的命令（审计用；包含被拒绝/未执行的情况）
    var commandText: String = ""
    /// 结果与验证输出（可能被截断）
    var resultText: String = ""
    /// 冻结权限快照摘要
    var permissionSummary: String = ""
    /// 远端进程状态；unknown 时禁止自动重试
    var remoteState: AIRemoteProcessState? = nil
}

// MARK: 部署

enum OpsDeploymentState: String, Codable, Sendable {
    case planned
    case prechecking
    case awaitingApproval
    case deploying
    case verifying
    case completed
    case failed
    case rolledBack
    case rollbackFailed
    case interrupted

    var label: String {
        switch self {
        case .planned: return "已计划"
        case .prechecking: return "检查中"
        case .awaitingApproval: return "待批准"
        case .deploying: return "部署中"
        case .verifying: return "验证中"
        case .completed: return "完成"
        case .failed: return "失败"
        case .rolledBack: return "已回滚"
        case .rollbackFailed: return "回滚失败"
        case .interrupted: return "已中断"
        }
    }
}

struct OpsDeploymentProject: Codable, Equatable, Sendable, Identifiable {
    var id: UUID
    var name: String
    var configID: UUID
    var configName: String
    var version: String
    var notes: String
    /// 部署前检查命令（只读）
    var precheckCommand: String
    /// 部署命令（变更）
    var deployCommand: String
    /// 部署后健康检查命令（只读）
    var healthCommand: String
    /// 部署前备份命令（变更，可为空）
    var backupCommand: String
    /// 回滚命令（变更，可为空）
    var rollbackCommand: String
    /// 配置差异命令（只读，输出 unified diff；可为空）
    var diffCommand: String
    /// 部署目标路径（用于验证/展示；可为空）
    var targetPath: String
    /// 创建时冻结的 Host Key 指纹；变化时必须重新确认
    var frozenFingerprint: String?
    var createdAt: Date
    var updatedAt: Date
    /// 命令密文不可用（主密钥缺失/损坏）：禁止执行与保存，UI 必须明确提示。
    /// 仅运行时状态，不写入数据库。
    var commandsUnavailable: Bool = false
    /// 命令不可用的具体原因（不含任何命令内容）
    var commandVaultError: String? = nil
}

struct OpsDeploymentRun: Codable, Equatable, Sendable, Identifiable {
    var id: UUID
    var projectID: UUID
    var configID: UUID
    var version: String
    var state: OpsDeploymentState
    var precheckResult: String
    var healthResult: String
    var diffText: String
    var backupNote: String
    var rollbackOf: UUID?
    var taskID: UUID?
    var createdAt: Date
    var finishedAt: Date?
}

// MARK: 报告与知识库

enum OpsReportKind: String, Codable, CaseIterable, Sendable {
    case health
    case diagnosis
    case incident
    case deployment
    case trend
    case comparison
    case inspection
    case automation

    var label: String {
        switch self {
        case .health: return "健康报告"
        case .diagnosis: return "诊断报告"
        case .incident: return "故障处理报告"
        case .deployment: return "部署报告"
        case .trend: return "资源趋势报告"
        case .comparison: return "多服务器对比"
        case .inspection: return "巡检报告"
        case .automation: return "自动化执行报告"
        }
    }
}

struct OpsReport: Codable, Equatable, Sendable, Identifiable {
    var id: UUID
    var kind: OpsReportKind
    var configID: UUID?
    var configName: String
    var title: String
    var body: String
    /// 事实区（指标、命令、结果），与推断区分
    var facts: [OpsEvidence]
    var createdAt: Date
}

enum OpsKnowledgeVerification: String, Codable, CaseIterable, Sendable {
    case verified
    case userConfirmed
    case inferred
    case unverified
    case obsolete

    var label: String {
        switch self {
        case .verified: return "已验证"
        case .userConfirmed: return "用户确认"
        case .inferred: return "AI 推断"
        case .unverified: return "未验证"
        case .obsolete: return "已失效"
        }
    }
}

struct OpsKnowledgeEntry: Codable, Equatable, Sendable, Identifiable {
    var id: UUID
    var title: String
    var symptom: String
    var environment: String
    var solution: String
    var verification: OpsKnowledgeVerification
    var sourceTaskID: UUID?
    var tags: String
    var createdAt: Date
    var updatedAt: Date
}

// MARK: 数据生命周期

/// 可配置的保留策略（UserDefaults 持久化；数值不是写死的制度）。
struct OpsRetentionConfig: Codable, Equatable, Sendable {
    /// 原始高频采样（采集周期级）保留小时数
    var rawHours: Double = 24
    /// 低频原始采样（分钟聚合）保留天数
    var minuteDays: Double = 7
    /// 小时聚合保留天数
    var hourlyDays: Double = 90
    /// 天聚合保留天数
    var dailyDays: Double = 400
    /// 存储预算（MB）；超过只提示，不自动删最近数据
    var storageBudgetMB: Double = 2_048
    /// 单次清理最多删除行数（避免长事务阻塞 UI）
    var purgeBatchSize: Int = 5_000

    static let defaults = OpsRetentionConfig()
}

struct OpsMaintenanceLog: Codable, Equatable, Sendable, Identifiable {
    var id: UUID
    var kind: String
    var detail: String
    var freedRows: Int
    var createdAt: Date
}

struct OpsDatabaseStats: Equatable, Sendable {
    var rawSamples: Int
    var minuteSamples: Int
    var hourlyRollups: Int
    var dailyRollups: Int
    var alerts: Int
    var automationRuns: Int
    var reports: Int
    var knowledge: Int
    /// page_count × page_size
    var bytes: Int64

    var formattedBytes: String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

// MARK: 多服务器批量运维

enum OpsBatchState: String, Codable, Sendable {
    case running
    case completed
    case partial
    case failed
    case cancelled

    var label: String {
        switch self {
        case .running: return "执行中"
        case .completed: return "全部成功"
        case .partial: return "部分成功"
        case .failed: return "全部失败"
        case .cancelled: return "已取消"
        }
    }
}

struct OpsBatchTargetResult: Codable, Equatable, Sendable, Identifiable {
    var id: UUID { configID }
    var configID: UUID
    var configName: String
    var state: OpsBatchState
    var commandText: String
    /// 实际执行命令（仅进程内保留，用于失败重试；不持久化、不导出）
    var executionCommand: String = ""
    var output: String
    var errorText: String
    var startedAt: Date
    var finishedAt: Date?
    var connectionInstanceID: UUID?
}

struct OpsBatchRun: Codable, Equatable, Sendable, Identifiable {
    var id: UUID
    var operation: String
    var mode: AIApprovalMode
    var requestedConfigIDs: [UUID]
    var results: [OpsBatchTargetResult]
    var startedAt: Date
    var finishedAt: Date?

    var state: OpsBatchState {
        if finishedAt == nil { return .running }
        let done = results.filter { $0.state == .completed }.count
        let failed = results.filter { $0.state == .failed }.count
        if failed == 0 { return .completed }
        return done > 0 ? .partial : .failed
    }
}
