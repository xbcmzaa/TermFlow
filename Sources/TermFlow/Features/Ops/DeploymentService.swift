import Foundation
import Combine

// MARK: - 部署生命周期（Phase 8E）
//
// 检查 → 差异预览 → 备份 → 部署 → 健康验证 → 完成/失败/回滚。
// 所有变更都经过 AIExecutionGateway；回滚默认必须由用户显式触发。
// 失败时保留当前服务器状态与输出，不做「部署失败」一句话结论。

@MainActor
final class DeploymentService: ObservableObject {

    @Published private(set) var projects: [OpsDeploymentProject] = []
    @Published private(set) var runs: [OpsDeploymentRun] = []
    @Published private(set) var runningProjectIDs: Set<UUID> = []
    @Published private(set) var lastError: String?

    private let repository: OpsRepository?
    private let runtime: OpsRuntimeService
    private let reports: ReportKnowledgeService?

    var resolveConfigName: ((UUID) -> String?)?
    var expectedFingerprint: ((UUID) -> String?)?
    var onRunFinished: ((OpsDeploymentRun, OpsDeploymentProject) -> Void)?

    init(repository: OpsRepository?, runtime: OpsRuntimeService, reports: ReportKnowledgeService?) {
        self.repository = repository
        self.runtime = runtime
        self.reports = reports
        self.projects = repository?.deploymentProjects() ?? []
    }

    func reload() {
        projects = repository?.deploymentProjects() ?? []
    }

    // MARK: 项目管理

    @discardableResult
    func createProject(name: String, configID: UUID) -> OpsDeploymentProject? {
        guard let configName = resolveConfigName?(configID) else {
            lastError = "目标服务器不存在"
            return nil
        }
        let now = Date()
        let project = OpsDeploymentProject(
            id: UUID(), name: name.isEmpty ? "未命名部署" : name,
            configID: configID, configName: configName, version: "v1",
            notes: "", precheckCommand: "", deployCommand: "", healthCommand: "",
            backupCommand: "", rollbackCommand: "", diffCommand: "", targetPath: "",
            frozenFingerprint: expectedFingerprint?(configID),
            createdAt: now, updatedAt: now
        )
        try? repository?.upsertDeploymentProject(project)
        reload()
        return project
    }

    /// 保存项目。目标服务器变化属于重新绑定身份，必须显式确认；
    /// 确认后按新目标重新冻结 Host Key 指纹。
    @discardableResult
    func save(_ project: OpsDeploymentProject, rebindConfirmed: Bool = false) -> String? {
        if let existing = projects.first(where: { $0.id == project.id }),
           existing.configID != project.configID {
            guard rebindConfirmed else {
                lastError = "部署目标服务器已变化，需要重新确认绑定"
                return lastError
            }
            var rebound = project
            rebound.frozenFingerprint = expectedFingerprint?(project.configID)
            rebound.updatedAt = Date()
            do {
                try repository?.upsertDeploymentProject(rebound)
            } catch {
                lastError = error.localizedDescription
                return lastError
            }
            reload()
            return nil
        }
        var updated = project
        updated.updatedAt = Date()
        do {
            try repository?.upsertDeploymentProject(updated)
        } catch {
            lastError = error.localizedDescription
            return lastError
        }
        reload()
        return nil
    }

    func delete(_ id: UUID) {
        try? repository?.deleteDeploymentProject(id: id)
        reload()
    }

    func history(projectID: UUID) -> [OpsDeploymentRun] {
        repository?.deploymentRuns(projectID: projectID) ?? []
    }

    // MARK: 预览（只读，不产生部署记录）

    /// 变更内容预览：执行差异命令与部署前检查，返回可读文本。
    /// 不执行备份/部署/回滚，不修改服务器。
    func preview(_ project: OpsDeploymentProject, mode: AIApprovalMode = .readOnly) async -> String {
        guard !project.commandsUnavailable else {
            let reason = project.commandVaultError ?? "部署命令不可用，已阻止预览"
            lastError = reason
            return "无法预览：\(reason)"
        }
        var lines: [String] = []
        if !project.precheckCommand.isEmpty {
            let result = await runtime.run(
                runID: UUID(), configID: project.configID,
                toolName: "deploy_precheck", title: "部署前检查",
                command: project.precheckCommand, purpose: "部署前只读检查",
                impact: "只读", declaredOperation: .readOnly("部署前检查"),
                mode: mode, timeout: 120
            )
            lines.append("部署前检查：\(result.isSuccess ? "通过" : "未通过")")
            lines.append(String(result.combinedOutput.prefix(4_000)))
            lines.append("")
        }
        if !project.diffCommand.isEmpty {
            let result = await runtime.run(
                runID: UUID(), configID: project.configID,
                toolName: "deploy_diff", title: "配置差异",
                command: project.diffCommand, purpose: "展示变更内容",
                impact: "只读", declaredOperation: .readOnly("配置差异"),
                mode: mode, timeout: 120
            )
            lines.append("配置差异：")
            lines.append(result.isSuccess ? String(result.combinedOutput.prefix(8_000)) : "差异命令失败：\(result.errorText)")
        }
        return lines.joined(separator: "\n")
    }

    // MARK: 执行

    func run(projectID: UUID, mode: AIApprovalMode) async {
        guard let project = projects.first(where: { $0.id == projectID }) else { return }
        guard !runningProjectIDs.contains(projectID) else { return }
        guard !project.commandsUnavailable else {
            lastError = project.commandVaultError ?? "部署命令不可用，已阻止执行"
            return
        }
        guard !project.deployCommand.isEmpty else {
            lastError = "部署命令为空，无法执行"
            return
        }
        if let frozen = project.frozenFingerprint,
           let current = expectedFingerprint?(project.configID),
           frozen != current {
            lastError = "服务器身份已变化（Host Key 不匹配），已阻止部署"
            return
        }

        runningProjectIDs.insert(projectID)
        defer { runningProjectIDs.remove(projectID) }

        var run = OpsDeploymentRun(
            id: UUID(), projectID: project.id, configID: project.configID,
            version: project.version, state: .prechecking,
            precheckResult: "", healthResult: "", diffText: "", backupNote: "",
            rollbackOf: nil, taskID: nil, createdAt: Date(), finishedAt: nil
        )
        persist(run)

        // 1. 部署前检查
        if !project.precheckCommand.isEmpty {
            let precheck = await runtime.run(
                runID: run.id, configID: project.configID,
                toolName: "deploy_precheck", title: "部署前检查",
                command: project.precheckCommand, purpose: "部署前检查",
                impact: "只读", declaredOperation: .readOnly("部署前检查"),
                mode: mode, timeout: 120
            )
            run.precheckResult = String(precheck.combinedOutput.prefix(8_000))
            if !precheck.isSuccess {
                run.state = .failed
                run.finishedAt = Date()
                persist(run)
                finalize(project: project, run: run)
                return
            }
        }

        // 2. 差异
        if !project.diffCommand.isEmpty {
            let diff = await runtime.run(
                runID: run.id, configID: project.configID,
                toolName: "deploy_diff", title: "配置差异",
                command: project.diffCommand, purpose: "记录变更内容",
                impact: "只读", declaredOperation: .readOnly("配置差异"),
                mode: mode, timeout: 120
            )
            run.diffText = diff.isSuccess ? String(diff.combinedOutput.prefix(16_000))
                : "差异命令失败：\(diff.errorText)"
            persist(run)
        }

        // 3. 备份
        if !project.backupCommand.isEmpty {
            let backup = await runtime.run(
                runID: run.id, configID: project.configID,
                toolName: "deploy_backup", title: "部署前备份",
                command: project.backupCommand, purpose: "部署前备份",
                impact: "创建备份文件", declaredOperation: AICommandAnalyzer.analyze(project.backupCommand, isScript: true),
                mode: mode, timeout: 300
            )
            if backup.remoteState == .unknown {
                run.state = .interrupted
                run.backupNote = "备份命令远端状态未知：\(backup.errorText)"
                run.finishedAt = Date()
                persist(run)
                finalize(project: project, run: run)
                return
            }
            guard backup.isSuccess else {
                run.state = .failed
                run.backupNote = "备份失败，未执行部署变更。\n\(backup.combinedOutput)"
                run.finishedAt = Date()
                persist(run)
                finalize(project: project, run: run)
                return
            }
            run.backupNote = "备份命令成功（退出码 0）。未自动验证备份可恢复性，回滚前需人工确认备份完整。"
            persist(run)
        } else {
            run.backupNote = "未配置备份命令；本次部署没有自动备份。"
        }

        // 4. 部署
        run.state = .deploying
        persist(run)
        let deploy = await runtime.run(
            runID: run.id, configID: project.configID,
            toolName: "deploy_execute", title: "执行部署",
            command: project.deployCommand, purpose: "部署 \(project.name) \(project.version)",
            impact: "修改服务器内容", declaredOperation: AICommandAnalyzer.analyze(project.deployCommand, isScript: true),
            mode: mode, timeout: 600
        )

        if deploy.remoteState == .unknown {
            run.state = .interrupted
            run.finishedAt = Date()
            run.healthResult = "部署命令远端状态未知，未执行部署后验证。请人工核对服务器状态后再决定回滚。"
            persist(run)
            finalize(project: project, run: run)
            return
        }
        if !deploy.executed || deploy.exitCode != 0 {
            run.state = .failed
            run.finishedAt = Date()
            // 失败后仍尝试健康检查，明确展示当前服务器状态（不自动回滚）
            if !project.healthCommand.isEmpty {
                let health = await runtime.run(
                    runID: UUID(), configID: project.configID,
                    toolName: "deploy_health", title: "部署后健康检查",
                    command: project.healthCommand, purpose: "确认当前服务器状态",
                    impact: "只读", declaredOperation: .readOnly("部署后健康检查"),
                    mode: mode, timeout: 120
                )
                run.healthResult = "部署命令失败（退出码 \(deploy.exitCode.map(String.init) ?? "-")）。\n当前服务器状态：\n\(health.combinedOutput)"
            } else {
                run.healthResult = "部署命令失败：\(deploy.errorText)"
            }
            persist(run)
            finalize(project: project, run: run)
            return
        }

        // 5. 验证
        run.state = .verifying
        persist(run)
        if !project.healthCommand.isEmpty {
            let health = await runtime.run(
                runID: UUID(), configID: project.configID,
                toolName: "deploy_health", title: "部署后健康检查",
                command: project.healthCommand, purpose: "验证部署结果",
                impact: "只读", declaredOperation: .readOnly("部署后健康检查"),
                mode: mode, timeout: 180
            )
            run.healthResult = String(health.combinedOutput.prefix(8_000))
            if !health.isSuccess {
                run.state = .failed
                run.finishedAt = Date()
                run.healthResult = "部署已执行，但健康检查未通过。\n" + run.healthResult
                persist(run)
                finalize(project: project, run: run)
                return
            }
        } else {
            run.healthResult = "未配置健康检查；仅确认部署命令退出码为 0。"
        }

        run.state = .completed
        run.finishedAt = Date()
        persist(run)
        finalize(project: project, run: run)
    }

    /// 回滚：必须由用户显式触发；执行后同样做健康验证。
    func rollback(runID: UUID, mode: AIApprovalMode) async {
        // 缓存中没有时按项目逐个查库（应用重启后 runs 只包含本次进程内的记录）
        let original = runs.first(where: { $0.id == runID }) ?? lookupRun(runID)
        guard let original,
              let project = projects.first(where: { $0.id == original.projectID }) else {
            lastError = "找不到对应的部署记录或项目"
            return
        }
        guard !project.rollbackCommand.isEmpty else {
            lastError = "该项目未配置回滚命令，无法自动回滚。请人工恢复备份。"
            return
        }
        guard !project.commandsUnavailable else {
            lastError = project.commandVaultError ?? "部署命令不可用，已阻止回滚"
            return
        }
        if let frozen = project.frozenFingerprint,
           let current = expectedFingerprint?(project.configID),
           frozen != current {
            lastError = "服务器身份已变化（Host Key 不匹配），已阻止回滚"
            return
        }
        var run = OpsDeploymentRun(
            id: UUID(), projectID: project.id, configID: project.configID,
            version: original.version, state: .deploying,
            precheckResult: "", healthResult: "", diffText: "", backupNote: "",
            rollbackOf: original.id, taskID: nil, createdAt: Date(), finishedAt: nil
        )
        persist(run)

        let result = await runtime.run(
            runID: run.id, configID: project.configID,
            toolName: "deploy_rollback", title: "执行回滚",
            command: project.rollbackCommand, purpose: "回滚部署 \(original.version)",
            impact: "恢复旧版本", declaredOperation: AICommandAnalyzer.analyze(project.rollbackCommand, isScript: true),
            mode: mode, timeout: 600
        )
        run.state = result.remoteState == .unknown ? .interrupted
            : (result.isSuccess ? .rolledBack : .rollbackFailed)
        run.healthResult = result.combinedOutput
        if run.state == .rollbackFailed, !project.healthCommand.isEmpty {
            // 回滚失败后明确展示服务器当前状态，而不是只报告「回滚失败」
            let health = await runtime.run(
                runID: UUID(), configID: project.configID,
                toolName: "rollback_health", title: "回滚失败后的状态检查",
                command: project.healthCommand, purpose: "确认回滚失败后的服务器状态",
                impact: "只读", declaredOperation: .readOnly("回滚失败状态检查"),
                mode: mode, timeout: 120
            )
            run.healthResult = "回滚命令失败。\n当前服务器状态：\n\(health.combinedOutput)"
        }
        run.finishedAt = Date()
        persist(run)
        finalize(project: project, run: run)
    }

    private func lookupRun(_ id: UUID) -> OpsDeploymentRun? {
        guard let repository else { return nil }
        for project in projects {
            if let run = repository.deploymentRuns(projectID: project.id).first(where: { $0.id == id }) {
                return run
            }
        }
        return nil
    }

    private func persist(_ run: OpsDeploymentRun) {
        if let index = runs.firstIndex(where: { $0.id == run.id }) {
            runs[index] = run
        } else {
            runs.insert(run, at: 0)
        }
        if runs.count > 100 { runs.removeLast(runs.count - 100) }
        try? repository?.insertDeploymentRun(run)
    }

    private func finalize(project: OpsDeploymentProject, run: OpsDeploymentRun) {
        onRunFinished?(run, project)
        if let reports {
            _ = reports.deploymentReport(run: run, project: project)
            if run.state == .failed || run.state == .rollbackFailed {
                _ = reports.recordKnowledge(
                    title: "部署失败：\(project.name) \(run.version)",
                    symptom: run.healthResult,
                    environment: project.configName,
                    solution: run.backupNote,
                    verification: .unverified,
                    sourceTaskID: project.id,
                    tags: "deployment,\(run.state.rawValue)"
                )
            }
        }
    }
}
