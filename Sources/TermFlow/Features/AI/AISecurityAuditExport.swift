import Foundation

// MARK: - 审计导出与保留策略（Phase 9B）
//
// 导出：按当前筛选条件分页读取，统一脱敏后写入临时文件，成功后再移动到用户选择的位置；
// 失败时删除临时文件，不留下「看似完整」的半成品。
// 保留：默认保留全部；只有用户明确选择周期并确认后才清理，清理动作本身写审计。

enum AISecurityAuditExportFormat: String, CaseIterable, Identifiable, Sendable {
    case csv
    case json

    var id: String { rawValue }
    var label: String { self == .csv ? "CSV" : "JSON" }
    var fileExtension: String { rawValue }
}

enum AISecurityAuditExportError: LocalizedError {
    case repositoryUnavailable
    case tooManyRecords(Int)
    case writeFailed

    var errorDescription: String? {
        switch self {
        case .repositoryUnavailable: return "审计数据库不可用"
        case .tooManyRecords(let count): return "匹配记录过多（\(count) 条），请缩小筛选范围后再导出"
        case .writeFailed: return "导出文件写入失败，未生成完整文件"
        }
    }
}

@MainActor
enum AISecurityAuditExporter {

    /// 单次导出上限：超过时要求用户缩小范围，避免长时间占用主线程
    static let maxRecords = 20_000
    private static let pageSize = 500

    static func fetchAll(filter: AISecurityAuditFilter,
                         servers: [AIServerRef],
                         repository: AISecurityAuditRepository? = nil) throws -> [AISecurityAuditEvent] {
        guard let repo = repository ?? AISecurityAuditLog.shared.sharedRepository else {
            throw AISecurityAuditExportError.repositoryUnavailable
        }
        let total = try repo.count(filter: filter)
        guard total <= maxRecords else {
            throw AISecurityAuditExportError.tooManyRecords(total)
        }
        var events: [AISecurityAuditEvent] = []
        var offset = 0
        while offset < total {
            let page = try repo.events(filter: filter, limit: pageSize, offset: offset)
            if page.isEmpty { break }
            events.append(contentsOf: page)
            offset += page.count
        }
        _ = servers
        return events
    }

    static func export(filter: AISecurityAuditFilter,
                       format: AISecurityAuditExportFormat,
                       servers: [AIServerRef],
                       repository: AISecurityAuditRepository? = nil,
                       recordAudit: Bool = true,
                       to url: URL) throws -> Int {
        let events = try fetchAll(filter: filter, servers: servers, repository: repository)
        let names = dictionary(from: servers)
        let data: Data
        switch format {
        case .csv:
            data = Data(csv(events, serverNames: names).utf8)
        case .json:
            data = try json(events, serverNames: names)
        }
        try write(data, to: url)
        if recordAudit {
            AISecurityAuditLog.shared.record(
                type: .auditExported,
                result: "exported",
                metadata: "format=\(format.rawValue); count=\(events.count); filters=\(filterSummary(filter))"
            )
        }
        return events.count
    }

    /// 异步导出：数据库读取在主线程（快），序列化与写盘在后台线程
    static func exportAsync(filter: AISecurityAuditFilter,
                            format: AISecurityAuditExportFormat,
                            servers: [AIServerRef],
                            repository: AISecurityAuditRepository? = nil,
                            to url: URL,
                            recordAudit: Bool = true) async throws -> Int {
        let events = try fetchAll(filter: filter, servers: servers, repository: repository)
        let names = dictionary(from: servers)
        try await Task.detached(priority: .userInitiated) {
            let data: Data
            switch format {
            case .csv:
                data = Data(csv(events, serverNames: names).utf8)
            case .json:
                data = try json(events, serverNames: names)
            }
            try write(data, to: url)
        }.value
        if recordAudit {
            AISecurityAuditLog.shared.record(
                type: .auditExported,
                result: "exported",
                metadata: "format=\(format.rawValue); count=\(events.count); filters=\(filterSummary(filter))"
            )
        }
        return events.count
    }

    private nonisolated static func write(_ data: Data, to url: URL) throws {
        let temporary = url.deletingLastPathComponent()
            .appendingPathComponent(".termflow-audit-\(UUID().uuidString).tmp")
        do {
            try data.write(to: temporary, options: .atomic)
            if FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.removeItem(at: url)
            }
            try FileManager.default.moveItem(at: temporary, to: url)
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            throw AISecurityAuditExportError.writeFailed
        }
    }

    private nonisolated static func dictionary(from servers: [AIServerRef]) -> [UUID: String] {
        Dictionary(uniqueKeysWithValues: servers.map { ($0.id, $0.displayName) })
    }

    private nonisolated static func serverDisplayName(_ id: UUID?,
                                                      _ names: [UUID: String]) -> String {
        guard let id else { return "—" }
        if let name = names[id] { return name }
        return "已删除的服务器（\(id.uuidString.prefix(8))）"
    }

    // MARK: 序列化

    nonisolated static func csv(_ events: [AISecurityAuditEvent], servers: [AIServerRef]) -> String {
        csv(events, serverNames: dictionary(from: servers))
    }

    nonisolated static func csv(_ events: [AISecurityAuditEvent], serverNames: [UUID: String]) -> String {
        let header = ["时间", "事件类型", "事件分组", "服务器", "对话ID", "任务ID", "步骤ID",
                      "操作分类", "风险级别", "权限模式", "策略决定", "审批状态",
                      "执行结果", "原因", "补充信息"]
        var lines = [header.map(escape).joined(separator: ",")]
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        for event in events {
            let row = [
                formatter.string(from: event.timestamp),
                event.type.rawValue,
                event.type.groupLabel,
                serverDisplayName(event.targetConfigID, serverNames),
                event.conversationID?.uuidString ?? "",
                event.taskID?.uuidString ?? "",
                event.taskStepID?.uuidString ?? "",
                event.operationCategory,
                event.riskLevel,
                event.approvalMode?.rawValue ?? "",
                event.policyDecision,
                event.approvalStatus,
                event.result,
                event.reason,
                event.metadata
            ]
            lines.append(row.map { escape(safe($0)) }.joined(separator: ","))
        }
        return lines.joined(separator: "\r\n") + "\r\n"
    }

    nonisolated static func json(_ events: [AISecurityAuditEvent], servers: [AIServerRef]) throws -> Data {
        try json(events, serverNames: dictionary(from: servers))
    }

    nonisolated static func json(_ events: [AISecurityAuditEvent], serverNames: [UUID: String]) throws -> Data {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let items: [[String: Any]] = events.map { event in
            [
                "id": event.id.uuidString,
                "timestamp": formatter.string(from: event.timestamp),
                "eventType": event.type.rawValue,
                "eventGroup": event.type.groupLabel,
                "targetConfigID": event.targetConfigID?.uuidString ?? "",
                "serverName": serverDisplayName(event.targetConfigID, serverNames),
                "conversationID": event.conversationID?.uuidString ?? "",
                "taskID": event.taskID?.uuidString ?? "",
                "taskStepID": event.taskStepID?.uuidString ?? "",
                "operationCategory": safe(event.operationCategory),
                "riskLevel": safe(event.riskLevel),
                "approvalMode": event.approvalMode?.rawValue ?? "",
                "policyDecision": safe(event.policyDecision),
                "approvalStatus": safe(event.approvalStatus),
                "result": safe(event.result),
                "reason": safe(event.reason),
                "metadata": safe(event.metadata)
            ]
        }
        return try JSONSerialization.data(
            withJSONObject: ["exportedAt": formatter.string(from: Date()), "events": items],
            options: [.prettyPrinted, .sortedKeys]
        )
    }

    /// 二次脱敏：数据库写入前已脱敏，导出时再做一次，避免历史遗留值通过导出泄露。
    /// 使用统一入口（输出规则 + 命令参数规则），与任务记录/审计写入保持一致。
    private nonisolated static func safe(_ value: String) -> String {
        AISensitiveInfoMasker.persisted(value)
    }

    private nonisolated static func escape(_ value: String) -> String {
        guard value.contains(",") || value.contains("\"")
                || value.contains("\n") || value.contains("\r") else {
            return value
        }
        return "\"" + value.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    private nonisolated static func filterSummary(_ filter: AISecurityAuditFilter) -> String {
        var parts: [String] = []
        if filter.from != nil || filter.to != nil { parts.append("time") }
        if filter.targetConfigID != nil { parts.append("server") }
        if filter.conversationID != nil { parts.append("conversation") }
        if filter.taskID != nil { parts.append("task") }
        if !filter.types.isEmpty { parts.append("types=\(filter.types.count)") }
        if !filter.riskLevels.isEmpty { parts.append("risk=\(filter.riskLevels.count)") }
        if !filter.decisions.isEmpty { parts.append("decision=\(filter.decisions.sorted().joined(separator: "+"))") }
        if !filter.keyword.trimmingCharacters(in: .whitespaces).isEmpty { parts.append("keyword") }
        return parts.isEmpty ? "all" : parts.joined(separator: "&")
    }
}

@MainActor
enum AISecurityAuditRetention {

    static let defaultsKey = "termflow.ai.auditRetentionDays"
    static let options = [0, 90, 180, 365]

    static var days: Int {
        get { UserDefaults.standard.integer(forKey: defaultsKey) }
        set { UserDefaults.standard.set(newValue, forKey: defaultsKey) }
    }

    static func label(_ days: Int) -> String {
        days == 0 ? "保留全部" : "保留 \(days) 天"
    }

    static func cutoff(days: Int, now: Date = Date()) -> Date {
        Calendar.current.date(byAdding: .day, value: -days, to: now) ?? now
    }

    struct CleanupPreview: Equatable {
        let count: Int
        let oldest: Date?
        let cutoff: Date
    }

    static func preview(days: Int,
                        now: Date = Date(),
                        repository: AISecurityAuditRepository? = nil) -> CleanupPreview? {
        guard days > 0,
              let repo = repository ?? AISecurityAuditLog.shared.sharedRepository else { return nil }
        let cutoff = cutoff(days: days, now: now)
        let count = (try? repo.countEvents(before: cutoff)) ?? 0
        let oldest = try? repo.oldestTimestamp()
        return CleanupPreview(count: count, oldest: oldest, cutoff: cutoff)
    }

    /// 清理并写审计；返回删除条数
    @discardableResult
    static func cleanup(days: Int,
                        now: Date = Date(),
                        repository: AISecurityAuditRepository? = nil,
                        recordAudit: Bool = true) throws -> Int {
        guard days > 0,
              let repo = repository ?? AISecurityAuditLog.shared.sharedRepository else { return 0 }
        let cutoff = cutoff(days: days, now: now)
        let deleted = try repo.deleteEvents(before: cutoff)
        if deleted > 0, recordAudit {
            AISecurityAuditLog.shared.record(
                type: .auditRetentionCleanup,
                result: "cleaned",
                metadata: "days=\(days); deleted=\(deleted); cutoff=\(Int(cutoff.timeIntervalSince1970))"
            )
        }
        return deleted
    }
}
