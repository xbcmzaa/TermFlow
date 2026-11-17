import Foundation

// MARK: - 结构化诊断报告摘要（Phase 12-B）
//
// 只从模型已输出的文本中提取事实，不推断、不补全、不生成数值：
// - 总体状态：仅当模型明确写出「正常 / 存在风险 / 异常 / 数据不足」时展示；
// - 关键指标：只取「关键指标」章节中的表格或 `名称：数值` 行；
// - 异常与建议数量：来自对应章节的条目数。
// 采集来源、工具、时间与退出码由任务面板（真实执行记录）提供，绝不写进报告正文冒充事实。

enum AIOverallStatus: String, Equatable, Sendable {
    case normal
    case atRisk
    case abnormal
    case insufficientData

    var label: String {
        switch self {
        case .normal: return "正常"
        case .atRisk: return "存在风险"
        case .abnormal: return "异常"
        case .insufficientData: return "数据不足"
        }
    }
}

struct AIDiagnosisMetric: Equatable, Sendable, Identifiable {
    let name: String
    let value: String
    var id: String { "\(name)|\(value)" }
}

struct AIDiagnosisReport: Equatable, Sendable {
    let status: AIOverallStatus?
    /// 结论的第一句（原文，不加工）
    let conclusion: String
    let metrics: [AIDiagnosisMetric]
    let findingCount: Int
    let suggestionCount: Int

    var hasSummary: Bool {
        status != nil || !metrics.isEmpty || findingCount > 0 || suggestionCount > 0
    }

    // MARK: 提取

    static func detect(from document: AIMessageDocument) -> AIDiagnosisReport? {
        var status: AIOverallStatus?
        var conclusion = ""
        var metrics: [AIDiagnosisMetric] = []
        var findingCount = 0
        var suggestionCount = 0

        for section in document.sections {
            let heading = section.heading ?? ""
            if status == nil, containsAny(heading, ["结论", "总体状态", "摘要", "概况"]) {
                let text = section.plainText.trimmingCharacters(in: .whitespacesAndNewlines)
                status = detectStatus(in: text)
                conclusion = firstSentence(text)
            }
            if containsAny(heading, ["关键指标", "核心指标", "指标"]) {
                metrics.append(contentsOf: extractMetrics(from: section.blocks))
            }
            if containsAny(heading, ["异常", "发现"]) {
                findingCount = max(findingCount, itemCount(section.blocks))
            }
            if containsAny(heading, ["处理建议", "建议", "处置"]) {
                suggestionCount = max(suggestionCount, itemCount(section.blocks))
            }
        }

        // 无标题的短回答也允许展示总体状态（如「服务器状态正常。」）
        if status == nil, !document.sections.isEmpty {
            let prefix = String(document.sections[0].plainText.prefix(120))
            status = detectStatus(in: prefix)
            if status != nil { conclusion = firstSentence(document.sections[0].plainText) }
        }

        let report = AIDiagnosisReport(status: status,
                                       conclusion: conclusion,
                                       metrics: Array(metrics.prefix(8)),
                                       findingCount: findingCount,
                                       suggestionCount: suggestionCount)
        return report.hasSummary ? report : nil
    }

    private static func containsAny(_ text: String, _ keywords: [String]) -> Bool {
        keywords.contains { text.contains($0) }
    }

    /// 状态判定：数据不足优先，其次异常、风险，最后正常；顺序避免「无异常」被误判为异常
    private static func detectStatus(in text: String) -> AIOverallStatus? {
        if containsAny(text, ["数据不足", "无法判断", "信息不足", "未采集到"]) {
            return .insufficientData
        }
        let hasNegationOfAbnormal = containsAny(text, ["未发现异常", "无异常", "没有异常", "无明显异常"])
        if !hasNegationOfAbnormal, containsAny(text, ["异常", "故障", "严重"]) {
            return .abnormal
        }
        let hasNegationOfRisk = containsAny(text, ["无风险", "没有风险", "无明显风险", "风险较低"])
        if !hasNegationOfRisk, containsAny(text, ["存在风险", "有风险", "风险", "偏高", "紧张"]) {
            return .atRisk
        }
        if containsAny(text, ["正常", "健康", "良好"]) {
            return .normal
        }
        return nil
    }

    private static func firstSentence(_ text: String) -> String {
        let normalized = text
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespaces)
        guard !normalized.isEmpty else { return "" }
        for separator in ["。", "；", ". "] {
            if let range = normalized.range(of: separator) {
                return String(normalized[..<range.upperBound])
            }
        }
        return String(normalized.prefix(80))
    }

    /// 指标来源：表格前两列，或 `名称：数值` 形式的列表行；跳过无数据占位
    private static func extractMetrics(from blocks: [AIMessageBlock]) -> [AIDiagnosisMetric] {
        var result: [AIDiagnosisMetric] = []
        for block in blocks {
            switch block {
            case .table(let headers, let rows):
                let nameIndex = 0
                let valueIndex = headers.count > 1 ? 1 : nil
                for row in rows {
                    guard row.count > nameIndex else { continue }
                    let name = row[nameIndex].trimmingCharacters(in: .whitespaces)
                    let value = valueIndex.flatMap { $0 < row.count ? row[$0] : nil } ?? ""
                    guard isUsable(name: name, value: value) else { continue }
                    result.append(AIDiagnosisMetric(name: name, value: value))
                }
            case .bulletList(let items), .orderedList(let items):
                for item in items {
                    if let metric = metric(fromLine: item) { result.append(metric) }
                }
            case .paragraph(let text):
                for line in text.components(separatedBy: "\n") {
                    if let metric = metric(fromLine: line) { result.append(metric) }
                }
            case .code, .quote, .heading, .divider:
                continue
            }
        }
        return result
    }

    private static func metric(fromLine line: String) -> AIDiagnosisMetric? {
        let separators = ["：", ":"]
        for separator in separators {
            guard let range = line.range(of: separator) else { continue }
            let name = String(line[..<range.lowerBound]).trimmingCharacters(in: .whitespaces)
            let value = String(line[range.upperBound...]).trimmingCharacters(in: .whitespaces)
            if isUsable(name: name, value: value) {
                return AIDiagnosisMetric(name: name, value: value)
            }
        }
        return nil
    }

    /// 名称非空、数值非占位、且不是长句子（避免把分析文本当成指标）
    private static func isUsable(name: String, value: String) -> Bool {
        guard !name.isEmpty, name.count <= 20, !value.isEmpty, value.count <= 32 else { return false }
        let placeholders = ["未采集", "无数据", "未知", "N/A", "n/a", "—", "-", "暂无"]
        return !placeholders.contains(where: { value == $0 || value.hasPrefix($0) })
    }

    /// 章节条目数：列表取条目数，表格取行的数量，段落按非空行数
    private static func itemCount(_ blocks: [AIMessageBlock]) -> Int {
        var count = 0
        for block in blocks {
            switch block {
            case .bulletList(let items), .orderedList(let items):
                count += items.count
            case .table(_, let rows):
                count += rows.count
            case .paragraph(let text):
                count += text.components(separatedBy: "\n").filter { !$0.isEmpty }.count
            case .heading, .code, .quote, .divider:
                continue
            }
        }
        return count
    }
}
