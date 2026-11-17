import Foundation
import Combine

// MARK: - 运维中心聚合（Phase 8）
//
// 把采集、历史、健康分析、告警、自动化、部署、报告、多服务器串成一个应用级对象。
// 依赖方向：Ops 层 → Phase 7 网关；AppState 只注入解析闭包，不反向依赖 Ops 内部实现。

@MainActor
final class OpsCenterStore: ObservableObject {

    let runtime: OpsRuntimeService
    let health: OpsHealthService
    let alerts: AlertEngine
    let automation: AutomationService
    let deployment: DeploymentService
    let reports: ReportKnowledgeService
    let multiServer: MultiServerService
    let history: MonitorHistoryService

    let aiService = OpsAIService()
    private let repository: OpsRepository?
    private weak var monitor: MonitorManager?
    private var cancellables: Set<AnyCancellable> = []
    private var started = false

    init(monitor: MonitorManager, database: SQLiteDatabase?) {
        let repo = database.map { OpsRepository(database: $0) }
        self.repository = repo
        self.monitor = monitor
        self.runtime = OpsRuntimeService()
        let health = OpsHealthService(repository: repo)
        let alerts = AlertEngine(repository: repo)
        let reports = ReportKnowledgeService(repository: repo)
        self.health = health
        self.alerts = alerts
        self.reports = reports
        self.automation = AutomationService(repository: repo, runtime: runtime,
                                            alerts: alerts, reports: reports, health: health)
        self.deployment = DeploymentService(repository: repo, runtime: runtime, reports: reports)
        self.multiServer = MultiServerService(runtime: runtime, health: health,
                                              alerts: alerts, reports: reports, repository: repo)
        self.history = MonitorHistoryService(repository: repo, monitor: monitor, alerts: alerts)

        alerts.onNotify = { event in
            OpsNotificationCenter.shared.deliver(event)
        }
        automation.onRunFinished = { run, task in
            guard run.state == .failed || run.state == .interrupted || run.state == .blocked else { return }
            OpsNotificationCenter.shared.deliver(
                title: "自动化任务\(run.state.label)：\(task.name)",
                body: run.errorText.isEmpty ? (run.summary.isEmpty ? task.configName : run.summary) : run.errorText,
                critical: run.state == .interrupted
            )
        }
        deployment.onRunFinished = { run, project in
            guard run.state == .failed || run.state == .interrupted || run.state == .rollbackFailed else { return }
            OpsNotificationCenter.shared.deliver(
                title: "部署\(run.state.label)：\(project.name)",
                body: "版本 \(run.version) · \(project.configName)",
                critical: run.state == .interrupted
            )
        }
        health.narrativeProvider = { [weak self] report in
            guard let self else { return nil }
            return await self.aiService.healthNarrative(report)
        }
        health.sampleProvider = { [weak self] configID in
            guard let self else { return nil }
            return self.liveSample(configID: configID)
        }

        // 子对象变化 → 聚合对象变化（UI 统一刷新）
        let publishers: [ObservableObjectPublisher] = [
            health.objectWillChange,
            alerts.objectWillChange,
            automation.objectWillChange,
            deployment.objectWillChange,
            reports.objectWillChange,
            multiServer.objectWillChange,
            history.objectWillChange,
            runtime.objectWillChange
        ]
        for publisher in publishers {
            publisher
                .receive(on: RunLoop.main)
                .sink { [weak self] _ in self?.objectWillChange.send() }
                .store(in: &cancellables)
        }
    }

    /// 由 AppState 注入解析闭包（避免 Ops 层直接依赖 AppState）。
    func configure(resolveConfig: @escaping (UUID) -> SessionConfig?,
                   makeTarget: @escaping (SessionConfig) async -> AIExecutionTarget?,
                   expectedFingerprint: @escaping (UUID) -> String?,
                   sshConfigs: @escaping () -> [(id: UUID, name: String, host: String, group: String)],
                   configName: @escaping (UUID) -> String?,
                   providerStore: AIProviderStore) {
        runtime.resolveConfig = resolveConfig
        runtime.makeTarget = makeTarget
        runtime.expectedFingerprint = expectedFingerprint
        automation.resolveConfigName = configName
        automation.expectedFingerprint = expectedFingerprint
        deployment.resolveConfigName = configName
        deployment.expectedFingerprint = expectedFingerprint
        multiServer.loadSSHConfigs = sshConfigs
        multiServer.configName = configName
        aiService.providerStore = providerStore
    }

    func start() {
        guard !started else { return }
        started = true
        history.start()
        automation.start()
        multiServer.refreshConfigs()
    }

    func stop() {
        history.stop()
        automation.stop()
        started = false
    }

    // MARK: 便捷查询

    func liveSample(configID: UUID) -> OpsMetricSample? {
        guard let entry = monitor?.entry(for: configID),
              let updated = entry.session.lastUpdated,
              entry.session.phase == .connected else {
            return nil
        }
        return MonitorHistoryService.makeSample(configID: configID,
                                                metrics: entry.session.metrics,
                                                collectedAt: updated,
                                                configName: entry.session.config.displayName)
    }

    func currentSample(configID: UUID) -> OpsMetricSample? {
        liveSample(configID: configID) ?? repository?.latestSample(configID: configID)
    }

    var activeAlertCount: Int { alerts.activeEvents.count }

    var pendingApprovalCount: Int { runtime.pendingApprovals.count }
}
