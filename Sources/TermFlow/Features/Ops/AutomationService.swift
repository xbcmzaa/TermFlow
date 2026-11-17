import Foundation
import Combine

// MARK: - 运维自动化与调度（Phase 8D）
//
// 调度器只负责「何时运行」；执行一律经 OpsRuntimeService → AIExecutionGateway。
// 权限在任务创建时冻结，后续聊天模式变化不会扩大任务权限。
// 应用重启后恢复任务；错过的任务只补一次（超过宽限直接跳过并记录），不会同时补跑全部。

@MainActor
final class AutomationService: ObservableObject {

    @Published private(set) var tasks: [OpsAutomationTask] = []
    @Published private(set) var runs: [OpsAutomationRun] = []
    @Published private(set) var runningTaskIDs: Set<UUID> = []
    @Published private(set) var lastError: String?
    @Published private(set) var schedulerRunning = false

    private let repository: OpsRepository?
    private let runtime: OpsRuntimeService
    private let alerts: AlertEngine?
    private let reports: ReportKnowledgeService?
    private let health: OpsHealthService?

    private var timer: Timer?
    private var retryWork: [UUID: Task<Void, Never>] = [:]
    /// 任务 → 当前运行记录 ID（用于暂停时取消真正在跑的网关调用）
    private var activeRunIDs: [UUID: UUID] = [:]

    /// 由 AppState 注入：解析服务器显示名（任务创建/执行时）
    var resolveConfigName: ((UUID) -> String?)?
    /// 由 AppState 注入：当前已知 Host Key 指纹
    var expectedFingerprint: ((UUID) -> String?)?
    /// 任务结束后回调（失败/中断通知、UI 刷新）
    var onRunFinished: ((OpsAutomationRun, OpsAutomationTask) -> Void)?

    private static let maxConcurrentRuns = 2
    private static let missedGraceSeconds: TimeInterval = 15 * 60

    init(repository: OpsRepository?,
         runtime: OpsRuntimeService,
         alerts: AlertEngine?,
         reports: ReportKnowledgeService?,
         health: OpsHealthService?) {
        self.repository = repository
        self.runtime = runtime
        self.alerts = alerts
        self.reports = reports
        self.health = health
    }

    // MARK: - 生命周期

    func start() {
        guard !schedulerRunning else { return }
        schedulerRunning = true
        loadTasks()
        runs = repository?.recentAutomationRuns(limit: 200) ?? []
        recoverInterruptedRuns()
        reconcileMissedRuns()
        timer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        tick()
    }

    /// 从数据库重新载入任务（启动与测试共用）
    func loadTasks() {
        tasks = repository?.automationTasks() ?? []
    }

    func stop() {
        timer?.invalidate(); timer = nil
        schedulerRunning = false
        for work in retryWork.values { work.cancel() }
        retryWork.removeAll()
    }

    func recoverInterruptedRuns() {
        guard let repository else { return }
        for var run in repository.recentAutomationRuns(limit: 200)
        where run.state == .running || run.state == .awaitingApproval {
            run.finishedAt = run.finishedAt ?? Date()
            if run.state == .awaitingApproval {
                // 等待审批时还没有进入执行阶段，不能宣称远端状态未知
                run.state = .blocked
                run.summary = "应用退出时等待审批，未执行"
                run.errorText = "审批未完成，命令未执行。"
                run.remoteState = nil
            } else {
                run.state = .interrupted
                run.summary = "应用退出时任务尚未结束"
                run.errorText = "执行状态未知；未自动重试，请人工核对服务器状态。"
                run.remoteState = .unknown
            }
            try? repository.insertAutomationRun(run)
        }
        runs = repository.recentAutomationRuns(limit: 200)
    }

    /// 启动时处理应用离线期间错过的计划：
    /// - 宽限内（15 分钟或一个周期）：记录一条「待补执行」，并把 nextRunAt 拉到现在，
    ///   由 tick 只执行一次；
    /// - 超出宽限：标记跳过并顺延到下一个周期，避免同时补跑全部过期任务。
    func reconcileMissedRuns(now: Date = Date()) {
        for var task in tasks where task.enabled {
            guard let next = task.nextRunAt, next < now else { continue }
            let overdue = now.timeIntervalSince(next)
            if overdue <= max(Self.missedGraceSeconds, task.intervalSeconds) {
                // 只补一次：把 nextRunAt 拉到当前时间，由 tick 立即执行一次真实任务。
                // 这里不写「补执行」运行记录，避免与实际执行记录重复并误标为已跳过。
                task.nextRunAt = now
                save(task)
            } else {
                persistRun(OpsAutomationRun(
                    id: UUID(), automationTaskID: task.id, aiTaskID: nil,
                    startedAt: now, finishedAt: now, state: .skipped,
                    summary: "应用离线期间错过计划（\(Int(overdue / 60)) 分钟），已跳过",
                    errorText: "", attempt: 0,
                    commandText: "", resultText: "", permissionSummary: task.permission.summary
                ))
                task.nextRunAt = now.addingTimeInterval(task.intervalSeconds)
                save(task)
            }
        }
    }

    private func tick() {
        guard schedulerRunning else { return }
        let now = Date()
        // 并发槽位必须在派发前同步预留：run() 在首次 await 前才写入 runningTaskIDs，
        // 若只读取 runningTaskIDs.count，同一轮 tick 会把所有到期任务一起放行。
        var slots = max(0, Self.maxConcurrentRuns - runningTaskIDs.count)
        for task in tasks where task.enabled {
            guard slots > 0 else { break }
            guard !runningTaskIDs.contains(task.id) else { continue }
            guard let next = task.nextRunAt, next <= now else { continue }
            slots -= 1
            Task { await self.run(taskID: task.id, isRetry: false) }
        }
    }

    // MARK: - 任务管理

    @discardableResult
    func createTask(name: String,
                    configID: UUID,
                    preset: OpsTaskPreset,
                    unit: String,
                    path: String,
                    port: Int,
                    mode: AIApprovalMode,
                    allowedMutation: Bool,
                    scheduleKind: OpsScheduleKind,
                    intervalSeconds: Double) -> OpsAutomationTask? {
        guard let configName = resolveConfigName?(configID) else {
            lastError = "目标服务器不存在，无法创建任务"
            return nil
        }
        let now = Date()
        let snapshot = OpsPermissionSnapshot(
            mode: mode,
            preset: preset,
            unit: unit,
            path: path,
            port: port,
            allowedMutation: allowedMutation && preset.isMutating && mode != .readOnly,
            riskCeiling: preset.isMutating ? .high : .low,
            allowedTools: [preset.rawValue],
            frozenAt: now
        )
        let task = OpsAutomationTask(
            id: UUID(),
            name: name.isEmpty ? "\(preset.label) · \(configName)" : name,
            enabled: true,
            configID: configID,
            configName: configName,
            scheduleKind: scheduleKind,
            intervalSeconds: max(60, intervalSeconds),
            nextRunAt: now.addingTimeInterval(max(60, intervalSeconds)),
            permission: snapshot,
            frozenFingerprint: expectedFingerprint?(configID),
            createdAt: now,
            updatedAt: now,
            lastRunAt: nil,
            lastState: nil
        )
        save(task)
        return task
    }

    /// 返回错误文案；nil 表示已保存。
    func updateTask(_ updated: OpsAutomationTask, expandConfirmed: Bool) -> String? {
        guard let existing = tasks.first(where: { $0.id == updated.id }) else {
            return "任务不存在"
        }
        let expanded = expandedPermission(from: existing.permission, to: updated.permission)
        let targetChanged = updated.configID != existing.configID
        if (expanded || targetChanged) && !expandConfirmed {
            return targetChanged
                ? "目标服务器已变化，需要重新确认授权"
                : "权限或操作范围扩大，需要重新确认授权"
        }
        let currentFingerprint = expectedFingerprint?(updated.configID)
        if let frozen = existing.frozenFingerprint,
           let currentFingerprint, frozen != currentFingerprint,
           !expandConfirmed {
            return "服务器身份已变化（Host Key 不匹配），需要重新确认"
        }
        var task = updated
        if task.permission.mode == .readOnly {
            task.permission.allowedMutation = false
        }
        task.updatedAt = Date()
        // 身份冻结：同一目标且当前指纹不可用时保留原冻结值，不因一次普通编辑降级为「无冻结」
        if targetChanged {
            task.frozenFingerprint = currentFingerprint
        } else {
            task.frozenFingerprint = currentFingerprint ?? existing.frozenFingerprint
        }
        task.nextRunAt = task.enabled
            ? Date().addingTimeInterval(task.intervalSeconds)
            : nil
        save(task)
        return nil
    }

    func setEnabled(_ id: UUID, enabled: Bool) {
        guard var task = tasks.first(where: { $0.id == id }) else { return }
        task.enabled = enabled
        task.updatedAt = Date()
        task.nextRunAt = enabled ? Date().addingTimeInterval(task.intervalSeconds) : nil
        save(task)
        if !enabled {
            // 暂停必须同时停止待执行的重试与正在执行的远端命令
            retryWork[id]?.cancel()
            retryWork[id] = nil
            if let runID = activeRunIDs[id] { runtime.cancel(runID: runID) }
            runningTaskIDs.remove(id)
        }
    }

    func delete(_ id: UUID) {
        retryWork[id]?.cancel()
        retryWork[id] = nil
        try? repository?.deleteAutomationTask(id: id)
        tasks.removeAll { $0.id == id }
        runs.removeAll { $0.automationTaskID == id }
    }

    func history(taskID: UUID) -> [OpsAutomationRun] {
        repository?.automationRuns(taskID: taskID, limit: 100)
            ?? runs.filter { $0.automationTaskID == taskID }
    }

    func runNow(_ id: UUID) {
        Task { await run(taskID: id, isRetry: false) }
    }

    private func expandedPermission(from old: OpsPermissionSnapshot,
                                    to new: OpsPermissionSnapshot) -> Bool {
        if modeRank(new.mode) > modeRank(old.mode) { return true }
        if new.allowedMutation && !old.allowedMutation { return true }
        if new.preset != old.preset { return true }
        if new.unit != old.unit || new.path != old.path || new.port != old.port { return true }
        if !Set(new.allowedTools).isSubset(of: Set(old.allowedTools)) { return true }
        return false
    }

    private func modeRank(_ mode: AIApprovalMode) -> Int {
        switch mode {
        case .readOnly: return 0
        case .manual: return 1
        case .fullAccess: return 2
        }
    }

    // MARK: - 执行

    func run(taskID: UUID, isRetry: Bool) async {
        guard let task = tasks.first(where: { $0.id == taskID }) else { return }
        guard !runningTaskIDs.contains(taskID) else { return }
        // 暂停的任务不再执行，包括已经排队的失败重试
        guard task.enabled else { return }

        let now = Date()
        var run = OpsAutomationRun(
            id: UUID(), automationTaskID: task.id, aiTaskID: nil,
            startedAt: now, finishedAt: nil, state: .running,
            summary: isRetry ? "重试执行" : "开始执行",
            errorText: "", attempt: isRetry ? 1 : 0,
            commandText: "", resultText: "",
            permissionSummary: task.permission.summary
        )

        guard let configName = resolveConfigName?(task.configID) else {
            run.state = .blocked
            run.finishedAt = Date()
            run.errorText = "目标服务器已删除，任务已暂停"
            run.summary = "被阻止"
            terminate(run, task: task, disable: true)
            return
        }
        _ = configName

        if let frozen = task.frozenFingerprint,
           let current = expectedFingerprint?(task.configID),
           frozen != current {
            run.state = .blocked
            run.finishedAt = Date()
            run.errorText = "服务器身份已变化（Host Key 不匹配），任务已暂停并要求重新确认"
            run.summary = "被阻止"
            terminate(run, task: task, disable: true)
            return
        }

        guard task.permission.allows(task.permission.preset.rawValue) else {
            run.state = .blocked
            run.finishedAt = Date()
            run.errorText = "当前任务未授权该操作（允许列表：\(task.permission.allowedTools.joined(separator: ", "))）"
            run.summary = "被阻止"
            terminate(run, task: task, disable: false)
            return
        }
        if task.permission.preset.isMutating && !task.permission.allowedMutation {
            run.state = .blocked
            run.finishedAt = Date()
            run.errorText = "只读任务不允许执行变更操作：\(task.permission.preset.label)"
            run.summary = "被阻止"
            terminate(run, task: task, disable: false)
            return
        }

        guard let command = OpsAutomationCommandBuilder.build(
            task: task,
            host: runtime.resolveConfig?(task.configID)?.host ?? "",
            port: task.permission.port
        ) else {
            run.state = .failed
            run.finishedAt = Date()
            run.errorText = "任务参数不完整（例如服务检查缺少服务名、备份缺少路径）"
            run.summary = "失败"
            terminate(run, task: task, disable: false)
            return
        }
        run.commandText = AICommandSecretMasker.masked(command.command)
        runningTaskIDs.insert(taskID)
        activeRunIDs[taskID] = run.id
        defer { activeRunIDs[taskID] = nil }
        persistRun(run)

        if task.permission.mode == .manual && task.permission.preset.isMutating {
            updateRun(run.id) { $0.summary = "等待用户批准" ; $0.state = .awaitingApproval }
        }

        let result = await runtime.run(
            runID: run.id,
            configID: task.configID,
            toolName: "automation_\(task.permission.preset.rawValue)",
            title: "自动化：\(task.permission.preset.label)",
            command: command.command,
            purpose: task.name,
            impact: task.permission.summary,
            declaredOperation: command.operation,
            mode: task.permission.mode,
            timeout: task.permission.preset.isMutating ? 300 : 60
        )
        runningTaskIDs.remove(taskID)

        var verification = ""
        var verified = result.isSuccess
        if result.isSuccess {
            verification = await verify(task: task, result: result)
            verified = !verification.isEmpty && !verification.hasPrefix("验证失败")
        }

        run.finishedAt = Date()
        run.resultText = String(result.combinedOutput.prefix(16_000))
        run.remoteState = result.remoteState
        run.commandText = AICommandSecretMasker.masked(command.command)

        if result.remoteState == .unknown {
            run.state = .interrupted
            run.groupSummary("远端状态未知：命令可能仍在运行，已停止自动重试，请人工核对。")
            run.errorText = result.errorText.isEmpty
                ? "SSH 通道中断或超时，无法确认远端进程是否已退出"
                : result.errorText
        } else if !result.executed {
            run.state = .blocked
            run.summary = "未执行"
            run.errorText = result.errorText
        } else if !verified {
            run.state = .failed
            run.summary = "执行完成但验证失败"
            run.errorText = verification.isEmpty ? "命令退出码 \(result.exitCode ?? -1)" : verification
        } else {
            run.state = .completed
            run.summary = "执行成功"
            run.errorText = ""
        }
        persistRun(run)

        var updated = task
        updated.lastRunAt = run.finishedAt
        updated.lastState = run.state
        updated.nextRunAt = Date().addingTimeInterval(task.intervalSeconds)
        save(updated)

        if let reports {
            _ = reports.automationReport(run: run, task: task, verification: verification)
            if task.permission.preset.isMutating {
                _ = reports.draftKnowledge(from: run, task: task, succeeded: run.state == .completed)
            }
        }

        // 失败重试：仅一次；远端状态未知绝不重试
        if run.state == .failed, run.attempt == 0, result.remoteState != .unknown {
            scheduleRetry(taskID: taskID)
        }
    }

    private func verify(task: OpsAutomationTask, result: OpsCommandResult) async -> String {
        let output = result.combinedOutput
        switch task.permission.preset {
        case .healthCheck:
            let markers = ["UPTIME", "MEM", "DISK", "LOAD"]
            let missing = markers.filter { !output.uppercased().contains($0) }
            return missing.isEmpty ? "健康检查输出完整" : "验证失败：缺少输出段落 \(missing.joined(separator: ", "))"
        case .diskCheck:
            return output.contains("/") ? "磁盘检查输出正常" : "验证失败：未取得磁盘信息"
        case .serviceCheck:
            let isActive = output.lowercased().contains("active")
            let restartCount = extractRestartCount(output)
            alerts?.reportServiceCheck(configID: task.configID,
                                       configName: task.configName,
                                       unit: task.permission.unit,
                                       isActive: isActive,
                                       restartCount: restartCount,
                                       output: output)
            return isActive ? "服务运行正常（重启计数 \(restartCount)）" : "服务未运行"
        case .processCheck:
            let missing = output.contains("PROCESS_NOT_FOUND")
            alerts?.reportProcessCheck(configID: task.configID,
                                       configName: task.configName,
                                       process: task.permission.unit,
                                       running: !missing,
                                       output: output)
            return missing ? "关键进程未运行" : "关键进程运行正常"
        case .certificateCheck:
            if let expiresAt = parseCertificateExpiry(output) {
                alerts?.reportCertificate(configID: task.configID,
                                          configName: task.configName,
                                          subject: task.permission.unit.isEmpty ? "证书" : task.permission.unit,
                                          expiresAt: expiresAt)
                let days = expiresAt.timeIntervalSinceNow / 86_400
                return String(format: "证书剩余 %.1f 天", days)
            }
            return "证书命令已执行，但无法解析到期时间"
        case .backup:
            let destination = OpsAutomationCommandBuilder.backupDestination(task: task)
            let check = await runtime.run(
                runID: UUID(),
                configID: task.configID,
                toolName: "verify_backup",
                title: "验证备份文件",
                command: "test -s \(OpsAutomationCommandBuilder.shellQuote(destination)) && echo BACKUP_OK",
                purpose: "确认备份文件存在且非空",
                impact: "只读检查",
                declaredOperation: .readOnly("验证备份文件"),
                mode: task.permission.mode,
                timeout: 30
            )
            return check.isSuccess && check.combinedOutput.contains("BACKUP_OK")
                ? "备份文件已验证：\(destination)"
                : "验证失败：备份文件不存在或为空"
        case .logCleanup:
            return "清理命令已执行；释放空间需结合磁盘指标确认，未自动宣称成功"
        }
    }

    private func scheduleRetry(taskID: UUID) {
        retryWork[taskID]?.cancel()
        retryWork[taskID] = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 60 * 1_000_000_000)
            guard !Task.isCancelled else { return }
            guard let self, self.tasks.first(where: { $0.id == taskID })?.enabled == true else { return }
            await self.run(taskID: taskID, isRetry: true)
        }
    }

    /// 未进入执行的终态处理：记录 run；需要时暂停任务，否则顺延到下一个周期，
    /// 避免被阻止/参数错误的任务每 10 秒重复产生执行记录。
    private func terminate(_ run: OpsAutomationRun, task: OpsAutomationTask, disable: Bool) {
        persistRun(run)
        if disable {
            setEnabledWithoutRunHistory(taskID: task.id, enabled: false)
            return
        }
        var updated = task
        updated.lastRunAt = run.finishedAt
        updated.lastState = run.state
        updated.nextRunAt = Date().addingTimeInterval(task.intervalSeconds)
        save(updated)
    }

    // MARK: - 持久化

    private func save(_ task: OpsAutomationTask) {
        if let index = tasks.firstIndex(where: { $0.id == task.id }) {
            tasks[index] = task
        } else {
            tasks.insert(task, at: 0)
        }
        try? repository?.upsertAutomationTask(task)
    }

    private func setEnabledWithoutRunHistory(taskID: UUID, enabled: Bool) {
        guard var task = tasks.first(where: { $0.id == taskID }) else { return }
        task.enabled = enabled
        task.nextRunAt = nil
        task.updatedAt = Date()
        save(task)
    }

    private func persistRun(_ run: OpsAutomationRun) {
        if let index = runs.firstIndex(where: { $0.id == run.id }) {
            runs[index] = run
        } else {
            runs.insert(run, at: 0)
        }
        if runs.count > 200 { runs.removeLast(runs.count - 200) }
        try? repository?.insertAutomationRun(run)
        if run.finishedAt != nil, let task = tasks.first(where: { $0.id == run.automationTaskID }) {
            onRunFinished?(run, task)
        }
    }

    private func updateRun(_ id: UUID, _ body: (inout OpsAutomationRun) -> Void) {
        guard var run = runs.first(where: { $0.id == id }) else { return }
        body(&run)
        persistRun(run)
    }

    // MARK: - 解析辅助

    private func extractRestartCount(_ output: String) -> Int {
        for line in output.split(separator: "\n") {
            if let value = Int(line.trimmingCharacters(in: .whitespaces)) { return value }
        }
        return 0
    }

    private func parseCertificateExpiry(_ output: String) -> Date? {
        guard let range = output.range(of: "notAfter=") else { return nil }
        let raw = output[range.upperBound...].split(separator: "\n").first.map(String.init) ?? ""
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "MMM d HH:mm:ss yyyy zzz"
        return formatter.date(from: raw.trimmingCharacters(in: .whitespaces))
    }
}

private extension OpsAutomationRun {
    mutating func groupSummary(_ text: String) {
        summary = text
    }
}

// MARK: - 预设命令

enum OpsAutomationCommandBuilder {

    struct Command {
        let command: String
        let operation: AIOperation
    }

    static func build(task: OpsAutomationTask, host: String, port: Int) -> Command? {
        let preset = task.permission.preset
        switch preset {
        case .healthCheck:
            let command = """
            echo "== UPTIME =="; uptime
            echo "== MEM =="; free -m
            echo "== DISK =="; df -kP
            echo "== LOAD =="; cat /proc/loadavg
            echo "== TOP =="; ps -eo pid,pcpu,pmem,comm --sort=-pcpu | head -n 8
            """
            return Command(command: command, operation: .readOnly("只读健康巡检"))
        case .diskCheck:
            let command = "echo \"== DISK ==\"; df -kP; echo \"== INODES ==\"; df -iP"
            return Command(command: command, operation: .readOnly("只读磁盘检查"))
        case .serviceCheck:
            guard !task.permission.unit.isEmpty else { return nil }
            let unit = shellQuote(task.permission.unit)
            let command = "systemctl is-active \(unit); systemctl show \(unit) -p NRestarts --value"
            return Command(command: command, operation: .readOnly("只读服务检查"))
        case .processCheck:
            guard !task.permission.unit.isEmpty else { return nil }
            let process = shellQuote(task.permission.unit)
            let command = "pgrep -a -x \(process) || echo PROCESS_NOT_FOUND"
            return Command(command: command, operation: .readOnly("只读进程检查"))
        case .certificateCheck:
            let targetHost = host.isEmpty ? "127.0.0.1" : host
            let targetPort = port > 0 ? port : 443
            let command = "openssl s_client -servername \(shellQuote(targetHost)) -connect \(shellQuote(targetHost)):\(targetPort) </dev/null 2>/dev/null | openssl x509 -noout -enddate -subject"
            return Command(command: command, operation: .readOnly("只读证书检查"))
        case .logCleanup:
            let path = task.permission.path.isEmpty ? "/var/log" : task.permission.path
            let command = "find \(shellQuote(path)) -type f -name '*.log' -mtime +7 -delete"
            return Command(command: command,
                           operation: AICommandAnalyzer.analyze(command, isScript: true))
        case .backup:
            guard !task.permission.path.isEmpty else { return nil }
            let destination = backupDestination(task: task)
            let command = "mkdir -p /var/backups && tar czf \(shellQuote(destination)) \(shellQuote(task.permission.path))"
            return Command(command: command,
                           operation: AICommandAnalyzer.analyze(command, isScript: true))
        }
    }

    static func backupDestination(task: OpsAutomationTask) -> String {
        "/var/backups/termflow-\(task.id.uuidString.prefix(8)).tar.gz"
    }

    static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
