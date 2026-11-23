import Foundation

// MARK: - AI 运维任务仓储（Phase 7，schema v12）
//
// 与聊天记录分开管理：任务/步骤用于执行审计，聊天记录只承载对话内容。
// 输出先做 UTF-8 安全截断再落库，避免单条记录无限增长。
// 访问域与 AIConversationRepository 一致：MainActor 单线程使用。

@MainActor
final class AITaskRepository {

    private let db: SQLiteDatabase

    init(database: SQLiteDatabase) {
        self.db = database
    }

    // MARK: 写入

    func insert(_ task: AITask) throws {
        try inTransaction {
            try db.run(
                """
                INSERT INTO ai_task(
                    id, conversationID, targetConfigID, targetName, targetHost,
                    targetUsername, targetPort, runtimeSessionID, connectionInstanceID,
                    providerID, providerName, modelID, modelName, approvalMode,
                    userRequest, planSummary, targetsJSON, state,
                    createdAt, startedAt, finishedAt, cancelReason,
                    assistantMessageID, generationID
                ) VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
                [
                    .text(task.id.uuidString),
                    .text(task.conversationID.uuidString),
                    optionalText(task.primaryTarget?.configID.uuidString),
                    .text(task.primaryTarget?.name ?? ""),
                    .text(task.primaryTarget?.host ?? ""),
                    .text(task.primaryTarget?.username ?? ""),
                    .int(Int64(task.primaryTarget?.port ?? 0)),
                    optionalText(task.primaryTarget?.runtimeSessionID?.uuidString),
                    optionalText(task.primaryTarget?.connectionInstanceID?.uuidString),
                    optionalText(task.providerID?.uuidString),
                    .text(task.providerName),
                    optionalText(task.modelID),
                    .text(task.modelName),
                    .text(task.approvalMode.rawValue),
                    // 用户请求与计划摘要可能包含粘贴的凭据：落库前统一脱敏（命令规则 + 输出规则）
                    .text(AISensitiveInfoMasker.persisted(task.userRequest)),
                    .text(AISensitiveInfoMasker.persisted(task.planSummary)),
                    .text(targetsJSON(task.targets)),
                    .text(task.state.rawValue),
                    .real(task.createdAt.timeIntervalSince1970),
                    optionalDate(task.startedAt),
                    optionalDate(task.finishedAt),
                    .text(task.cancelReason),
                    optionalText(task.assistantMessageID?.uuidString),
                    optionalText(task.generationID?.uuidString)
                ]
            )
            for step in task.steps {
                try insertStepRow(step)
            }
        }
    }

    func updateTask(_ task: AITask) throws {
        try db.run(
            """
            UPDATE ai_task
            SET planSummary = ?, state = ?, startedAt = ?, finishedAt = ?, cancelReason = ?,
                targetsJSON = ?
            WHERE id = ?
            """,
            [.text(AISensitiveInfoMasker.persisted(task.planSummary)),
             .text(task.state.rawValue),
             optionalDate(task.startedAt),
             optionalDate(task.finishedAt),
             .text(AISensitiveInfoMasker.persisted(task.cancelReason)),
             .text(targetsJSON(task.targets)),
             .text(task.id.uuidString)]
        )
    }

    func insertStep(_ step: AITaskStep) throws {
        try insertStepRow(step)
    }

    @discardableResult
    func updateStep(_ step: AITaskStep) throws -> Int32 {
        try db.run(
            """
            UPDATE ai_task_step
            SET state = ?, approvalState = ?, approvalDigest = ?, approvalAt = ?,
                approvalNote = ?, exitCode = ?, stdout = ?, stderr = ?,
                stdoutTruncated = ?, stderrTruncated = ?, startedAt = ?, finishedAt = ?,
                errorMessage = ?, commandText = ?, connectionInstanceID = ?, targetConfigID = ?
            WHERE id = ?
            """,
            [.text(step.state.rawValue),
             .text(step.approvalState.rawValue),
             optionalText(step.approvalDigest),
             optionalDate(step.approvalAt),
             .text(AISensitiveInfoMasker.persisted(step.approvalNote)),
             step.exitCode.map { SQLValue.int(Int64($0)) } ?? .null,
             .text(AISensitiveInfoMasker.persisted(step.stdout, truncated: step.stdoutTruncated)),
             .text(AISensitiveInfoMasker.persisted(step.stderr, truncated: step.stderrTruncated)),
             .int(step.stdoutTruncated ? 1 : 0),
             .int(step.stderrTruncated ? 1 : 0),
             optionalDate(step.startedAt),
             optionalDate(step.finishedAt),
             .text(AISensitiveInfoMasker.persisted(step.errorMessage)),
             .text(AISensitiveInfoMasker.persisted(step.commandText)),
             optionalText(step.connectionInstanceID?.uuidString),
             optionalText(step.targetConfigID?.uuidString),
             .text(step.id.uuidString)]
        )
    }

    // MARK: 查询

    func loadTasks(conversationID: UUID, limit: Int = 20) throws -> [AITask] {
        var tasks = try db.query(
            """
            SELECT id, conversationID, targetConfigID, targetName, targetHost,
                   targetUsername, targetPort, runtimeSessionID, connectionInstanceID,
                   providerID, providerName, modelID, modelName, approvalMode,
                   userRequest, planSummary, targetsJSON, state,
                   createdAt, startedAt, finishedAt, cancelReason,
                   assistantMessageID, generationID
            FROM ai_task
            WHERE conversationID = ?
            ORDER BY createdAt DESC, rowid DESC
            LIMIT ?
            """,
            [.text(conversationID.uuidString), .int(Int64(limit))]
        ) { row in
            Self.mapTask(row)
        }.compactMap { $0 }
        try attachSteps(to: &tasks)
        return tasks
    }

    func loadRecentTasks(limit: Int = 30) throws -> [AITask] {
        var tasks = try db.query(
            """
            SELECT id, conversationID, targetConfigID, targetName, targetHost,
                   targetUsername, targetPort, runtimeSessionID, connectionInstanceID,
                   providerID, providerName, modelID, modelName, approvalMode,
                   userRequest, planSummary, targetsJSON, state,
                   createdAt, startedAt, finishedAt, cancelReason,
                   assistantMessageID, generationID
            FROM ai_task
            ORDER BY createdAt DESC, rowid DESC
            LIMIT ?
            """,
            [.int(Int64(limit))]
        ) { row in
            Self.mapTask(row)
        }.compactMap { $0 }
        try attachSteps(to: &tasks)
        return tasks
    }

    private func attachSteps(to tasks: inout [AITask]) throws {
        for index in tasks.indices {
            tasks[index].steps = try loadSteps(taskID: tasks[index].id)
        }
    }

    func loadSteps(taskID: UUID) throws -> [AITaskStep] {
        try db.query(
            """
            SELECT id, taskID, sortKey, toolName, title, operationKind, risk,
                   commandText, state, approvalState, approvalDigest, approvalAt,
                   approvalNote, exitCode, stdout, stderr, stdoutTruncated,
                   stderrTruncated, startedAt, finishedAt, errorMessage,
                   connectionInstanceID, targetConfigID
            FROM ai_task_step
            WHERE taskID = ?
            ORDER BY sortKey
            """,
            [.text(taskID.uuidString)]
        ) { row in
            Self.mapStep(row)
        }.compactMap { $0 }
    }

    func deleteTasks(conversationID: UUID) throws {
        let ids = try db.query(
            "SELECT id FROM ai_task WHERE conversationID = ?",
            [.text(conversationID.uuidString)]
        ) { $0.text(0) }
        try inTransaction {
            for id in ids {
                try db.run("DELETE FROM ai_task_step WHERE taskID = ?", [.text(id)])
            }
            try db.run("DELETE FROM ai_task WHERE conversationID = ?",
                       [.text(conversationID.uuidString)])
        }
    }

    func deleteAllTasks() throws {
        try inTransaction {
            try db.run("DELETE FROM ai_task_step")
            try db.run("DELETE FROM ai_task")
        }
    }

    /// 重启恢复：未完成的任务一律标记 interrupted，不自动继续执行。
    @discardableResult
    func repairUnfinishedTasks() throws -> Int {
        let interrupted = AITaskState.interrupted.rawValue
        let states = [AITaskState.pending, .planning, .awaitingApproval,
                      .approved, .running, .verifying].map(\.rawValue)
        let placeholders = states.map { _ in "?" }.joined(separator: ", ")
        let taskCount = try db.run(
            "UPDATE ai_task SET state = ?, cancelReason = ? WHERE state IN (\(placeholders))",
            [.text(interrupted), .text("应用退出后任务状态恢复；未自动继续执行")] + states.map { SQLValue.text($0) }
        )
        try db.run(
            """
            UPDATE ai_task_step
            SET state = ?, errorMessage = ?
            WHERE state IN (?, ?, ?)
            """,
            [.text(AITaskStepState.cancelled.rawValue),
             .text("应用退出导致执行中断"),
             .text(AITaskStepState.pending.rawValue),
             .text(AITaskStepState.awaitingApproval.rawValue),
             .text(AITaskStepState.running.rawValue)]
        )
        return Int(taskCount)
    }

    // MARK: 内部

    private func insertStepRow(_ step: AITaskStep) throws {
        try db.run(
            """
            INSERT INTO ai_task_step(
                id, taskID, sortKey, toolName, title, operationKind, risk,
                commandText, state, approvalState, approvalDigest, approvalAt,
                approvalNote, exitCode, stdout, stderr, stdoutTruncated,
                stderrTruncated, startedAt, finishedAt, errorMessage,
                connectionInstanceID, targetConfigID
            ) VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """,
            [.text(step.id.uuidString),
             .text(step.taskID.uuidString),
             .int(Int64(step.sortKey)),
             .text(step.toolName),
             .text(step.title),
             .text(step.operationKind.rawValue),
             .text(step.risk.rawValue),
             .text(AISensitiveInfoMasker.persisted(step.commandText)),
             .text(step.state.rawValue),
             .text(step.approvalState.rawValue),
             optionalText(step.approvalDigest),
             optionalDate(step.approvalAt),
             .text(AISensitiveInfoMasker.persisted(step.approvalNote)),
             step.exitCode.map { SQLValue.int(Int64($0)) } ?? .null,
             .text(AISensitiveInfoMasker.persisted(step.stdout, truncated: step.stdoutTruncated)),
             .text(AISensitiveInfoMasker.persisted(step.stderr, truncated: step.stderrTruncated)),
             .int(step.stdoutTruncated ? 1 : 0),
             .int(step.stderrTruncated ? 1 : 0),
             optionalDate(step.startedAt),
             optionalDate(step.finishedAt),
             .text(AISensitiveInfoMasker.persisted(step.errorMessage)),
             optionalText(step.connectionInstanceID?.uuidString),
             optionalText(step.targetConfigID?.uuidString)]
        )
    }

    private func inTransaction(_ body: () throws -> Void) throws {
        try db.exec("BEGIN IMMEDIATE")
        do {
            try body()
            try db.exec("COMMIT")
        } catch {
            try? db.exec("ROLLBACK")
            throw error
        }
    }

    private func targetsJSON(_ targets: [AITaskTarget]) -> String {
        guard let data = try? JSONEncoder().encode(targets),
              let text = String(data: data, encoding: .utf8) else { return "[]" }
        return text
    }

    private func optionalText(_ value: String?) -> SQLValue {
        guard let value, !value.isEmpty else { return .null }
        return .text(value)
    }

    private func optionalDate(_ date: Date?) -> SQLValue {
        guard let date else { return .null }
        return .real(date.timeIntervalSince1970)
    }

    // MARK: 行映射

    private static func mapTask(_ row: SQLRow) -> AITask? {
        guard let id = UUID(uuidString: row.text(0)),
              let conversationID = UUID(uuidString: row.text(1)) else { return nil }
        let targets = decodeTargets(row.text(16))
        let state = AITaskState(rawValue: row.text(17)) ?? .interrupted
        let createdAt = Date(timeIntervalSince1970: row.double(18))
        var task = AITask(
            id: id,
            conversationID: conversationID,
            targets: targets,
            providerID: UUID(uuidString: row.text(9)),
            providerName: row.text(10),
            modelID: row.text(11).isEmpty ? nil : row.text(11),
            modelName: row.text(12),
            approvalMode: AIApprovalMode(persisted: row.text(13)),
            userRequest: row.text(14),
            planSummary: row.text(15),
            state: state,
            createdAt: createdAt,
            assistantMessageID: UUID(uuidString: row.text(22)),
            generationID: UUID(uuidString: row.text(23))
        )
        task.startedAt = row.double(19) > 0 ? Date(timeIntervalSince1970: row.double(19)) : nil
        task.finishedAt = row.double(20) > 0 ? Date(timeIntervalSince1970: row.double(20)) : nil
        task.cancelReason = row.text(21)
        return task
    }

    private static func decodeTargets(_ json: String) -> [AITaskTarget] {
        guard let data = json.data(using: .utf8),
              let targets = try? JSONDecoder().decode([AITaskTarget].self, from: data) else {
            return []
        }
        return targets
    }

    private static func mapStep(_ row: SQLRow) -> AITaskStep? {
        guard let id = UUID(uuidString: row.text(0)),
              let taskID = UUID(uuidString: row.text(1)) else { return nil }
        var step = AITaskStep(
            id: id,
            taskID: taskID,
            sortKey: Int(row.int(2)),
            toolName: row.text(3),
            title: row.text(4),
            operationKind: AIOperationKind(rawValue: row.text(5)) ?? .unknown,
            risk: AIRiskLevel(rawValue: row.text(6)) ?? .high,
            commandText: row.text(7),
            state: AITaskStepState(rawValue: row.text(8)) ?? .failed,
            approvalState: AIApprovalState(rawValue: row.text(9)) ?? .notRequired
        )
        step.approvalDigest = row.text(10).isEmpty ? nil : row.text(10)
        step.approvalAt = row.double(11) > 0 ? Date(timeIntervalSince1970: row.double(11)) : nil
        step.approvalNote = row.text(12)
        step.exitCode = row.text(13).isEmpty ? nil : Int(row.int(13))
        step.stdout = row.text(14)
        step.stderr = row.text(15)
        step.stdoutTruncated = row.int(16) != 0
        step.stderrTruncated = row.int(17) != 0
        step.startedAt = row.double(18) > 0 ? Date(timeIntervalSince1970: row.double(18)) : nil
        step.finishedAt = row.double(19) > 0 ? Date(timeIntervalSince1970: row.double(19)) : nil
        step.errorMessage = row.text(20)
        step.connectionInstanceID = UUID(uuidString: row.text(21))
        step.targetConfigID = UUID(uuidString: row.text(22))
        return step
    }
}
