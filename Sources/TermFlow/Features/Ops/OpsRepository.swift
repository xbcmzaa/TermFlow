import Foundation

// MARK: - 运维数据仓储（Phase 8，schema v15）
//
// 访问域与 Phase 7 仓储一致：MainActor 单线程使用，复用同一 SQLite 连接。
// 只做持久化，不做业务判断；未执行/未验证过的数据不会在这里被标记为成功。

@MainActor
final class OpsRepository {

    private let db: SQLiteDatabase
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    init(database: SQLiteDatabase) {
        self.db = database
        migrateDeploymentCommandsIfNeeded()
    }

    // MARK: - 编解码

    private func encode<T: Encodable>(_ value: T) -> String {
        guard let data = try? encoder.encode(value),
              let text = String(data: data, encoding: .utf8) else { return "null" }
        return text
    }

    private func decode<T: Decodable>(_ type: T.Type, _ text: String) -> T? {
        guard let data = text.data(using: .utf8) else { return nil }
        return try? decoder.decode(type, from: data)
    }

    private func optionalDate(_ timestamp: Double?) -> SQLValue {
        guard let timestamp else { return .null }
        return .real(timestamp)
    }

    private func optionalText(_ text: String?) -> SQLValue {
        guard let text, !text.isEmpty else { return .null }
        return .text(text)
    }

    // MARK: - 指标采样

    func insertSample(_ sample: OpsMetricSample, tier: String) throws {
        try db.run(
            """
            INSERT INTO monitor_sample(configID, tier, collectedAt, payload, connectionInstanceID)
            VALUES(?, ?, ?, ?, ?)
            """,
            [
                .text(sample.configID.uuidString),
                .text(tier),
                .real(sample.collectedAt.timeIntervalSince1970),
                .text(encode(sample)),
                optionalText(sample.connectionInstanceID?.uuidString)
            ]
        )
    }

    func latestSample(configID: UUID, tier: String = "raw") -> OpsMetricSample? {
        try? db.query(
            """
            SELECT payload FROM monitor_sample
            WHERE configID = ? AND tier = ?
            ORDER BY collectedAt DESC LIMIT 1
            """,
            [.text(configID.uuidString), .text(tier)]
        ) { row in
            decode(OpsMetricSample.self, row.text(0))
        }.compactMap { $0 }.first
    }

    func samples(configID: UUID,
                 tier: String = "raw",
                 from: Date? = nil,
                 to: Date? = nil,
                 limit: Int = 240) -> [OpsMetricSample] {
        var sql = """
        SELECT payload FROM monitor_sample
        WHERE configID = ? AND tier = ?
        """
        var args: [SQLValue] = [.text(configID.uuidString), .text(tier)]
        if let from {
            sql += " AND collectedAt >= ?"
            args.append(.real(from.timeIntervalSince1970))
        }
        if let to {
            sql += " AND collectedAt <= ?"
            args.append(.real(to.timeIntervalSince1970))
        }
        sql += " ORDER BY collectedAt DESC LIMIT ?"
        args.append(.int(Int64(max(1, limit))))
        let rows = (try? db.query(sql, args) { row in
            decode(OpsMetricSample.self, row.text(0))
        }) ?? []
        return rows.compactMap { $0 }
    }

    func sampleCount(tier: String, before: Date? = nil) -> Int {
        let sql: String
        var args: [SQLValue] = [.text(tier)]
        if let before {
            sql = "SELECT COUNT(*) FROM monitor_sample WHERE tier = ? AND collectedAt < ?"
            args.append(.real(before.timeIntervalSince1970))
        } else {
            sql = "SELECT COUNT(*) FROM monitor_sample WHERE tier = ?"
        }
        return Int((try? db.scalarInt(sql, args)) ?? 0)
    }

    /// 分批删除过期采样，避免一次删除大量行导致长时间持锁。
    @discardableResult
    func purgeSamples(tier: String, before: Date, batchSize: Int = 5_000) throws -> Int {
        var deleted = 0
        while true {
            let changed = try db.run(
                """
                DELETE FROM monitor_sample
                WHERE rowid IN (
                    SELECT rowid FROM monitor_sample
                    WHERE tier = ? AND collectedAt < ?
                    LIMIT ?
                )
                """,
                [.text(tier), .real(before.timeIntervalSince1970), .int(Int64(batchSize))]
            )
            deleted += Int(changed)
            if changed == 0 { break }
        }
        return deleted
    }

    func insertRollup(configID: UUID,
                      bucketSeconds: Int,
                      bucketStart: Date,
                      sample: OpsMetricSample,
                      sampleCount: Int) throws {
        try db.run(
            """
            INSERT OR REPLACE INTO monitor_rollup(
                configID, tier, bucketSeconds, bucketStart, payload, sampleCount
            ) VALUES(?, ?, ?, ?, ?, ?)
            """,
            [
                .text(configID.uuidString),
                .text("rollup"),
                .int(Int64(bucketSeconds)),
                .real(bucketStart.timeIntervalSince1970),
                .text(encode(sample)),
                .int(Int64(sampleCount))
            ]
        )
    }

    func rollups(configID: UUID,
                 bucketSeconds: Int,
                 from: Date,
                 limit: Int = 500) -> [OpsMetricSample] {
        let rows = (try? db.query(
            """
            SELECT payload FROM monitor_rollup
            WHERE configID = ? AND bucketSeconds = ? AND bucketStart >= ?
            ORDER BY bucketStart DESC LIMIT ?
            """,
            [.text(configID.uuidString),
             .int(Int64(bucketSeconds)),
             .real(from.timeIntervalSince1970),
             .int(Int64(max(1, limit)))]
        ) { row in
            decode(OpsMetricSample.self, row.text(0))
        }) ?? []
        return rows.compactMap { $0 }
    }

    func rollupCount(bucketSeconds: Int) -> Int {
        Int((try? db.scalarInt(
            "SELECT COUNT(*) FROM monitor_rollup WHERE bucketSeconds = ?",
            [.int(Int64(bucketSeconds))]
        )) ?? 0)
    }

    @discardableResult
    func purgeRollups(bucketSeconds: Int, before: Date, batchSize: Int = 2_000) throws -> Int {
        var deleted = 0
        while true {
            let changed = try db.run(
                """
                DELETE FROM monitor_rollup
                WHERE rowid IN (
                    SELECT rowid FROM monitor_rollup
                    WHERE bucketSeconds = ? AND bucketStart < ?
                    LIMIT ?
                )
                """,
                [.int(Int64(bucketSeconds)), .real(before.timeIntervalSince1970), .int(Int64(batchSize))]
            )
            deleted += Int(changed)
            if changed == 0 { break }
        }
        return deleted
    }

    // MARK: - 告警

    func upsertAlert(_ event: OpsAlertEvent) throws {
        try db.run(
            """
            INSERT INTO alert_event(
                id, configID, configName, ruleID, kind, severity, state, title, detail,
                dedupKey, evidenceJSON, firstSeenAt, lastSeenAt, acknowledgedAt,
                ignoredUntil, recoveredAt, closedAt
            ) VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                state = excluded.state,
                severity = excluded.severity,
                title = excluded.title,
                detail = excluded.detail,
                evidenceJSON = excluded.evidenceJSON,
                lastSeenAt = excluded.lastSeenAt,
                acknowledgedAt = excluded.acknowledgedAt,
                ignoredUntil = excluded.ignoredUntil,
                recoveredAt = excluded.recoveredAt,
                closedAt = excluded.closedAt
            """,
            [
                .text(event.id.uuidString),
                .text(event.configID.uuidString),
                .text(event.configName),
                .text(event.ruleID),
                .text(event.kind.rawValue),
                .text(event.severity.rawValue),
                .text(event.state.rawValue),
                .text(event.title),
                .text(event.detail),
                .text(event.dedupKey),
                .text(encode(event.evidence)),
                .real(event.firstSeenAt.timeIntervalSince1970),
                .real(event.lastSeenAt.timeIntervalSince1970),
                optionalDate(event.acknowledgedAt?.timeIntervalSince1970),
                optionalDate(event.ignoredUntil?.timeIntervalSince1970),
                optionalDate(event.recoveredAt?.timeIntervalSince1970),
                optionalDate(event.closedAt?.timeIntervalSince1970)
            ]
        )
    }

    func activeAlerts() -> [OpsAlertEvent] {
        (try? db.query(
            """
            SELECT id, configID, configName, ruleID, kind, severity, state, title, detail,
                   dedupKey, evidenceJSON, firstSeenAt, lastSeenAt, acknowledgedAt,
                   ignoredUntil, recoveredAt, closedAt
            FROM alert_event
            WHERE state IN ('firing', 'acknowledged', 'ignored')
            ORDER BY lastSeenAt DESC
            """
        ) { alertRow($0) }) ?? []
    }

    func recentAlerts(limit: Int = 200) -> [OpsAlertEvent] {
        (try? db.query(
            """
            SELECT id, configID, configName, ruleID, kind, severity, state, title, detail,
                   dedupKey, evidenceJSON, firstSeenAt, lastSeenAt, acknowledgedAt,
                   ignoredUntil, recoveredAt, closedAt
            FROM alert_event
            ORDER BY lastSeenAt DESC LIMIT ?
            """,
            [.int(Int64(max(1, limit)))]
        ) { alertRow($0) }) ?? []
    }

    func lastAlert(dedupKey: String) -> OpsAlertEvent? {
        (try? db.query(
            """
            SELECT id, configID, configName, ruleID, kind, severity, state, title, detail,
                   dedupKey, evidenceJSON, firstSeenAt, lastSeenAt, acknowledgedAt,
                   ignoredUntil, recoveredAt, closedAt
            FROM alert_event WHERE dedupKey = ?
            ORDER BY lastSeenAt DESC LIMIT 1
            """,
            [.text(dedupKey)]
        ) { alertRow($0) })?.first
    }

    func alertCount() -> Int {
        Int((try? db.scalarInt("SELECT COUNT(*) FROM alert_event")) ?? 0)
    }

    @discardableResult
    func purgeAlerts(before: Date) throws -> Int {
        try db.run(
            "DELETE FROM alert_event WHERE lastSeenAt < ? AND state IN ('recovered', 'closed')",
            [.real(before.timeIntervalSince1970)]
        ).intValue
    }

    private func alertRow(_ row: SQLRow) -> OpsAlertEvent {
        OpsAlertEvent(
            id: UUID(uuidString: row.text(0)) ?? UUID(),
            configID: UUID(uuidString: row.text(1)) ?? UUID(),
            configName: row.text(2),
            ruleID: row.text(3),
            kind: OpsAlertKind(rawValue: row.text(4)) ?? .custom,
            severity: OpsSeverity(rawValue: row.text(5)) ?? .warning,
            state: OpsAlertState(rawValue: row.text(6)) ?? .firing,
            title: row.text(7),
            detail: row.text(8),
            dedupKey: row.text(9),
            evidence: decode([OpsEvidence].self, row.text(10)) ?? [],
            firstSeenAt: Date(timeIntervalSince1970: row.double(11)),
            lastSeenAt: Date(timeIntervalSince1970: row.double(12)),
            acknowledgedAt: row.text(13).isEmpty ? nil : Date(timeIntervalSince1970: row.double(13)),
            ignoredUntil: row.text(14).isEmpty ? nil : Date(timeIntervalSince1970: row.double(14)),
            recoveredAt: row.text(15).isEmpty ? nil : Date(timeIntervalSince1970: row.double(15)),
            closedAt: row.text(16).isEmpty ? nil : Date(timeIntervalSince1970: row.double(16))
        )
    }

    // MARK: - 自动化任务

    func upsertAutomationTask(_ task: OpsAutomationTask) throws {
        let scope = AutomationScope(snapshot: task.permission)
        try db.run(
            """
            INSERT INTO automation_task(
                id, name, enabled, configID, configName, scheduleKind, intervalSeconds,
                nextRunAt, permissionMode, scopeJSON, allowedToolsJSON, riskCeiling,
                allowedMutation, createdAt, updatedAt, lastRunAt, lastState, frozenFingerprint
            ) VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                name = excluded.name,
                enabled = excluded.enabled,
                configID = excluded.configID,
                configName = excluded.configName,
                scheduleKind = excluded.scheduleKind,
                intervalSeconds = excluded.intervalSeconds,
                nextRunAt = excluded.nextRunAt,
                permissionMode = excluded.permissionMode,
                scopeJSON = excluded.scopeJSON,
                allowedToolsJSON = excluded.allowedToolsJSON,
                riskCeiling = excluded.riskCeiling,
                allowedMutation = excluded.allowedMutation,
                updatedAt = excluded.updatedAt,
                lastRunAt = excluded.lastRunAt,
                lastState = excluded.lastState,
                frozenFingerprint = excluded.frozenFingerprint
            """,
            [
                .text(task.id.uuidString),
                .text(task.name),
                .int(task.enabled ? 1 : 0),
                .text(task.configID.uuidString),
                .text(task.configName),
                .text(task.scheduleKind.rawValue),
                .int(Int64(task.intervalSeconds)),
                optionalDate(task.nextRunAt?.timeIntervalSince1970),
                .text(task.permission.mode.rawValue),
                .text(encode(scope)),
                .text(encode(task.permission.allowedTools)),
                .text(task.permission.riskCeiling.rawValue),
                .int(task.permission.allowedMutation ? 1 : 0),
                .real(task.createdAt.timeIntervalSince1970),
                .real(task.updatedAt.timeIntervalSince1970),
                optionalDate(task.lastRunAt?.timeIntervalSince1970),
                .text(task.lastState?.rawValue ?? ""),
                optionalText(task.frozenFingerprint)
            ]
        )
    }

    func automationTasks() -> [OpsAutomationTask] {
        (try? db.query(
            """
            SELECT id, name, enabled, configID, configName, scheduleKind, intervalSeconds,
                   nextRunAt, permissionMode, scopeJSON, allowedToolsJSON, riskCeiling,
                   allowedMutation, createdAt, updatedAt, lastRunAt, lastState, frozenFingerprint
            FROM automation_task
            ORDER BY createdAt DESC
            """
        ) { row in
            let scope = decode(AutomationScope.self, row.text(9)) ?? AutomationScope()
            let tools = decode([String].self, row.text(10)) ?? []
            return OpsAutomationTask(
                id: UUID(uuidString: row.text(0)) ?? UUID(),
                name: row.text(1),
                enabled: row.int(2) != 0,
                configID: UUID(uuidString: row.text(3)) ?? UUID(),
                configName: row.text(4),
                scheduleKind: OpsScheduleKind(rawValue: row.text(5)) ?? .interval,
                intervalSeconds: row.double(6),
                nextRunAt: row.text(7).isEmpty ? nil : Date(timeIntervalSince1970: row.double(7)),
                permission: OpsPermissionSnapshot(
                    mode: AIApprovalMode(persisted: row.text(8)),
                    preset: scope.preset,
                    unit: scope.unit,
                    path: scope.path,
                    port: scope.port,
                    allowedMutation: row.int(12) != 0,
                    riskCeiling: AIRiskLevel(rawValue: row.text(11)) ?? .medium,
                    allowedTools: tools,
                    frozenAt: scope.frozenAt
                ),
                frozenFingerprint: row.text(17).isEmpty ? nil : row.text(17),
                createdAt: Date(timeIntervalSince1970: row.double(13)),
                updatedAt: Date(timeIntervalSince1970: row.double(14)),
                lastRunAt: row.text(15).isEmpty ? nil : Date(timeIntervalSince1970: row.double(15)),
                lastState: OpsRunState(rawValue: row.text(16))
            )
        }) ?? []
    }

    func deleteAutomationTask(id: UUID) throws {
        try db.run("DELETE FROM automation_task WHERE id = ?", [.text(id.uuidString)])
    }

    func insertAutomationRun(_ run: OpsAutomationRun) throws {
        try db.run(
            """
            INSERT OR REPLACE INTO automation_run(
                id, automationTaskID, aiTaskID, startedAt, finishedAt, state, summary,
                errorText, attempt, commandText, resultText, permissionSummary, remoteState
            ) VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """,
            [
                .text(run.id.uuidString),
                .text(run.automationTaskID.uuidString),
                optionalText(run.aiTaskID?.uuidString),
                .real(run.startedAt.timeIntervalSince1970),
                optionalDate(run.finishedAt?.timeIntervalSince1970),
                .text(run.state.rawValue),
                .text(run.summary),
                .text(AISensitiveInfoMasker.persisted(run.errorText)),
                .int(Int64(run.attempt)),
                // 任务快照属于持久化出口：此处强制脱敏，避免调用方遗漏
                .text(AISensitiveInfoMasker.persisted(run.commandText)),
                .text(AISensitiveInfoMasker.persisted(run.resultText)),
                .text(run.permissionSummary),
                optionalText(run.remoteState?.rawValue)
            ]
        )
    }

    func automationRuns(taskID: UUID, limit: Int = 50) -> [OpsAutomationRun] {
        (try? db.query(
            """
            SELECT id, automationTaskID, aiTaskID, startedAt, finishedAt, state, summary,
                   errorText, attempt, commandText, resultText, permissionSummary, remoteState
            FROM automation_run WHERE automationTaskID = ?
            ORDER BY startedAt DESC LIMIT ?
            """,
            [.text(taskID.uuidString), .int(Int64(max(1, limit)))]
        ) { row in
            OpsAutomationRun(
                id: UUID(uuidString: row.text(0)) ?? UUID(),
                automationTaskID: UUID(uuidString: row.text(1)) ?? UUID(),
                aiTaskID: UUID(uuidString: row.text(2)),
                startedAt: Date(timeIntervalSince1970: row.double(3)),
                finishedAt: row.text(4).isEmpty ? nil : Date(timeIntervalSince1970: row.double(4)),
                state: OpsRunState(rawValue: row.text(5)) ?? .failed,
                summary: row.text(6),
                errorText: row.text(7),
                attempt: Int(row.int(8)),
                commandText: row.text(9),
                resultText: row.text(10),
                permissionSummary: row.text(11),
                remoteState: AIRemoteProcessState(rawValue: row.text(12))
            )
        }) ?? []
    }

    func recentAutomationRuns(limit: Int = 100) -> [OpsAutomationRun] {
        (try? db.query(
            """
            SELECT id, automationTaskID, aiTaskID, startedAt, finishedAt, state, summary,
                   errorText, attempt, commandText, resultText, permissionSummary, remoteState
            FROM automation_run ORDER BY startedAt DESC LIMIT ?
            """,
            [.int(Int64(max(1, limit)))]
        ) { row in
            OpsAutomationRun(
                id: UUID(uuidString: row.text(0)) ?? UUID(),
                automationTaskID: UUID(uuidString: row.text(1)) ?? UUID(),
                aiTaskID: UUID(uuidString: row.text(2)),
                startedAt: Date(timeIntervalSince1970: row.double(3)),
                finishedAt: row.text(4).isEmpty ? nil : Date(timeIntervalSince1970: row.double(4)),
                state: OpsRunState(rawValue: row.text(5)) ?? .failed,
                summary: row.text(6),
                errorText: row.text(7),
                attempt: Int(row.int(8)),
                commandText: row.text(9),
                resultText: row.text(10),
                permissionSummary: row.text(11),
                remoteState: AIRemoteProcessState(rawValue: row.text(12))
            )
        }) ?? []
    }

    func automationRunCount() -> Int {
        Int((try? db.scalarInt("SELECT COUNT(*) FROM automation_run")) ?? 0)
    }

    @discardableResult
    func purgeAutomationRuns(before: Date) throws -> Int {
        try db.run(
            "DELETE FROM automation_run WHERE startedAt < ?",
            [.real(before.timeIntervalSince1970)]
        ).intValue
    }

    // MARK: - 部署

    func upsertDeploymentProject(_ project: OpsDeploymentProject) throws {
        // 命令当前不可解密时禁止覆盖，避免把用户原始命令写成空值。
        guard !project.commandsUnavailable else { throw OpsCommandVault.Failure.locked }
        let payload = OpsCommandVault.Payload(project: project)
        let storedCommands: String
        if payload.isEmpty {
            // 全部为空：无需保存密文，顺手清理旧条目。
            OpsCommandVault.discard(projectID: project.id)
            storedCommands = ""
        } else {
            // 加密失败直接抛出：绝不退化为明文写入。
            storedCommands = try OpsCommandVault.seal(payload, projectID: project.id)
        }
        try db.run(
            """
            INSERT INTO deployment_project(
                id, name, configID, configName, version, notes, precheckCommand,
                deployCommand, healthCommand, backupCommand, rollbackCommand,
                diffCommand, targetPath, frozenFingerprint, createdAt, updatedAt
            ) VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                name = excluded.name,
                configID = excluded.configID,
                configName = excluded.configName,
                version = excluded.version,
                notes = excluded.notes,
                precheckCommand = excluded.precheckCommand,
                deployCommand = excluded.deployCommand,
                healthCommand = excluded.healthCommand,
                backupCommand = excluded.backupCommand,
                rollbackCommand = excluded.rollbackCommand,
                diffCommand = excluded.diffCommand,
                targetPath = excluded.targetPath,
                frozenFingerprint = excluded.frozenFingerprint,
                updatedAt = excluded.updatedAt
            """,
            [
                .text(project.id.uuidString),
                .text(project.name),
                .text(project.configID.uuidString),
                .text(project.configName),
                .text(project.version),
                .text(project.notes),
                .text(storedCommands),
                .text(storedCommands),
                .text(storedCommands),
                .text(storedCommands),
                .text(storedCommands),
                .text(storedCommands),
                .text(project.targetPath),
                optionalText(project.frozenFingerprint),
                .real(project.createdAt.timeIntervalSince1970),
                .real(project.updatedAt.timeIntervalSince1970)
            ]
        )
    }

    func deploymentProjects() -> [OpsDeploymentProject] {
        let rows: [(OpsDeploymentProject, [String])] = (try? db.query(
            """
            SELECT id, name, configID, configName, version, notes, precheckCommand,
                   deployCommand, healthCommand, backupCommand, rollbackCommand,
                   diffCommand, targetPath, frozenFingerprint, createdAt, updatedAt
            FROM deployment_project ORDER BY updatedAt DESC
            """
        ) { row in
            let project = OpsDeploymentProject(
                id: UUID(uuidString: row.text(0)) ?? UUID(),
                name: row.text(1),
                configID: UUID(uuidString: row.text(2)) ?? UUID(),
                configName: row.text(3),
                version: row.text(4),
                notes: row.text(5),
                precheckCommand: "",
                deployCommand: "",
                healthCommand: "",
                backupCommand: "",
                rollbackCommand: "",
                diffCommand: "",
                targetPath: row.text(12),
                frozenFingerprint: row.text(13).isEmpty ? nil : row.text(13),
                createdAt: Date(timeIntervalSince1970: row.double(14)),
                updatedAt: Date(timeIntervalSince1970: row.double(15))
            )
            return (project, [row.text(6), row.text(7), row.text(8),
                              row.text(9), row.text(10), row.text(11)])
        }) ?? []

        return rows.map { entry in
            var project = entry.0
            resolveCommands(for: &project, stored: entry.1)
            return project
        }
    }

    /// 把数据库中的命令表示（引用标记 / 旧明文）还原为内存模型。
    /// 密文不可用时标记 commandsUnavailable，由执行与保存路径 fail closed。
    private func resolveCommands(for project: inout OpsDeploymentProject, stored: [String]) {
        let nonEmpty = stored.filter { !$0.isEmpty }
        guard !nonEmpty.isEmpty else { return }
        let referenceCount = nonEmpty.filter { OpsCommandVault.isReference($0) }.count
        if referenceCount > 0, referenceCount < nonEmpty.count {
            // 同一行混用引用与明文（异常状态）：不猜测，按不可用处理。
            project.commandsUnavailable = true
            project.commandVaultError = OpsCommandVault.Failure.corrupted.localizedDescription
            return
        }
        if referenceCount == nonEmpty.count {
            do {
                var payload = try OpsCommandVault.resolve(projectID: project.id)
                payload.apply(to: &project)
            } catch {
                project.commandsUnavailable = true
                project.commandVaultError = (error as? LocalizedError)?.errorDescription
                    ?? "部署命令解密失败，已阻止执行"
            }
            return
        }
        // 旧版本明文：先加密迁移，再返回内存明文（执行能力不受影响）。
        let payload = OpsCommandVault.Payload(orderedValues: stored)
        do {
            let marker = try OpsCommandVault.seal(payload, projectID: project.id)
            try db.run(
                """
                UPDATE deployment_project
                SET precheckCommand = ?, deployCommand = ?, healthCommand = ?,
                    backupCommand = ?, rollbackCommand = ?, diffCommand = ?
                WHERE id = ?
                """,
                [.text(marker), .text(marker), .text(marker),
                 .text(marker), .text(marker), .text(marker),
                 .text(project.id.uuidString)]
            )
        } catch {
            // 迁移失败不删除、不改写明文；本次仍可执行，下次启动再试。
            project.commandVaultError = "部署命令尚未加密：\(error.localizedDescription)"
        }
        payload.apply(to: &project)
    }

    /// 启动时一次性把历史明文命令迁移为密文引用（幂等）。
    func migrateDeploymentCommandsIfNeeded() {
        let legacy: [(UUID, [String])] = (try? db.query(
            """
            SELECT id, precheckCommand, deployCommand, healthCommand,
                   backupCommand, rollbackCommand, diffCommand
            FROM deployment_project
            """
        ) { row in
            (UUID(uuidString: row.text(0)) ?? UUID(),
             [row.text(1), row.text(2), row.text(3), row.text(4), row.text(5), row.text(6)])
        }) ?? []
        for (id, values) in legacy {
            let nonEmpty = values.filter { !$0.isEmpty }
            guard !nonEmpty.isEmpty else { continue }
            guard !nonEmpty.contains(where: { OpsCommandVault.isReference($0) }) else { continue }
            let payload = OpsCommandVault.Payload(orderedValues: values)
            guard let marker = try? OpsCommandVault.seal(payload, projectID: id) else { continue }
            try? db.run(
                """
                UPDATE deployment_project
                SET precheckCommand = ?, deployCommand = ?, healthCommand = ?,
                    backupCommand = ?, rollbackCommand = ?, diffCommand = ?
                WHERE id = ?
                """,
                [.text(marker), .text(marker), .text(marker),
                 .text(marker), .text(marker), .text(marker),
                 .text(id.uuidString)]
            )
        }
    }

    func deleteDeploymentProject(id: UUID) throws {
        try db.run("DELETE FROM deployment_project WHERE id = ?", [.text(id.uuidString)])
        OpsCommandVault.discard(projectID: id)
    }

    func insertDeploymentRun(_ run: OpsDeploymentRun) throws {
        try db.run(
            """
            INSERT OR REPLACE INTO deployment_run(
                id, projectID, configID, version, state, precheckJSON, healthJSON,
                diffText, backupNote, rollbackOf, taskID, createdAt, finishedAt
            ) VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """,
            [
                .text(run.id.uuidString),
                .text(run.projectID.uuidString),
                .text(run.configID.uuidString),
                .text(run.version),
                .text(run.state.rawValue),
                .text(encode(run.precheckResult)),
                .text(encode(run.healthResult)),
                .text(run.diffText),
                .text(run.backupNote),
                optionalText(run.rollbackOf?.uuidString),
                optionalText(run.taskID?.uuidString),
                .real(run.createdAt.timeIntervalSince1970),
                optionalDate(run.finishedAt?.timeIntervalSince1970)
            ]
        )
    }

    func deploymentRuns(projectID: UUID, limit: Int = 50) -> [OpsDeploymentRun] {
        (try? db.query(
            """
            SELECT id, projectID, configID, version, state, precheckJSON, healthJSON,
                   diffText, backupNote, rollbackOf, taskID, createdAt, finishedAt
            FROM deployment_run WHERE projectID = ?
            ORDER BY createdAt DESC LIMIT ?
            """,
            [.text(projectID.uuidString), .int(Int64(max(1, limit)))]
        ) { row in
            OpsDeploymentRun(
                id: UUID(uuidString: row.text(0)) ?? UUID(),
                projectID: UUID(uuidString: row.text(1)) ?? UUID(),
                configID: UUID(uuidString: row.text(2)) ?? UUID(),
                version: row.text(3),
                state: OpsDeploymentState(rawValue: row.text(4)) ?? .planned,
                precheckResult: decode(String.self, row.text(5)) ?? "",
                healthResult: decode(String.self, row.text(6)) ?? "",
                diffText: row.text(7),
                backupNote: row.text(8),
                rollbackOf: UUID(uuidString: row.text(9)),
                taskID: UUID(uuidString: row.text(10)),
                createdAt: Date(timeIntervalSince1970: row.double(11)),
                finishedAt: row.text(12).isEmpty ? nil : Date(timeIntervalSince1970: row.double(12))
            )
        }) ?? []
    }

    @discardableResult
    func purgeDeploymentRuns(before: Date) throws -> Int {
        try db.run("DELETE FROM deployment_run WHERE createdAt < ?",
                   [.real(before.timeIntervalSince1970)]).intValue
    }

    // MARK: - 报告

    func insertReport(_ report: OpsReport) throws {
        try db.run(
            """
            INSERT OR REPLACE INTO report_record(
                id, kind, configID, configName, title, body, factsJSON, createdAt
            ) VALUES(?, ?, ?, ?, ?, ?, ?, ?)
            """,
            [
                .text(report.id.uuidString),
                .text(report.kind.rawValue),
                optionalText(report.configID?.uuidString),
                .text(report.configName),
                .text(report.title),
                .text(AISensitiveInfoMasker.persisted(report.body)),
                .text(encode(report.facts)),
                .real(report.createdAt.timeIntervalSince1970)
            ]
        )
    }

    func reports(kind: OpsReportKind? = nil, limit: Int = 100) -> [OpsReport] {
        var sql = """
        SELECT id, kind, configID, configName, title, body, factsJSON, createdAt
        FROM report_record
        """
        var args: [SQLValue] = []
        if let kind {
            sql += " WHERE kind = ?"
            args.append(.text(kind.rawValue))
        }
        sql += " ORDER BY createdAt DESC LIMIT ?"
        args.append(.int(Int64(max(1, limit))))
        return (try? db.query(sql, args) { row in
            OpsReport(
                id: UUID(uuidString: row.text(0)) ?? UUID(),
                kind: OpsReportKind(rawValue: row.text(1)) ?? .health,
                configID: UUID(uuidString: row.text(2)),
                configName: row.text(3),
                title: row.text(4),
                body: row.text(5),
                facts: decode([OpsEvidence].self, row.text(6)) ?? [],
                createdAt: Date(timeIntervalSince1970: row.double(7))
            )
        }) ?? []
    }

    func deleteReport(id: UUID) throws {
        try db.run("DELETE FROM report_record WHERE id = ?", [.text(id.uuidString)])
    }

    func reportCount() -> Int {
        Int((try? db.scalarInt("SELECT COUNT(*) FROM report_record")) ?? 0)
    }

    @discardableResult
    func purgeReports(before: Date) throws -> Int {
        try db.run("DELETE FROM report_record WHERE createdAt < ?",
                   [.real(before.timeIntervalSince1970)]).intValue
    }

    // MARK: - 知识库

    func upsertKnowledge(_ entry: OpsKnowledgeEntry) throws {
        try db.run(
            """
            INSERT INTO knowledge_entry(
                id, title, symptom, environment, solution, verification,
                sourceTaskID, tags, createdAt, updatedAt
            ) VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                title = excluded.title,
                symptom = excluded.symptom,
                environment = excluded.environment,
                solution = excluded.solution,
                verification = excluded.verification,
                sourceTaskID = excluded.sourceTaskID,
                tags = excluded.tags,
                updatedAt = excluded.updatedAt
            """,
            [
                .text(entry.id.uuidString),
                .text(entry.title),
                .text(AISensitiveInfoMasker.persisted(entry.symptom)),
                .text(entry.environment),
                .text(AISensitiveInfoMasker.persisted(entry.solution)),
                .text(entry.verification.rawValue),
                optionalText(entry.sourceTaskID?.uuidString),
                .text(entry.tags),
                .real(entry.createdAt.timeIntervalSince1970),
                .real(entry.updatedAt.timeIntervalSince1970)
            ]
        )
    }

    func knowledgeEntries(limit: Int = 500) -> [OpsKnowledgeEntry] {
        (try? db.query(
            """
            SELECT id, title, symptom, environment, solution, verification,
                   sourceTaskID, tags, createdAt, updatedAt
            FROM knowledge_entry ORDER BY updatedAt DESC LIMIT ?
            """,
            [.int(Int64(max(1, limit)))]
        ) { row in
            OpsKnowledgeEntry(
                id: UUID(uuidString: row.text(0)) ?? UUID(),
                title: row.text(1),
                symptom: row.text(2),
                environment: row.text(3),
                solution: row.text(4),
                verification: OpsKnowledgeVerification(rawValue: row.text(5)) ?? .unverified,
                sourceTaskID: UUID(uuidString: row.text(6)),
                tags: row.text(7),
                createdAt: Date(timeIntervalSince1970: row.double(8)),
                updatedAt: Date(timeIntervalSince1970: row.double(9))
            )
        }) ?? []
    }

    func deleteKnowledge(id: UUID) throws {
        try db.run("DELETE FROM knowledge_entry WHERE id = ?", [.text(id.uuidString)])
    }

    func knowledgeCount() -> Int {
        Int((try? db.scalarInt("SELECT COUNT(*) FROM knowledge_entry")) ?? 0)
    }

    // MARK: - 清理日志与容量

    func insertMaintenanceLog(_ log: OpsMaintenanceLog) throws {
        try db.run(
            "INSERT INTO maintenance_log(id, kind, detail, freedRows, createdAt) VALUES(?, ?, ?, ?, ?)",
            [.text(log.id.uuidString), .text(log.kind), .text(log.detail),
             .int(Int64(log.freedRows)), .real(log.createdAt.timeIntervalSince1970)]
        )
    }

    func maintenanceLogs(limit: Int = 50) -> [OpsMaintenanceLog] {
        (try? db.query(
            "SELECT id, kind, detail, freedRows, createdAt FROM maintenance_log ORDER BY createdAt DESC LIMIT ?",
            [.int(Int64(max(1, limit)))]
        ) { row in
            OpsMaintenanceLog(
                id: UUID(uuidString: row.text(0)) ?? UUID(),
                kind: row.text(1),
                detail: row.text(2),
                freedRows: Int(row.int(3)),
                createdAt: Date(timeIntervalSince1970: row.double(4))
            )
        }) ?? []
    }

    func databaseStats() -> OpsDatabaseStats {
        let pageCount = (try? db.scalarInt("PRAGMA page_count")) ?? 0
        let pageSize = (try? db.scalarInt("PRAGMA page_size")) ?? 0
        return OpsDatabaseStats(
            rawSamples: sampleCount(tier: "raw"),
            minuteSamples: sampleCount(tier: "minute"),
            hourlyRollups: rollupCount(bucketSeconds: 3_600),
            dailyRollups: rollupCount(bucketSeconds: 86_400),
            alerts: alertCount(),
            automationRuns: automationRunCount(),
            reports: reportCount(),
            knowledge: knowledgeCount(),
            bytes: pageCount * pageSize
        )
    }
}

// MARK: - 自动化范围持久化

/// 拆分存储：范围字段单独 JSON，避免权限字段被整体覆盖。
private struct AutomationScope: Codable {
    var preset: OpsTaskPreset = .healthCheck
    var unit: String = ""
    var path: String = ""
    var port: Int = 0
    var frozenAt: Date = Date()

    init() {}

    init(snapshot: OpsPermissionSnapshot) {
        preset = snapshot.preset
        unit = snapshot.unit
        path = snapshot.path
        port = snapshot.port
        frozenAt = snapshot.frozenAt
    }
}

private extension Int32 {
    var intValue: Int { Int(self) }
}
