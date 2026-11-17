import Foundation
import Combine

// MARK: - AI 辅助（Phase 8A/8F）
//
// 只用于「解释」和「建议」。Provider 不可用时返回 nil，所有规则结论仍然可用。
// 不把 AI 文本写入指标、告警事实或验证结果。

@MainActor
final class OpsAIService {

    var providerStore: AIProviderStore?
    private let service = AIProviderService()
    var isAvailable: Bool {
        guard let store = providerStore, let provider = store.activeProvider else { return false }
        return provider.isEnabled && store.activeModel?.providerID == provider.id
    }

    func complete(system: String, user: String, maxTokens: Int = 900) async -> String? {
        guard let store = providerStore,
              let provider = store.activeProvider, provider.isEnabled,
              let model = store.activeModel, model.providerID == provider.id else {
            return nil
        }
        do {
            let response = try await service.chat(
                provider: provider,
                model: model,
                messages: [
                    AIChatMessage(role: .system, content: system),
                    AIChatMessage(role: .user, content: user)
                ],
                temperature: 0.2,
                maxTokens: maxTokens
            )
            let text = response.text.trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? nil : text
        } catch {
            return nil
        }
    }

    /// 健康报告解释：只允许基于给定事实做解释，不得编造未提供的指标。
    func healthNarrative(_ report: OpsHealthReport) async -> String? {
        let system = """
        你是服务器运维分析助手。只能依据用户提供的「事实数据」和「规则结论」解释现象，\
        不得编造未提供的指标或时间。明确区分事实与推断。输出简洁中文，不超过 300 字，包含：\
        1) 当前主要问题；2) 可能原因（标注为推断）；3) 建议的下一步检查。不要输出 Markdown 表格。
        """
        let facts = report.facts.map { "- \($0.metric)：\($0.value)（来源：\($0.source)）" }.joined(separator: "\n")
        let findings = report.findings.map { "- [\($0.severity.label)] \($0.title)：\($0.detail)" }.joined(separator: "\n")
        let user = """
        服务器：\(report.targetName)
        采集时间：\(OpsHealthAnalyzer.timeFormatter.string(from: report.dataCollectedAt ?? report.generatedAt))
        评分：\(report.score)（\(report.grade.label)）

        事实数据：
        \(facts.isEmpty ? "（无）" : facts)

        规则结论：
        \(findings.isEmpty ? "（无异常）" : findings)
        """
        return await complete(system: system, user: user, maxTokens: 600)
    }
}

// MARK: - 报告与知识库（Phase 8F）

@MainActor
final class ReportKnowledgeService: ObservableObject {

    @Published private(set) var reports: [OpsReport] = []
    @Published private(set) var knowledge: [OpsKnowledgeEntry] = []
    @Published var lastError: String?

    private let repository: OpsRepository?

    init(repository: OpsRepository?) {
        self.repository = repository
        reload()
    }

    func reload() {
        reports = repository?.reports(limit: 200) ?? []
        knowledge = repository?.knowledgeEntries() ?? []
    }

    // MARK: 报告

    @discardableResult
    func saveReport(kind: OpsReportKind,
                    configID: UUID?,
                    configName: String,
                    title: String,
                    body: String,
                    facts: [OpsEvidence]) -> OpsReport {
        let report = OpsReport(id: UUID(), kind: kind, configID: configID,
                               configName: configName, title: title, body: body,
                               facts: facts, createdAt: Date())
        try? repository?.insertReport(report)
        reload()
        return report
    }

    func reports(kind: OpsReportKind?) -> [OpsReport] {
        guard let kind else { return reports }
        return reports.filter { $0.kind == kind }
    }

    func deleteReport(_ id: UUID) {
        try? repository?.deleteReport(id: id)
        reload()
    }

    func automationReport(run: OpsAutomationRun,
                          task: OpsAutomationTask,
                          verification: String) -> OpsReport {
        var lines = [
            "# 自动化任务执行报告",
            "",
            "- 任务：\(task.name)",
            "- 服务器：\(task.configName)",
            "- 权限：\(run.permissionSummary)",
            "- 状态：\(run.state.label)",
            "- 开始：\(OpsHealthAnalyzer.timeFormatter.string(from: run.startedAt))",
            ""
        ]
        if !run.commandText.isEmpty {
            lines.append("## 执行命令（事实）")
            lines.append("```sh\n\(run.commandText)\n```")
            lines.append("")
        }
        if !run.resultText.isEmpty {
            lines.append("## 执行输出（事实）")
            lines.append("```\n\(String(run.resultText.prefix(8_000)))\n```")
            lines.append("")
        }
        lines.append("## 结果验证")
        lines.append(verification.isEmpty ? "未执行额外验证。" : verification)
        if !run.errorText.isEmpty {
            lines.append("")
            lines.append("## 错误")
            lines.append(run.errorText)
        }
        return saveReport(kind: .automation,
                          configID: task.configID,
                          configName: task.configName,
                          title: "\(task.name) · \(run.state.label)",
                          body: lines.joined(separator: "\n"),
                          facts: [])
    }

    func deploymentReport(run: OpsDeploymentRun, project: OpsDeploymentProject) -> OpsReport {
        var lines = [
            "# 部署报告",
            "",
            "- 项目：\(project.name)",
            "- 目标：\(project.configName)",
            "- 版本：\(run.version)",
            "- 状态：\(run.state.label)",
            "- 时间：\(OpsHealthAnalyzer.timeFormatter.string(from: run.createdAt))",
            ""
        ]
        if !run.precheckResult.isEmpty {
            lines.append("## 部署前检查（事实）")
            lines.append("```\n\(String(run.precheckResult.prefix(4_000)))\n```")
            lines.append("")
        }
        if !run.diffText.isEmpty {
            lines.append("## 配置差异（事实）")
            lines.append("```diff\n\(String(run.diffText.prefix(8_000)))\n```")
            lines.append("")
        }
        if !run.backupNote.isEmpty {
            lines.append("## 备份")
            lines.append(run.backupNote)
            lines.append("")
        }
        lines.append("## 部署后健康检查")
        lines.append(run.healthResult.isEmpty ? "未执行。" : "```\n\(String(run.healthResult.prefix(4_000)))\n```")
        return saveReport(kind: .deployment,
                          configID: project.configID,
                          configName: project.configName,
                          title: "部署 \(project.name) \(run.version) · \(run.state.label)",
                          body: lines.joined(separator: "\n"),
                          facts: [])
    }

    func comparisonReport(_ healthReports: [OpsHealthReport]) -> OpsReport {
        var lines = ["# 多服务器对比报告", ""]
        lines.append("| 服务器 | 评分 | 等级 | CPU | 内存 | 磁盘最高 |")
        lines.append("| --- | --- | --- | --- | --- | --- |")
        for report in healthReports.sorted(by: { $0.score < $1.score }) {
            let cpu = report.facts.first { $0.metric == "CPU 使用率" }?.value ?? "-"
            let mem = report.facts.first { $0.metric == "内存使用率" }?.value ?? "-"
            let disk = report.facts.first { $0.metric.hasPrefix("磁盘 ") }?.value ?? "-"
            lines.append("| \(report.targetName) | \(report.score) | \(report.grade.label) | \(cpu) | \(mem) | \(disk) |")
        }
        lines.append("")
        lines.append("评分最低的服务器：\(healthReports.min(by: { $0.score < $1.score })?.targetName ?? "-")")
        return saveReport(kind: .comparison, configID: nil, configName: "多服务器",
                          title: "多服务器健康对比", body: lines.joined(separator: "\n"),
                          facts: healthReports.flatMap { $0.facts })
    }

    func inspectionReport(_ healthReports: [OpsHealthReport]) -> OpsReport {
        var lines = ["# 巡检报告", ""]
        for report in healthReports {
            lines.append("## \(report.targetName)（\(report.score) · \(report.grade.label)）")
            lines.append(report.summary)
            for finding in report.findings {
                lines.append("- [\(finding.severity.label)] \(finding.title)：\(finding.detail)")
            }
            lines.append("")
        }
        return saveReport(kind: .inspection, configID: nil, configName: "多服务器",
                          title: "多服务器巡检", body: lines.joined(separator: "\n"),
                          facts: healthReports.flatMap { $0.facts })
    }

    // MARK: 知识库

    @discardableResult
    func recordKnowledge(title: String,
                         symptom: String,
                         environment: String,
                         solution: String,
                         verification: OpsKnowledgeVerification = .unverified,
                         sourceTaskID: UUID? = nil,
                         tags: String = "") -> OpsKnowledgeEntry {
        let entry = OpsKnowledgeEntry(id: UUID(), title: title, symptom: symptom,
                                      environment: environment, solution: solution,
                                      verification: verification,
                                      sourceTaskID: sourceTaskID, tags: tags,
                                      createdAt: Date(), updatedAt: Date())
        try? repository?.upsertKnowledge(entry)
        reload()
        return entry
    }

    func updateKnowledge(_ entry: OpsKnowledgeEntry) {
        var updated = entry
        updated.updatedAt = Date()
        try? repository?.upsertKnowledge(updated)
        reload()
    }

    func deleteKnowledge(_ id: UUID) {
        try? repository?.deleteKnowledge(id: id)
        reload()
    }

    /// 从一次执行生成知识草稿：默认「未验证」，绝不把一次失败或未经确认的建议写成成功知识。
    @discardableResult
    func draftKnowledge(from run: OpsAutomationRun,
                        task: OpsAutomationTask,
                        succeeded: Bool) -> OpsKnowledgeEntry {
        let verification: OpsKnowledgeVerification = succeeded ? .inferred : .unverified
        return recordKnowledge(
            title: "\(task.name) · \(task.configName)",
            symptom: succeeded ? "" : run.errorText,
            environment: "\(task.configName)",
            solution: run.commandText + (run.resultText.isEmpty ? "" : "\n\n输出：\n" + String(run.resultText.prefix(1_000))),
            verification: verification,
            sourceTaskID: task.id,
            tags: task.permission.preset.rawValue
        )
    }

    // MARK: 检索

    /// 关键词 + 环境筛选；越匹配越靠前。返回来源与可信度供 UI 明示。
    func search(query: String,
                environment: String = "",
                includeObsolete: Bool = false) -> [OpsKnowledgeEntry] {
        let terms = query.lowercased()
            .split(whereSeparator: { $0.isWhitespace || $0 == "," })
            .map(String.init)
            .filter { !$0.isEmpty }
        var scored: [(entry: OpsKnowledgeEntry, score: Int)] = []
        for entry in knowledge {
            guard includeObsolete || entry.verification != .obsolete else { continue }
            guard environment.isEmpty || entry.environment.localizedCaseInsensitiveContains(environment) else {
                continue
            }
            var score = 0
            let haystack = "\(entry.title) \(entry.symptom) \(entry.tags) \(entry.solution)".lowercased()
            for term in terms where haystack.contains(term) {
                score += 2
            }
            if !environment.isEmpty, entry.environment.localizedCaseInsensitiveContains(environment) {
                score += 3
            }
            switch entry.verification {
            case .verified: score += 3
            case .userConfirmed: score += 2
            case .inferred: score += 1
            default: break
            }
            if terms.isEmpty || score > 0 {
                scored.append((entry, score))
            }
        }
        scored.sort { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            return lhs.entry.updatedAt > rhs.entry.updatedAt
        }
        return scored.map { $0.entry }
    }
}
