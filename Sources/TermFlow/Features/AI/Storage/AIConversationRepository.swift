import Foundation

// MARK: - 仓储
//
// AI 对话历史仓储（SQLite，schema v11）。
// UI/Store 与仓储共用 AIConversation / AIConversationMessage，避免两套状态枚举。
// v11：ai_conversation.targetConfigID 保存每个对话的目标服务器选择；
// 该字段只是选择，不包含服务器身份绑定或上下文授权。
// 访问域与 SessionStore 一致：MainActor 单线程使用。
// 聊天内容绝不写入日志。

@MainActor
final class AIConversationRepository {

    private let db: SQLiteDatabase

    init(database: SQLiteDatabase) {
        self.db = database
    }

    // MARK: 查询

    /// 历史列表：按最近活动时间倒序；`messages` 为空，消息按需单独加载
    func loadConversations() -> [AIConversation] {
        (try? loadConversationsOrThrow()) ?? []
    }

    /// 读取失败可被调用方感知（Store 用于向用户提示历史不可用）
    func loadConversationsOrThrow() throws -> [AIConversation] {
        try db.query(
            """
            SELECT id, title, createdAt, updatedAt, targetConfigID, approvalMode,
                   targetConfigIDs, planningMode, providerID, modelID,
                   contextSummary, contextSummaryAt, contextSummaryCovered,
                   ownerConfigID
            FROM ai_conversation
            ORDER BY updatedAt DESC, createdAt DESC
            """,
            map: Self.mapConversation
        ).compactMap { $0 }
    }

    /// 单个对话的消息（按会话内稳定顺序）
    func loadMessages(conversationID: UUID) -> [AIConversationMessage] {
        (try? loadMessagesOrThrow(conversationID: conversationID)) ?? []
    }

    func loadMessagesOrThrow(conversationID: UUID) throws -> [AIConversationMessage] {
        try db.query(
            """
            SELECT id, conversationID, role, content, createdAt, sortKey,
                   state, endReason, providerID, providerName, modelID, modelName, reasoning
            FROM ai_message
            WHERE conversationID = ?
            ORDER BY sortKey
            """,
            [.text(conversationID.uuidString)],
            map: Self.mapMessage
        ).compactMap { $0 }
    }

    func conversationExists(id: UUID) -> Bool {
        let count = (try? db.scalarInt(
            "SELECT COUNT(*) FROM ai_conversation WHERE id = ?",
            [.text(id.uuidString)]
        )) ?? 0
        return count > 0
    }

    func messageCount(conversationID: UUID) -> Int {
        Int((try? db.scalarInt(
            "SELECT COUNT(*) FROM ai_message WHERE conversationID = ?",
            [.text(conversationID.uuidString)]
        )) ?? 0)
    }

    // MARK: 写入

    func insertConversation(_ conversation: AIConversation) throws {
        try db.run(
            """
            INSERT INTO ai_conversation(id, title, createdAt, updatedAt, targetConfigID,
                                        approvalMode, targetConfigIDs, planningMode,
                                        providerID, modelID,
                                        contextSummary, contextSummaryAt, contextSummaryCovered,
                                        ownerConfigID)
            VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """,
            [.text(conversation.id.uuidString),
             .text(conversation.title),
             .real(conversation.createdAt.timeIntervalSince1970),
             .real(conversation.updatedAt.timeIntervalSince1970),
             optionalText(conversation.targetConfigID?.uuidString),
             .text(conversation.approvalMode.rawValue),
             .text(Self.encodeTargets(conversation.targetConfigIDs)),
             .int(conversation.planningMode ? 1 : 0),
             optionalText(conversation.providerID?.uuidString),
             optionalText(conversation.modelID),
             .text(conversation.contextSummary),
             optionalReal(conversation.contextSummaryAt?.timeIntervalSince1970),
             .int(Int64(conversation.contextSummaryCovered)),
             optionalText(conversation.ownerConfigID?.uuidString)]
        )
    }

    /// 单独更新对话归属服务器（不触碰 targetConfigIDs，不改变执行授权）。
    func updateConversationOwner(id: UUID, ownerConfigID: UUID?) throws {
        try db.run(
            "UPDATE ai_conversation SET ownerConfigID = ? WHERE id = ?",
            [optionalText(ownerConfigID?.uuidString), .text(id.uuidString)]
        )
    }

    /// Phase 12-C：保存较早消息的本地摘要（只影响模型输入长度，不删除原始消息）。
    func updateConversationContextSummary(id: UUID,
                                          summary: String,
                                          at date: Date?,
                                          covered: Int) throws {
        try db.run(
            """
            UPDATE ai_conversation
            SET contextSummary = ?, contextSummaryAt = ?, contextSummaryCovered = ?
            WHERE id = ?
            """,
            [.text(summary),
             optionalReal(date?.timeIntervalSince1970),
             .int(Int64(max(0, covered))),
             .text(id.uuidString)]
        )
    }

    /// 更新对话的目标服务器选择（仅选择，不是身份绑定）。
    func updateConversationTarget(id: UUID, targetConfigID: UUID?) throws {
        try updateConversationTargets(id: id,
                                      targetConfigIDs: [targetConfigID].compactMap { $0 })
    }

    /// 多服务器选择：targetConfigIDs 为 JSON 数组；首项同步写入 targetConfigID 保持兼容。
    func updateConversationTargets(id: UUID, targetConfigIDs: [UUID]) throws {
        try db.run(
            "UPDATE ai_conversation SET targetConfigID = ?, targetConfigIDs = ? WHERE id = ?",
            [optionalText(targetConfigIDs.first?.uuidString),
             .text(Self.encodeTargets(targetConfigIDs)),
             .text(id.uuidString)]
        )
    }

    /// 计划模式开关（只影响后续工具执行，不改变已持久化的审批模式）。
    func updateConversationPlanningMode(id: UUID, enabled: Bool) throws {
        try db.run(
            "UPDATE ai_conversation SET planningMode = ? WHERE id = ?",
            [.int(enabled ? 1 : 0), .text(id.uuidString)]
        )
    }

    /// 更新对话的 AI 访问模式（Phase 7）。
    func updateConversationApprovalMode(id: UUID, mode: AIApprovalMode) throws {
        try db.run(
            "UPDATE ai_conversation SET approvalMode = ? WHERE id = ?",
            [.text(mode.rawValue), .text(id.uuidString)]
        )
    }

    /// schema 16：按会话保存模型选择。providerID 与 modelID 必须成对写入或成对清空。
    /// 任一为空字符串时按 nil 处理；更新不存在的会话由 SQLite 影响行数暴露（不静默成功）。
    func updateModelSelection(conversationID: UUID,
                              providerID: UUID?,
                              modelID: String?) throws {
        let normalizedProvider = providerID
        let normalizedModel = modelID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let pair: (UUID?, String?) = (normalizedProvider == nil || (normalizedModel ?? "").isEmpty)
            ? (nil, nil)
            : (normalizedProvider, normalizedModel)
        try db.run(
            "UPDATE ai_conversation SET providerID = ?, modelID = ? WHERE id = ?",
            [optionalText(pair.0?.uuidString),
             optionalText(pair.1),
             .text(conversationID.uuidString)]
        )
        let changes = try db.scalarInt("SELECT changes()")
        guard changes > 0 else {
            throw NSError(domain: "AIConversationRepository", code: 404,
                          userInfo: [NSLocalizedDescriptionKey: "会话不存在，模型选择未保存"])
        }
    }

    /// 事务写入：对话 + 首批消息（sortKey 从 0 递增）。
    /// 任一语句失败则整体回滚，避免出现半截对话。
    func insertConversation(_ conversation: AIConversation,
                            messages: [AIConversationMessage]) throws {
        try inTransaction {
            try insertConversation(conversation)
            for (offset, message) in messages.enumerated() {
                try insertMessageRow(message, conversationID: conversation.id,
                                     sortKey: Int64(offset))
            }
        }
    }

    /// 追加单条消息：sortKey 由会话内最大值 + 1 生成。
    func appendMessage(_ message: AIConversationMessage, conversationID: UUID) throws {
        let nextKey = try db.scalarInt(
            "SELECT COALESCE(MAX(sortKey), -1) + 1 FROM ai_message WHERE conversationID = ?",
            [.text(conversationID.uuidString)]
        )
        try insertMessageRow(message, conversationID: conversationID, sortKey: nextKey)
    }

    /// 事务追加多条消息（user + assistant 占位等）
    func appendMessages(_ messages: [AIConversationMessage], conversationID: UUID) throws {
        guard !messages.isEmpty else { return }
        try inTransaction {
            let base = try db.scalarInt(
                "SELECT COALESCE(MAX(sortKey), -1) + 1 FROM ai_message WHERE conversationID = ?",
                [.text(conversationID.uuidString)]
            )
            for (offset, message) in messages.enumerated() {
                try insertMessageRow(message, conversationID: conversationID,
                                     sortKey: base + Int64(offset))
            }
        }
    }

    /// 更新消息内容、状态、结束来源与 Provider/模型快照。
    func updateMessage(_ message: AIConversationMessage) throws {
        try db.run(
            """
            UPDATE ai_message
            SET content = ?, reasoning = ?, state = ?, endReason = ?,
                providerID = ?, providerName = ?, modelID = ?, modelName = ?
            WHERE id = ?
            """,
            [.text(message.content),
             .text(message.reasoning),
             .text(message.state.rawValue),
             stateValue(message.endReason),
             optionalText(message.providerID?.uuidString),
             .text(message.providerName),
             optionalText(message.modelID),
             .text(message.modelName),
             .text(message.id.uuidString)]
        )
    }

    func touchConversation(id: UUID, at date: Date = Date()) throws {
        try db.run(
            "UPDATE ai_conversation SET updatedAt = ? WHERE id = ?",
            [.real(date.timeIntervalSince1970), .text(id.uuidString)]
        )
    }

    func renameConversation(id: UUID, title: String, at date: Date = Date()) throws {
        try db.run(
            "UPDATE ai_conversation SET title = ?, updatedAt = ? WHERE id = ?",
            [.text(title), .real(date.timeIntervalSince1970), .text(id.uuidString)]
        )
    }

    // MARK: 删除

    func deleteConversation(id: UUID) throws {
        try db.run("DELETE FROM ai_conversation WHERE id = ?", [.text(id.uuidString)])
    }

    func deleteAllConversations() throws {
        try db.run("DELETE FROM ai_conversation")
    }

    func deleteMessages(conversationID: UUID) throws {
        try db.run("DELETE FROM ai_message WHERE conversationID = ?",
                   [.text(conversationID.uuidString)])
    }

    // MARK: 重启恢复

    /// 应用重启时把遗留的 streaming 消息转为 interrupted，保留已有内容。
    /// 不自动重试、不升级为 completed。返回转换条数。
    @discardableResult
    func repairUnfinishedMessages() throws -> Int {
        Int(try db.run(
            """
            UPDATE ai_message
            SET state = ?, endReason = NULL
            WHERE state = ?
            """,
            [.text(AIChatMessageState.interrupted.rawValue),
             .text(AIChatMessageState.streaming.rawValue)]
        ))
    }

    // MARK: 内部

    private func insertMessageRow(_ message: AIConversationMessage,
                                  conversationID: UUID,
                                  sortKey: Int64) throws {
        try db.run(
            """
            INSERT INTO ai_message(
                id, conversationID, role, content, createdAt, sortKey,
                state, endReason, providerID, providerName, modelID, modelName, reasoning
            ) VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """,
            [.text(message.id.uuidString),
             .text(conversationID.uuidString),
             .text(message.role.rawValue),
             .text(message.content),
             .real(message.createdAt.timeIntervalSince1970),
             .int(sortKey),
             .text(message.state.rawValue),
             stateValue(message.endReason),
             optionalText(message.providerID?.uuidString),
             .text(message.providerName),
             optionalText(message.modelID),
             .text(message.modelName),
             .text(message.reasoning)]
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

    private func stateValue(_ reason: AIStreamEndReason?) -> SQLValue {
        optionalText(reason?.rawValue)
    }

    private func optionalText(_ value: String?) -> SQLValue {
        guard let value, !value.isEmpty else { return .null }
        return .text(value)
    }

    private func optionalReal(_ value: TimeInterval?) -> SQLValue {
        guard let value else { return .null }
        return .real(value)
    }

    // MARK: 行映射

    /// 服务器选择列表编码：JSON 字符串数组（空列表存 `[]`）
    private static func encodeTargets(_ ids: [UUID]) -> String {
        let values = ids.map(\.uuidString)
        guard let data = try? JSONEncoder().encode(values),
              let text = String(data: data, encoding: .utf8) else { return "[]" }
        return text
    }

    private static func decodeTargets(_ raw: String, fallback: UUID?) -> [UUID] {
        guard let data = raw.data(using: .utf8),
              let values = try? JSONDecoder().decode([String].self, from: data) else {
            return [fallback].compactMap { $0 }
        }
        let ids = values.compactMap(UUID.init(uuidString:))
        return ids.isEmpty ? [fallback].compactMap { $0 } : ids
    }

    private static func mapConversation(_ row: SQLRow) -> AIConversation? {
        guard let id = UUID(uuidString: row.text(0)) else { return nil }
        let legacyTarget = UUID(uuidString: row.text(4))
        return AIConversation(
            id: id,
            title: row.text(1),
            messages: [],
            createdAt: Date(timeIntervalSince1970: row.double(2)),
            updatedAt: Date(timeIntervalSince1970: row.double(3)),
            targetConfigIDs: decodeTargets(row.text(6), fallback: legacyTarget),
            ownerConfigID: Self.normalizedUUID(row.text(13)),
            approvalMode: AIApprovalMode(persisted: row.text(5)),
            planningMode: row.int(7) != 0,
            providerID: Self.normalizedUUID(row.text(8)),
            modelID: Self.normalizedModelID(row.text(9)),
            contextSummary: row.text(10),
            contextSummaryAt: row.double(11) > 0
                ? Date(timeIntervalSince1970: row.double(11)) : nil,
            contextSummaryCovered: Int(row.int(12))
        )
    }

    /// 空字符串 / NULL 均视为“未选择模型”
    private static func normalizedUUID(_ raw: String) -> UUID? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : UUID(uuidString: trimmed)
    }

    private static func normalizedModelID(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func mapMessage(_ row: SQLRow) -> AIConversationMessage? {
        guard let id = UUID(uuidString: row.text(0)) else { return nil }

        let rawRole = row.text(2)
        let role = AIChatRole(rawValue: rawRole) ?? .system
        let rawState = row.text(6)
        let state = AIChatMessageState(rawValue: rawState) ?? .failed
#if DEBUG
        if AIChatRole(rawValue: rawRole) == nil || AIChatMessageState(rawValue: rawState) == nil {
            // 只记录 ID 与原始枚举值，绝不输出消息内容
            NSLog("AI_CHAT_DB 未知消息枚举 id=%@ role=%@ state=%@",
                  row.text(0), rawRole, rawState)
        }
#endif

        return AIConversationMessage(
            id: id,
            role: role,
            content: row.text(3),
            reasoning: row.text(12),
            createdAt: Date(timeIntervalSince1970: row.double(4)),
            state: state,
            endReason: AIStreamEndReason(rawValue: row.text(7)),
            providerID: UUID(uuidString: row.text(8)),
            providerName: row.text(9),
            modelID: row.text(10).isEmpty ? nil : row.text(10),
            modelName: row.text(11)
        )
    }
}
