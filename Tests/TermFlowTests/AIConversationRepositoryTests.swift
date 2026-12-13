import XCTest
@testable import TermFlow

/// Phase 5 第 1–3 步：schema v10 迁移 + AI 对话仓储
@MainActor
final class AIConversationRepositoryTests: XCTestCase {

    private var directory: URL!
    private var databasePath: String!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ai-conversation-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        databasePath = directory.appendingPathComponent("termflow.sqlite").path
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func openDatabase() throws -> SQLiteDatabase {
        try AppDatabase.openDatabase(at: databasePath)
    }

    private func makeRepository() throws -> (AIConversationRepository, SQLiteDatabase) {
        let db = try openDatabase()
        return (AIConversationRepository(database: db), db)
    }

    private func makeConversation(title: String = "新对话",
                                  createdAt: Date = Date(),
                                  updatedAt: Date = Date()) -> AIConversation {
        AIConversation(id: UUID(), title: title, createdAt: createdAt, updatedAt: updatedAt)
    }

    private func makeMessage(role: AIChatRole = .user,
                             content: String = "内容",
                             state: AIChatMessageState = .complete,
                             endReason: AIStreamEndReason? = nil,
                             providerID: UUID? = nil,
                             providerName: String = "",
                             modelID: String? = nil,
                             modelName: String = "") -> AIConversationMessage {
        AIConversationMessage(role: role, content: content,
                              state: state, endReason: endReason,
                              providerID: providerID, providerName: providerName,
                              modelID: modelID, modelName: modelName)
    }

    // MARK: 任务归属 / 对话归属（v25）

    func testTaskKeepsAssistantMessageAssociationAcrossReload() throws {
        let (_, db) = try makeRepository()
        let repository = AITaskRepository(database: db)
        let conversationID = UUID()
        let messageID = UUID()
        let generationID = UUID()
        var task = AITask(conversationID: conversationID,
                          targets: [], providerID: nil, providerName: "",
                          modelID: nil, modelName: "", approvalMode: .readOnly,
                          userRequest: "",
                          assistantMessageID: messageID,
                          generationID: generationID)
        try repository.insert(task)
        task = try XCTUnwrap(repository.loadTasks(conversationID: conversationID).first)
        XCTAssertEqual(task.assistantMessageID, messageID)
        XCTAssertEqual(task.generationID, generationID)
    }

    func testLegacyTaskWithoutAssociationStaysNil() throws {
        let (_, db) = try makeRepository()
        let repository = AITaskRepository(database: db)
        let task = AITask(conversationID: UUID(),
                          targets: [], providerID: nil, providerName: "",
                          modelID: nil, modelName: "", approvalMode: .readOnly,
                          userRequest: "")
        try repository.insert(task)
        let loaded = try XCTUnwrap(repository.loadTasks(conversationID: task.conversationID).first)
        XCTAssertNil(loaded.assistantMessageID, "旧任务不得被迁移逻辑伪造成某条消息")
        XCTAssertNil(loaded.generationID)
    }

    func testV24ConversationOwnerBackfilledFromLegacyTarget() throws {
        let configID = UUID()
        let conversation = AIConversation(targetConfigID: configID)
        do {
            let db = try openDatabase()
            try AIConversationRepository(database: db).insertConversation(conversation)
            try db.exec("UPDATE ai_conversation SET ownerConfigID = NULL")
            try db.exec("PRAGMA user_version = 24")
        }
        let migrated = try openDatabase()
        let loaded = try XCTUnwrap(
            try AIConversationRepository(database: migrated)
                .loadConversationsOrThrow().first { $0.id == conversation.id }
        )
        XCTAssertEqual(loaded.ownerConfigID, configID, "旧库应以 targetConfigID 回填归属")
        XCTAssertEqual(loaded.targetConfigIDs, [configID], "回填归属不得改变执行授权目标")
    }

    func testServerConversationOwnershipSurvivesRestartWithoutGrantingTargets() throws {
        let (repository, _) = try makeRepository()
        let configID = UUID()
        let store = AIAssistantStore(repository: repository)
        store.activateConversation(forServer: configID)
        let conversationID = store.activeConversationID
        XCTAssertEqual(store.activeConversation?.ownerConfigID, configID)
        XCTAssertTrue(store.activeConversation?.targetConfigIDs.isEmpty == true,
                      "归属不得自动授予执行目标")

        // 模拟重启：新 store 从同一数据库恢复
        let restarted = AIAssistantStore(repository: repository)
        restarted.activateConversation(forServer: configID)
        XCTAssertEqual(restarted.activeConversationID, conversationID,
                       "重启后应恢复同一服务器对话")
        XCTAssertTrue(restarted.activeConversation?.targetConfigIDs.isEmpty == true)
        XCTAssertEqual(restarted.activeConversation?.approvalMode, .readOnly,
                       "恢复归属不得扩大授权")
    }

    // MARK: 迁移

    func testFreshDatabaseUsesSchemaV12AndCreatesChatTables() throws {
        let db = try openDatabase()
        XCTAssertEqual(try db.scalarInt("PRAGMA user_version"), 28)

        let tables = try db.query(
            "SELECT name FROM sqlite_master WHERE type = 'table'",
            map: { $0.text(0) }
        )
        XCTAssertTrue(tables.contains("ai_conversation"))
        XCTAssertTrue(tables.contains("ai_message"))

        let columns = try db.query(
            "SELECT name FROM pragma_table_info('ai_conversation')",
            map: { $0.text(0) }
        )
        XCTAssertTrue(columns.contains("targetConfigID"), "v12 应包含目标服务器选择列")
        XCTAssertTrue(columns.contains("approvalMode"), "v12 应包含访问模式列")
        XCTAssertTrue(columns.contains("providerID"), "v16 应包含会话模型选择列（服务提供方）")
        XCTAssertTrue(columns.contains("modelID"), "v16 应包含会话模型选择列（模型）")
        XCTAssertTrue(tables.contains("ai_task"), "v12 应包含任务表")
        XCTAssertTrue(tables.contains("ai_task_step"), "v12 应包含任务步骤表")

        let indexes = try db.query(
            "SELECT name FROM sqlite_master WHERE type = 'index'",
            map: { $0.text(0) }
        )
        XCTAssertTrue(indexes.contains("idx_ai_conversation_updated"))
        XCTAssertTrue(indexes.contains("idx_ai_message_conversation"))
    }

    func testV9DatabaseMigratesWithoutLosingExistingData() throws {
        try makeV9Database(at: databasePath)

        let db = try openDatabase()
        XCTAssertEqual(try db.scalarInt("PRAGMA user_version"), 28)

        let name = try db.query(
            "SELECT name FROM session WHERE id = 'legacy-session'",
            map: { $0.text(0) }
        ).first
        XCTAssertEqual(name, "旧会话", "迁移不得丢失既有 session 数据")

        XCTAssertEqual(try db.scalarInt("SELECT COUNT(*) FROM ai_conversation"), 0)

        // 迁移前快照必须存在
        let files = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        XCTAssertTrue(files.contains { $0.hasPrefix("termflow.sqlite.pre-v28-") },
                      "迁移前应生成带当前 schema 版本号的备份快照")
    }

    func testReopenMigratedDatabaseDoesNotCreateAnotherBackup() throws {
        try makeV9Database(at: databasePath)
        _ = try openDatabase()
        let firstBackups = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            .filter { $0.hasPrefix("termflow.sqlite.pre-v28-") }
        XCTAssertEqual(firstBackups.count, 1)

        _ = try openDatabase()
        let secondBackups = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            .filter { $0.hasPrefix("termflow.sqlite.pre-v28-") }
        XCTAssertEqual(secondBackups.count, 1, "已是当前版本时不应重复备份")
    }

    func testV10DatabaseAddsTargetConfigColumnWithoutLosingConversations() throws {
        let db = try SQLiteDatabase(path: databasePath)
        // 真实 v10 库里 session 表一定存在（v1 起就有），且 v19+ 的迁移会读写
        // `session.groupName` 等列。这里用与 v9 用例一致的最小真实结构，
        // 否则测的是一个不可能存在的数据库形态。
        try db.exec("""
        CREATE TABLE session (
            id          TEXT PRIMARY KEY,
            name        TEXT NOT NULL,
            host        TEXT NOT NULL,
            port        INTEGER NOT NULL,
            username    TEXT NOT NULL,
            auth        TEXT NOT NULL,
            keyPath     TEXT NOT NULL DEFAULT '',
            groupName   TEXT NOT NULL DEFAULT '',
            lastUsed    REAL,
            sortKey     INTEGER NOT NULL DEFAULT 0
        );
        CREATE TABLE ai_conversation (
            id          TEXT PRIMARY KEY,
            title       TEXT NOT NULL,
            createdAt   REAL NOT NULL,
            updatedAt   REAL NOT NULL
        );
        CREATE TABLE ai_message (
            id             TEXT PRIMARY KEY,
            conversationID TEXT NOT NULL REFERENCES ai_conversation(id) ON DELETE CASCADE,
            role           TEXT NOT NULL,
            content        TEXT NOT NULL DEFAULT '',
            createdAt      REAL NOT NULL,
            sortKey        INTEGER NOT NULL,
            state          TEXT NOT NULL,
            endReason      TEXT,
            providerID     TEXT,
            providerName   TEXT NOT NULL DEFAULT '',
            modelID        TEXT,
            modelName      TEXT NOT NULL DEFAULT ''
        );
        """)
        let conversationID = UUID()
        try db.run("""
            INSERT INTO ai_conversation(id, title, createdAt, updatedAt)
            VALUES(?, '旧对话', 100, 100)
            """, [.text(conversationID.uuidString)])
        try db.run("PRAGMA user_version = 10")

        let migrated = try openDatabase()
        XCTAssertEqual(try migrated.scalarInt("PRAGMA user_version"), 28)
        let columns = try migrated.query(
            "SELECT name FROM pragma_table_info('ai_conversation')",
            map: { $0.text(0) }
        )
        XCTAssertTrue(columns.contains("targetConfigID"))

        let repository = AIConversationRepository(database: migrated)
        let loaded = try repository.loadConversationsOrThrow()
        XCTAssertEqual(loaded.first?.id, conversationID)
        XCTAssertEqual(loaded.first?.title, "旧对话")
        XCTAssertNil(loaded.first?.targetConfigID, "旧对话默认未选择目标服务器")
        XCTAssertEqual(loaded.first?.approvalMode, .readOnly, "旧对话默认只读")
    }

    /// 构造真实 v9 库（含 session 表与一条旧数据）
    private func makeV9Database(at path: String) throws {        let db = try SQLiteDatabase(path: path)
        try db.exec("""
        CREATE TABLE IF NOT EXISTS session (
            id          TEXT PRIMARY KEY,
            name        TEXT NOT NULL,
            host        TEXT NOT NULL,
            port        INTEGER NOT NULL,
            username    TEXT NOT NULL,
            auth        TEXT NOT NULL,
            keyPath     TEXT NOT NULL DEFAULT '',
            groupName   TEXT NOT NULL DEFAULT '',
            lastUsed    REAL,
            sortKey     INTEGER NOT NULL DEFAULT 0
        );
        """)
        try db.run("""
            INSERT INTO session(id, name, host, port, username, auth)
            VALUES('legacy-session', '旧会话', '127.0.0.1', 22, 'root', 'password')
            """)
        try db.run("PRAGMA user_version = 9")
    }

    // MARK: schema 16 会话模型选择

    func testConversationModelSelectionRoundTrip() throws {
        let (repository, _) = try makeRepository()
        let conversation = makeConversation()
        try repository.insertConversation(conversation)
        let providerID = UUID()

        try repository.updateModelSelection(conversationID: conversation.id,
                                            providerID: providerID,
                                            modelID: "gpt-4o-mini")

        let loaded = try repository.loadConversationsOrThrow()
        XCTAssertEqual(loaded.count, 1)
        XCTAssertEqual(loaded.first?.providerID, providerID)
        XCTAssertEqual(loaded.first?.modelID, "gpt-4o-mini")
    }

    func testConversationModelSelectionNilAndEmptyNormalization() throws {
        let (repository, _) = try makeRepository()
        let conversation = makeConversation()
        try repository.insertConversation(conversation)

        // 新会话默认未选择模型
        XCTAssertNil(try repository.loadConversationsOrThrow().first?.providerID)
        XCTAssertNil(try repository.loadConversationsOrThrow().first?.modelID)

        // 仅给出 provider、模型为空 → 成对清空
        try repository.updateModelSelection(conversationID: conversation.id,
                                            providerID: UUID(),
                                            modelID: "   ")
        XCTAssertNil(try repository.loadConversationsOrThrow().first?.providerID)
        XCTAssertNil(try repository.loadConversationsOrThrow().first?.modelID)

        // 显式清空
        try repository.updateModelSelection(conversationID: conversation.id,
                                            providerID: UUID(),
                                            modelID: "gpt-4o-mini")
        try repository.updateModelSelection(conversationID: conversation.id,
                                            providerID: nil,
                                            modelID: nil)
        XCTAssertNil(try repository.loadConversationsOrThrow().first?.providerID)
        XCTAssertNil(try repository.loadConversationsOrThrow().first?.modelID)
    }

    func testUpdateModelSelectionForMissingConversationThrows() throws {
        let (repository, _) = try makeRepository()
        XCTAssertThrowsError(
            try repository.updateModelSelection(conversationID: UUID(),
                                                providerID: UUID(),
                                                modelID: "gpt-4o-mini")
        ) { error in
            XCTAssertFalse(error.localizedDescription.isEmpty)
        }
    }

    // MARK: 对话与消息往返

    func testTargetServerSelectionRoundTrip() throws {
        let (repository, _) = try makeRepository()
        let targetID = UUID()
        let conversation = AIConversation(title: "目标服务器",
                                          targetConfigID: targetID)
        try repository.insertConversation(conversation)

        let loaded = try repository.loadConversationsOrThrow()
        XCTAssertEqual(loaded.first?.targetConfigID, targetID,
                       "目标服务器选择应随对话持久化")

        try repository.updateConversationTarget(id: conversation.id, targetConfigID: nil)
        XCTAssertNil(try repository.loadConversationsOrThrow().first?.targetConfigID,
                     "解除选择应落库")
    }

    func testConversationAndMessageRoundtrip() throws {
        let (repo, _) = try makeRepository()
        let conversation = makeConversation(title: "部署检查")
        let providerID = UUID()
        let modelID = "gpt-4o-mini"

        let user = makeMessage(role: .user, content: "检查磁盘")
        let assistant = makeMessage(role: .assistant, content: "",
                                    state: .streaming,
                                    providerID: providerID, providerName: "OpenAI",
                                    modelID: modelID, modelName: "GPT-4o mini")
        try repo.insertConversation(conversation, messages: [user, assistant])

        var loaded = repo.loadMessages(conversationID: conversation.id)
        XCTAssertEqual(loaded.count, 2)
        XCTAssertEqual(loaded[0].role, .user)
        XCTAssertEqual(loaded[0].content, "检查磁盘")
        XCTAssertNil(loaded[0].providerID)

        loaded[1].content = "磁盘充足"
        loaded[1].state = .complete
        loaded[1].endReason = .finishReason
        try repo.updateMessage(loaded[1])
        try repo.touchConversation(id: conversation.id, at: Date(timeIntervalSince1970: 500))

        let conversations = repo.loadConversations()
        XCTAssertEqual(conversations.count, 1)
        XCTAssertEqual(conversations[0].title, "部署检查")
        XCTAssertTrue(conversations[0].messages.isEmpty, "列表只含摘要，不预加载消息")
        XCTAssertEqual(conversations[0].updatedAt.timeIntervalSince1970, 500, accuracy: 0.001)

        let messages = repo.loadMessages(conversationID: conversation.id)
        XCTAssertEqual(messages[1].role, .assistant)
        XCTAssertEqual(messages[1].content, "磁盘充足")
        XCTAssertEqual(messages[1].state, .complete)
        XCTAssertEqual(messages[1].endReason, .finishReason)
        XCTAssertEqual(messages[1].providerID, providerID)
        XCTAssertEqual(messages[1].providerName, "OpenAI")
        XCTAssertEqual(messages[1].modelID, modelID)
        XCTAssertEqual(messages[1].modelName, "GPT-4o mini")
    }

    func testConversationsOrderedByUpdatedAtDescending() throws {
        let (repo, _) = try makeRepository()
        let older = makeConversation(title: "旧", createdAt: Date(timeIntervalSince1970: 100),
                                     updatedAt: Date(timeIntervalSince1970: 100))
        let newer = makeConversation(title: "新", createdAt: Date(timeIntervalSince1970: 200),
                                     updatedAt: Date(timeIntervalSince1970: 300))
        try repo.insertConversation(older)
        try repo.insertConversation(newer)

        XCTAssertEqual(repo.loadConversations().map(\.title), ["新", "旧"])
    }

    func testAppendMessagePreservesConversationOrder() throws {
        let (repo, _) = try makeRepository()
        let conversation = makeConversation()
        try repo.insertConversation(conversation)

        for text in ["一", "二", "三"] {
            try repo.appendMessage(makeMessage(content: text), conversationID: conversation.id)
        }
        let messages = repo.loadMessages(conversationID: conversation.id)
        XCTAssertEqual(messages.map(\.content), ["一", "二", "三"])
    }

    func testAppendMessagesUsesSingleTransaction() throws {
        let (repo, _) = try makeRepository()
        let conversation = makeConversation()
        try repo.insertConversation(conversation)

        try repo.appendMessages([makeMessage(content: "问"), makeMessage(role: .assistant,
                                                                        content: "答")],
                                conversationID: conversation.id)
        XCTAssertEqual(repo.loadMessages(conversationID: conversation.id).map(\.content),
                       ["问", "答"])
    }

    func testRenameConversation() throws {
        let (repo, _) = try makeRepository()
        let conversation = makeConversation(title: "新对话")
        try repo.insertConversation(conversation)
        try repo.renameConversation(id: conversation.id, title: "磁盘分析",
                                    at: Date(timeIntervalSince1970: 888))
        let loaded = repo.loadConversations().first
        XCTAssertEqual(loaded?.title, "磁盘分析")
        XCTAssertEqual(loaded?.updatedAt, Date(timeIntervalSince1970: 888))
    }

    // MARK: 删除

    func testDeleteConversationCascadesMessages() throws {
        let (repo, _) = try makeRepository()
        let first = makeConversation(title: "保留")
        let second = makeConversation(title: "删除")
        try repo.insertConversation(first, messages: [makeMessage(content: "保留内容")])
        try repo.insertConversation(second, messages: [makeMessage(content: "删除内容")])

        try repo.deleteConversation(id: second.id)

        XCTAssertEqual(repo.loadConversations().map(\.title), ["保留"])
        XCTAssertEqual(repo.messageCount(conversationID: second.id), 0, "外键级联应清除消息")
        XCTAssertEqual(repo.messageCount(conversationID: first.id), 1)
    }

    func testDeleteAllConversationsRemovesEverything() throws {
        let (repo, db) = try makeRepository()
        for index in 0..<2 {
            let conversation = makeConversation(title: "对话\(index)")
            try repo.insertConversation(conversation, messages: [makeMessage()])
        }
        try repo.deleteAllConversations()

        XCTAssertTrue(repo.loadConversations().isEmpty)
        XCTAssertEqual(try db.scalarInt("SELECT COUNT(*) FROM ai_message"), 0)
    }

    // MARK: 服务器上下文隔离

    func testChatSchemaHasNoServerOrSessionBindingColumns() throws {
        let db = try openDatabase()
        let forbidden = ["session", "server", "host", "connection", "tab", "workspace"]
        for table in ["ai_conversation", "ai_message"] {
            let columns = try db.query(
                "PRAGMA table_info(\(table))",
                map: { $0.text(1).lowercased() }
            )
            for column in columns {
                for keyword in forbidden {
                    XCTAssertFalse(column.contains(keyword),
                                   "\(table).\(column) 不应绑定服务器/会话上下文")
                }
            }
        }
    }

    // MARK: 异常值

    func testUnknownStateAndRoleFallBackSafely() throws {
        let (repo, db) = try makeRepository()
        let conversation = makeConversation()
        try repo.insertConversation(conversation)
        try db.run(
            """
            INSERT INTO ai_message(id, conversationID, role, content, createdAt, sortKey, state)
            VALUES(?, ?, 'weird-role', '保持内容', 1.0, 0, 'weird-state')
            """,
            [.text(UUID().uuidString), .text(conversation.id.uuidString)]
        )

        let messages = repo.loadMessages(conversationID: conversation.id)
        XCTAssertEqual(messages.count, 1)
        XCTAssertEqual(messages[0].role, .system)
        XCTAssertEqual(messages[0].state, .failed)
        XCTAssertEqual(messages[0].content, "保持内容", "未知枚举不得丢失内容")
    }

    func testInsertConversationWithMessagesRollsBackOnFailure() throws {
        let (repo, _) = try makeRepository()
        let conversation = makeConversation()
        let duplicateID = UUID()
        let first = AIConversationMessage(id: duplicateID, role: .user, content: "一")
        let second = AIConversationMessage(id: duplicateID, role: .assistant, content: "二")

        XCTAssertThrowsError(try repo.insertConversation(conversation, messages: [first, second]))
        XCTAssertFalse(repo.conversationExists(id: conversation.id), "失败事务必须整体回滚")
        XCTAssertEqual(repo.messageCount(conversationID: conversation.id), 0)
    }

    // MARK: 重启恢复

    func testRepairUnfinishedMessagesMarksInterruptedAndKeepsContent() throws {
        let (repo, _) = try makeRepository()
        let conversation = makeConversation()
        try repo.insertConversation(conversation, messages: [
            makeMessage(role: .user, content: "问题"),
            makeMessage(role: .assistant, content: "部分响应", state: .streaming),
            makeMessage(role: .assistant, content: "已完成",
                        state: .complete, endReason: .doneMarker),
        ])

        let changed = try repo.repairUnfinishedMessages()
        XCTAssertEqual(changed, 1)

        let messages = repo.loadMessages(conversationID: conversation.id)
        XCTAssertEqual(messages[1].content, "部分响应", "恢复不得清除部分响应")
        XCTAssertEqual(messages[1].state, .interrupted)
        XCTAssertNil(messages[1].endReason)
        XCTAssertEqual(messages[2].state, .complete, "已完成消息不得被改写")
        XCTAssertEqual(messages[2].endReason, .doneMarker)

        XCTAssertEqual(try repo.repairUnfinishedMessages(), 0, "重复修复应幂等")
    }
}
