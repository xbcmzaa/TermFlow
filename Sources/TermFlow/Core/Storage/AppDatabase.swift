import Foundation

/// 应用数据库：session / known_host / workspace 三表 + schema 版本 + 旧 JSON 数据自动导入
///
/// 设计：
/// - 生产路径 `AppDatabase.shared()` → ~/Library/Application Support/TermFlow/termflow.sqlite，
///   并在该目录发现旧版 JSON（sessions.json / known_hosts.json / workspace.json）时自动导入、归档原文件
/// - 测试路径 `openDatabase(at:legacyJSONDir:)` 显式注入，绝不触碰真实用户数据
enum AppDatabase {

    private static let schemaVersion: Int64 = 28

    /// 惰性单例（生产路径）
    nonisolated(unsafe) private static var cached: SQLiteDatabase?

    static func shared() throws -> SQLiteDatabase {
        if let cached { return cached }
        let dir = URL.applicationSupportDir
        let path = dir.appendingPathComponent("termflow.sqlite").path
        let db = try openDatabase(at: path, legacyJSONDir: dir)
        cached = db
        return db
    }

    /// 打开（或新建）数据库：建 schema → 可选导入旧 JSON → 损坏时备份重建
    static func openDatabase(at path: String, legacyJSONDir: URL? = nil) throws -> SQLiteDatabase {
        do {
            let db = try openAndMigrate(at: path)
            if let legacyJSONDir {
                SessionStore.importLegacyJSON(db: db, dir: legacyJSONDir)
                KnownHostsStore.importLegacyJSON(db: db, dir: legacyJSONDir)
                WorkspaceService.importLegacyJSON(db: db, dir: legacyJSONDir)
            }
            return db
        } catch {
            // 打开/建库失败（多半文件损坏）：备份后重建空库
            let fm = FileManager.default
            if fm.fileExists(atPath: path) {
                let backup = "\(path).corrupted-\(Int(Date().timeIntervalSince1970)).bak"
                try? fm.moveItem(atPath: path, toPath: backup)
                NSLog("TermFlow: 数据库打开失败，已备份到 \(backup)，错误: \(error)")
            }
            let fresh = try SQLiteDatabase(path: path)
            try migrate(fresh)
            return fresh
        }
    }

    private static func openAndMigrate(at path: String) throws -> SQLiteDatabase {
        let db = try SQLiteDatabase(path: path)
        let current = try db.scalarInt("PRAGMA user_version")
        // 迁移前保护：已有数据库升级前生成一致性快照（VACUUM INTO，包含 WAL 内容）。
        // 备份失败不阻塞启动；迁移失败时仍走外层损坏保护流程。
        if current > 0, current < schemaVersion {
            let stamp = Int(Date().timeIntervalSince1970)
            let backupPath = "\(path).pre-v\(schemaVersion)-\(stamp).bak"
            let escaped = backupPath.replacingOccurrences(of: "'", with: "''")
            try? db.exec("VACUUM INTO '\(escaped)'")
            if FileManager.default.fileExists(atPath: backupPath) {
                NSLog("TermFlow: 数据库迁移前备份已创建 \(backupPath)")
            }
        }
        try migrate(db)
        return db
    }

    // MARK: - Schema

    /// 逐版本迁移（user_version 驱动，向后兼容）
    private static func migrate(_ db: SQLiteDatabase) throws {
        let current = try db.scalarInt("PRAGMA user_version")

        if current < 1 {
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
            CREATE TABLE IF NOT EXISTS known_host (
                host          TEXT NOT NULL,
                port          INTEGER NOT NULL,
                keyType       TEXT NOT NULL,
                blobBase64    TEXT NOT NULL,
                fingerprint   TEXT NOT NULL,
                firstTrustedAt REAL NOT NULL,
                PRIMARY KEY (host, port)
            );
            CREATE TABLE IF NOT EXISTS workspace (
                key   TEXT PRIMARY KEY,
                value TEXT NOT NULL
            );
            """)
        }

        if current < 2 {
            // v0.4.0：会话收藏标记
            try? db.exec("ALTER TABLE session ADD COLUMN isFavorite INTEGER NOT NULL DEFAULT 0")
        }

        if current < 3 {
            // v0.4.0：命令片段库
            try db.exec("""
            CREATE TABLE IF NOT EXISTS snippet (
                id          TEXT PRIMARY KEY,
                name        TEXT NOT NULL,
                content     TEXT NOT NULL,
                note        TEXT NOT NULL DEFAULT '',
                sortKey     INTEGER NOT NULL DEFAULT 0
            );
            """)
        }

        if current < 4 {
            // v0.25.0：会话扩展字段此前只存在于内存（重启即丢），补列持久化
            try? db.exec("ALTER TABLE session ADD COLUMN jumpSessionID TEXT")
            try? db.exec("ALTER TABLE session ADD COLUMN themeID TEXT NOT NULL DEFAULT ''")
            try? db.exec("ALTER TABLE session ADD COLUMN forwardsJSON TEXT NOT NULL DEFAULT '[]'")
            try? db.exec("ALTER TABLE session ADD COLUMN note TEXT NOT NULL DEFAULT ''")
            try? db.exec("ALTER TABLE session ADD COLUMN loginCommand TEXT NOT NULL DEFAULT ''")
            try? db.exec("ALTER TABLE session ADD COLUMN connectTimeoutSeconds INTEGER NOT NULL DEFAULT 30")
        }

        if current < 5 {
            // v0.26.0：多协议会话（Telnet / 串口 / RDP / VNC）
            try? db.exec("ALTER TABLE session ADD COLUMN proto TEXT NOT NULL DEFAULT 'ssh'")
            try? db.exec("ALTER TABLE session ADD COLUMN protoSettingsJSON TEXT NOT NULL DEFAULT '{}'")
        }

        if current < 6 {
            // v0.28.2：主机规格缓存（最近一次监控采集的 CPU 核数/内存总量，未连接过 = NULL）
            try? db.exec("ALTER TABLE session ADD COLUMN cpuCores INTEGER")
            try? db.exec("ALTER TABLE session ADD COLUMN memTotalBytes REAL")
            try? db.exec("ALTER TABLE session ADD COLUMN hostSpecAt REAL")
        }

        if current < 7 {
            // v0.28.5：操作系统名（监控采集的 PRETTY_NAME 回写，表格名称列 OS 图标数据源）
            try? db.exec("ALTER TABLE session ADD COLUMN osName TEXT")
        }

        if current < 8 {
            // v0.28.13（RDP 认证改造 P2）：服务器证书信任库——TermFlow 自有信任决策
            // （host:port → SHA256 指纹；真实会话经 /cert:fingerprint 钉死）
            try db.exec("""
            CREATE TABLE IF NOT EXISTS rdp_trusted_cert (
                host              TEXT NOT NULL,
                port              INTEGER NOT NULL,
                fingerprintSHA256 TEXT NOT NULL,
                subjectSummary    TEXT NOT NULL DEFAULT '',
                firstTrustedAt    REAL NOT NULL,
                PRIMARY KEY (host, port)
            );
            """)
        }

        if current < 9 {
            // v0.28.64：片段 → 命令（分类 + 底部快捷栏开关）；旧数据默认“运维”“显示”
            try? db.exec("ALTER TABLE snippet ADD COLUMN category TEXT NOT NULL DEFAULT '运维'")
            try? db.exec("ALTER TABLE snippet ADD COLUMN showInQuickBar INTEGER NOT NULL DEFAULT 1")
        }

        if current < 10 {
            // Phase 5：AI 对话历史（应用级数据，不绑定服务器/会话）。
            // 迁移使用事务，失败回滚；升级前已由 openAndMigrate 生成 VACUUM INTO 快照。
            try db.exec("BEGIN IMMEDIATE")
            do {
                try db.exec("""
                CREATE TABLE IF NOT EXISTS ai_conversation (
                    id          TEXT PRIMARY KEY,
                    title       TEXT NOT NULL,
                    createdAt   REAL NOT NULL,
                    updatedAt   REAL NOT NULL
                );
                CREATE INDEX IF NOT EXISTS idx_ai_conversation_updated
                    ON ai_conversation(updatedAt DESC);
                CREATE TABLE IF NOT EXISTS ai_message (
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
                CREATE INDEX IF NOT EXISTS idx_ai_message_conversation
                    ON ai_message(conversationID, sortKey);
                """)
                try db.exec("COMMIT")
            } catch {
                try? db.exec("ROLLBACK")
                throw error
            }
        }

        if current < 11 {
            // Phase 6 第四阶段 A：每个 AI 对话的目标服务器选择（仅选择，非身份绑定）。
            // 可空；旧对话保持 NULL（未选择服务器）。
            try? db.exec("ALTER TABLE ai_conversation ADD COLUMN targetConfigID TEXT")
        }

        if current < 12 {
            // Phase 7：AI 访问模式 + 运维任务/步骤执行记录。
            // 迁移使用事务，失败回滚；升级前已由 openAndMigrate 生成 VACUUM INTO 快照。
            // 旧对话 approvalMode 回落到 readOnly，保持最小权限。
            try db.exec("BEGIN IMMEDIATE")
            do {
                try? db.exec("ALTER TABLE ai_conversation ADD COLUMN approvalMode TEXT NOT NULL DEFAULT 'readOnly'")
                try db.exec("""
                CREATE TABLE IF NOT EXISTS ai_task (
                    id                 TEXT PRIMARY KEY,
                    conversationID     TEXT NOT NULL,
                    targetConfigID     TEXT,
                    targetName         TEXT NOT NULL DEFAULT '',
                    targetHost         TEXT NOT NULL DEFAULT '',
                    targetUsername     TEXT NOT NULL DEFAULT '',
                    targetPort         INTEGER NOT NULL DEFAULT 0,
                    runtimeSessionID   TEXT,
                    connectionInstanceID TEXT,
                    providerID         TEXT,
                    providerName       TEXT NOT NULL DEFAULT '',
                    modelID            TEXT,
                    modelName          TEXT NOT NULL DEFAULT '',
                    approvalMode       TEXT NOT NULL DEFAULT 'readOnly',
                    userRequest        TEXT NOT NULL DEFAULT '',
                    planSummary        TEXT NOT NULL DEFAULT '',
                    targetsJSON        TEXT NOT NULL DEFAULT '[]',
                    state              TEXT NOT NULL,
                    createdAt          REAL NOT NULL,
                    startedAt          REAL,
                    finishedAt         REAL,
                    cancelReason       TEXT NOT NULL DEFAULT ''
                );
                CREATE INDEX IF NOT EXISTS idx_ai_task_conversation
                    ON ai_task(conversationID, createdAt DESC);
                CREATE TABLE IF NOT EXISTS ai_task_step (
                    id                   TEXT PRIMARY KEY,
                    taskID               TEXT NOT NULL REFERENCES ai_task(id) ON DELETE CASCADE,
                    sortKey              INTEGER NOT NULL,
                    toolName             TEXT NOT NULL,
                    title                TEXT NOT NULL,
                    operationKind        TEXT NOT NULL,
                    risk                 TEXT NOT NULL,
                    commandText          TEXT NOT NULL DEFAULT '',
                    state                TEXT NOT NULL,
                    approvalState        TEXT NOT NULL DEFAULT 'not_required',
                    approvalDigest       TEXT,
                    approvalAt           REAL,
                    approvalNote         TEXT NOT NULL DEFAULT '',
                    exitCode             INTEGER,
                    stdout               TEXT NOT NULL DEFAULT '',
                    stderr               TEXT NOT NULL DEFAULT '',
                    stdoutTruncated      INTEGER NOT NULL DEFAULT 0,
                    stderrTruncated      INTEGER NOT NULL DEFAULT 0,
                    startedAt            REAL,
                    finishedAt           REAL,
                    errorMessage         TEXT NOT NULL DEFAULT '',
                    connectionInstanceID TEXT,
                    targetConfigID       TEXT
                );
                CREATE INDEX IF NOT EXISTS idx_ai_task_step_task
                    ON ai_task_step(taskID, sortKey);
                """)
                try db.exec("COMMIT")
            } catch {
                try? db.exec("ROLLBACK")
                throw error
            }
        }

        if current < 13 {
            // v0.28.72：AI 面板服务器多选 + 计划模式。
            // targetConfigIDs 为 JSON 数组（首项为主执行目标）；旧数据由 targetConfigID 回填。
            try db.exec("BEGIN IMMEDIATE")
            do {
                try? db.exec("ALTER TABLE ai_conversation ADD COLUMN targetConfigIDs TEXT NOT NULL DEFAULT '[]'")
                try? db.exec("ALTER TABLE ai_conversation ADD COLUMN planningMode INTEGER NOT NULL DEFAULT 0")
                try? db.exec("""
                UPDATE ai_conversation
                SET targetConfigIDs = '["' || targetConfigID || '"]'
                WHERE targetConfigID IS NOT NULL AND targetConfigID <> ''
                  AND (targetConfigIDs IS NULL OR targetConfigIDs = '[]')
                """)
                try db.exec("COMMIT")
            } catch {
                try? db.exec("ROLLBACK")
                throw error
            }
        }

        if current < 14 {
            // Phase 8：指标历史、告警、自动化、部署、报告与知识库。
            // 全部为增量建表，不修改既有表语义。
            try db.exec("BEGIN IMMEDIATE")
            do {
                try db.exec("""
                CREATE TABLE IF NOT EXISTS monitor_sample (
                    id                   INTEGER PRIMARY KEY AUTOINCREMENT,
                    configID             TEXT NOT NULL,
                    tier                 TEXT NOT NULL,
                    collectedAt          REAL NOT NULL,
                    payload              TEXT NOT NULL,
                    connectionInstanceID TEXT
                );
                CREATE INDEX IF NOT EXISTS idx_monitor_sample_lookup
                    ON monitor_sample(configID, tier, collectedAt DESC);
                CREATE INDEX IF NOT EXISTS idx_monitor_sample_retention
                    ON monitor_sample(collectedAt);

                CREATE TABLE IF NOT EXISTS monitor_rollup (
                    configID      TEXT NOT NULL,
                    tier          TEXT NOT NULL,
                    bucketSeconds INTEGER NOT NULL,
                    bucketStart   REAL NOT NULL,
                    payload       TEXT NOT NULL,
                    sampleCount   INTEGER NOT NULL DEFAULT 0,
                    PRIMARY KEY (configID, tier, bucketSeconds, bucketStart)
                );
                CREATE INDEX IF NOT EXISTS idx_monitor_rollup_lookup
                    ON monitor_rollup(configID, bucketSeconds, bucketStart DESC);

                CREATE TABLE IF NOT EXISTS alert_event (
                    id             TEXT PRIMARY KEY,
                    configID       TEXT NOT NULL,
                    configName     TEXT NOT NULL DEFAULT '',
                    ruleID         TEXT NOT NULL,
                    kind           TEXT NOT NULL,
                    severity       TEXT NOT NULL,
                    state          TEXT NOT NULL,
                    title          TEXT NOT NULL DEFAULT '',
                    detail         TEXT NOT NULL DEFAULT '',
                    dedupKey       TEXT NOT NULL,
                    evidenceJSON   TEXT NOT NULL DEFAULT '{}',
                    firstSeenAt    REAL NOT NULL,
                    lastSeenAt     REAL NOT NULL,
                    acknowledgedAt REAL,
                    ignoredUntil   REAL,
                    recoveredAt    REAL,
                    closedAt       REAL
                );
                CREATE INDEX IF NOT EXISTS idx_alert_event_config
                    ON alert_event(configID, lastSeenAt DESC);
                CREATE INDEX IF NOT EXISTS idx_alert_event_state
                    ON alert_event(state, lastSeenAt DESC);

                CREATE TABLE IF NOT EXISTS automation_task (
                    id               TEXT PRIMARY KEY,
                    name             TEXT NOT NULL,
                    enabled          INTEGER NOT NULL DEFAULT 1,
                    configID         TEXT NOT NULL,
                    configName       TEXT NOT NULL DEFAULT '',
                    scheduleKind     TEXT NOT NULL,
                    intervalSeconds  INTEGER NOT NULL DEFAULT 3600,
                    nextRunAt        REAL,
                    permissionMode   TEXT NOT NULL DEFAULT 'readOnly',
                    scopeJSON        TEXT NOT NULL DEFAULT '[]',
                    allowedToolsJSON TEXT NOT NULL DEFAULT '[]',
                    riskCeiling      TEXT NOT NULL DEFAULT 'medium',
                    allowedMutation  INTEGER NOT NULL DEFAULT 0,
                    frozenFingerprint TEXT,
                    createdAt        REAL NOT NULL,
                    updatedAt        REAL NOT NULL,
                    lastRunAt        REAL,
                    lastState        TEXT NOT NULL DEFAULT ''
                );
                CREATE INDEX IF NOT EXISTS idx_automation_task_next
                    ON automation_task(enabled, nextRunAt);

                CREATE TABLE IF NOT EXISTS automation_run (
                    id               TEXT PRIMARY KEY,
                    automationTaskID TEXT NOT NULL REFERENCES automation_task(id) ON DELETE CASCADE,
                    aiTaskID         TEXT,
                    startedAt        REAL NOT NULL,
                    finishedAt       REAL,
                    state            TEXT NOT NULL,
                    summary          TEXT NOT NULL DEFAULT '',
                    errorText        TEXT NOT NULL DEFAULT '',
                    attempt          INTEGER NOT NULL DEFAULT 0,
                    commandText      TEXT NOT NULL DEFAULT '',
                    resultText       TEXT NOT NULL DEFAULT '',
                    permissionSummary TEXT NOT NULL DEFAULT '',
                    remoteState      TEXT
                );
                CREATE INDEX IF NOT EXISTS idx_automation_run_task
                    ON automation_run(automationTaskID, startedAt DESC);

                CREATE TABLE IF NOT EXISTS deployment_project (
                    id         TEXT PRIMARY KEY,
                    name       TEXT NOT NULL,
                    configID   TEXT NOT NULL,
                    configName TEXT NOT NULL DEFAULT '',
                    version    TEXT NOT NULL DEFAULT '',
                    notes      TEXT NOT NULL DEFAULT '',
                    precheckCommand TEXT NOT NULL DEFAULT '',
                    deployCommand   TEXT NOT NULL DEFAULT '',
                    healthCommand   TEXT NOT NULL DEFAULT '',
                    backupCommand   TEXT NOT NULL DEFAULT '',
                    rollbackCommand TEXT NOT NULL DEFAULT '',
                    diffCommand     TEXT NOT NULL DEFAULT '',
                    targetPath      TEXT NOT NULL DEFAULT '',
                    frozenFingerprint TEXT,
                    createdAt  REAL NOT NULL,
                    updatedAt  REAL NOT NULL
                );

                CREATE TABLE IF NOT EXISTS deployment_run (
                    id           TEXT PRIMARY KEY,
                    projectID    TEXT NOT NULL REFERENCES deployment_project(id) ON DELETE CASCADE,
                    configID     TEXT NOT NULL,
                    version      TEXT NOT NULL DEFAULT '',
                    state        TEXT NOT NULL,
                    precheckJSON TEXT NOT NULL DEFAULT '{}',
                    healthJSON   TEXT NOT NULL DEFAULT '{}',
                    diffText     TEXT NOT NULL DEFAULT '',
                    backupNote   TEXT NOT NULL DEFAULT '',
                    rollbackOf   TEXT,
                    taskID       TEXT,
                    createdAt    REAL NOT NULL,
                    finishedAt   REAL
                );
                CREATE INDEX IF NOT EXISTS idx_deployment_run_project
                    ON deployment_run(projectID, createdAt DESC);

                CREATE TABLE IF NOT EXISTS report_record (
                    id         TEXT PRIMARY KEY,
                    kind       TEXT NOT NULL,
                    configID   TEXT,
                    configName TEXT NOT NULL DEFAULT '',
                    title      TEXT NOT NULL,
                    body       TEXT NOT NULL,
                    factsJSON  TEXT NOT NULL DEFAULT '{}',
                    createdAt  REAL NOT NULL
                );
                CREATE INDEX IF NOT EXISTS idx_report_record_kind
                    ON report_record(kind, createdAt DESC);

                CREATE TABLE IF NOT EXISTS knowledge_entry (
                    id             TEXT PRIMARY KEY,
                    title          TEXT NOT NULL,
                    symptom        TEXT NOT NULL DEFAULT '',
                    environment    TEXT NOT NULL DEFAULT '',
                    solution       TEXT NOT NULL DEFAULT '',
                    verification   TEXT NOT NULL DEFAULT 'unverified',
                    sourceTaskID   TEXT,
                    tags           TEXT NOT NULL DEFAULT '',
                    createdAt      REAL NOT NULL,
                    updatedAt      REAL NOT NULL
                );
                CREATE INDEX IF NOT EXISTS idx_knowledge_entry_updated
                    ON knowledge_entry(updatedAt DESC);
                """)
                try db.exec("COMMIT")
            } catch {
                try? db.exec("ROLLBACK")
                throw error
            }
        }

        if current < 15 {
            // v0.28.74：Phase 8 审计字段补齐（部署命令、自动化执行记录、清理日志）。
            // 已存在的 v14 数据库用 ALTER 补齐；新库已在建表语句中包含这些列。
            try db.exec("BEGIN IMMEDIATE")
            do {
                for (column, definition) in [
                    ("precheckCommand", "TEXT NOT NULL DEFAULT ''"),
                    ("deployCommand", "TEXT NOT NULL DEFAULT ''"),
                    ("healthCommand", "TEXT NOT NULL DEFAULT ''"),
                    ("backupCommand", "TEXT NOT NULL DEFAULT ''"),
                    ("rollbackCommand", "TEXT NOT NULL DEFAULT ''"),
                    ("diffCommand", "TEXT NOT NULL DEFAULT ''"),
                    ("targetPath", "TEXT NOT NULL DEFAULT ''"),
                    ("frozenFingerprint", "TEXT")
                ] {
                    try addColumnIfMissing(db, table: "deployment_project",
                                           column: column, definition: definition)
                }
                try addColumnIfMissing(db, table: "automation_task",
                                       column: "frozenFingerprint", definition: "TEXT")
                for (column, definition) in [
                    ("commandText", "TEXT NOT NULL DEFAULT ''"),
                    ("resultText", "TEXT NOT NULL DEFAULT ''"),
                    ("permissionSummary", "TEXT NOT NULL DEFAULT ''"),
                    ("remoteState", "TEXT")
                ] {
                    try addColumnIfMissing(db, table: "automation_run",
                                           column: column, definition: definition)
                }
                try db.exec("""
                CREATE TABLE IF NOT EXISTS maintenance_log (
                    id         TEXT PRIMARY KEY,
                    kind       TEXT NOT NULL,
                    detail     TEXT NOT NULL DEFAULT '',
                    freedRows  INTEGER NOT NULL DEFAULT 0,
                    createdAt  REAL NOT NULL
                );
                CREATE INDEX IF NOT EXISTS idx_maintenance_log_created
                    ON maintenance_log(createdAt DESC);
                """)
                try db.exec("COMMIT")
            } catch {
                try? db.exec("ROLLBACK")
                throw error
            }
        }

        if current < 16 {
            // v0.28.76：AI 会话按会话选择模型（服务提供方 + 模型 ID）。
            // 两列均可空：NULL 表示跟随全局默认模型；旧会话不回填。
            try db.exec("BEGIN IMMEDIATE")
            do {
                try addColumnIfMissing(db, table: "ai_conversation",
                                       column: "providerID", definition: "TEXT")
                try addColumnIfMissing(db, table: "ai_conversation",
                                       column: "modelID", definition: "TEXT")
                // 结构校验：任何一列缺失都不能把版本推进到 16
                let columns = try db.query("SELECT name FROM pragma_table_info('ai_conversation')",
                                           map: { $0.text(0) })
                guard columns.contains("providerID"), columns.contains("modelID") else {
                    throw NSError(domain: "TermFlowDatabase", code: 16,
                                  userInfo: [NSLocalizedDescriptionKey:
                                             "schema 16 校验失败：ai_conversation 缺少模型选择列"])
                }
                try db.exec("COMMIT")
            } catch {
                try? db.exec("ROLLBACK")
                throw error
            }
        }

        if current < 17 {
            // v0.28.121：AI 安全审计事件（执行模式切换/审批/授权撤销/策略命中/身份校验等）。
            // 独立表、不与 ai_conversation / ai_task 建外键：删除对话或任务时不级联删除审计。
            try db.exec("BEGIN IMMEDIATE")
            do {
                try db.exec("""
                CREATE TABLE IF NOT EXISTS ai_security_audit_event (
                    id                   TEXT PRIMARY KEY,
                    eventType            TEXT NOT NULL,
                    timestamp            REAL NOT NULL,
                    conversationID       TEXT,
                    taskID               TEXT,
                    taskStepID           TEXT,
                    targetConfigID       TEXT,
                    runtimeSessionID     TEXT,
                    connectionInstanceID TEXT,
                    approvalMode         TEXT NOT NULL DEFAULT '',
                    operationCategory    TEXT NOT NULL DEFAULT '',
                    riskLevel            TEXT NOT NULL DEFAULT '',
                    policyDecision       TEXT NOT NULL DEFAULT '',
                    approvalStatus       TEXT NOT NULL DEFAULT '',
                    result               TEXT NOT NULL DEFAULT '',
                    reason               TEXT NOT NULL DEFAULT '',
                    metadata             TEXT NOT NULL DEFAULT ''
                );
                CREATE INDEX IF NOT EXISTS idx_ai_security_audit_time
                    ON ai_security_audit_event(timestamp DESC);
                CREATE INDEX IF NOT EXISTS idx_ai_security_audit_conversation
                    ON ai_security_audit_event(conversationID);
                CREATE INDEX IF NOT EXISTS idx_ai_security_audit_task
                    ON ai_security_audit_event(taskID);
                """)
                let columns = try db.query("SELECT name FROM pragma_table_info('ai_security_audit_event')",
                                           map: { $0.text(0) })
                guard columns.contains("eventType"), columns.contains("timestamp") else {
                    throw NSError(domain: "TermFlowDatabase", code: 17,
                                  userInfo: [NSLocalizedDescriptionKey:
                                             "schema 17 校验失败：ai_security_audit_event 结构不完整"])
                }
                try db.exec("COMMIT")
            } catch {
                try? db.exec("ROLLBACK")
                throw error
            }
        }

        if current < 18 {
            // v0.28.122（Phase 9C）：用户自定义 AI 安全策略。
            // 规则只存本地；执行时由 AIPermissionPolicy / AIExecutionGateway 读取，
            // 不建立第二套权限执行引擎。作用范围使用稳定的配置 ID / 分组名，
            // 不使用会话显示名或运行时 Session UUID。
            try db.exec("BEGIN IMMEDIATE")
            do {
                try db.exec("""
                CREATE TABLE IF NOT EXISTS ai_security_policy (
                    id          TEXT PRIMARY KEY,
                    name        TEXT NOT NULL,
                    enabled     INTEGER NOT NULL DEFAULT 1,
                    scopeType   TEXT NOT NULL,
                    scopeValue  TEXT NOT NULL DEFAULT '',
                    category    TEXT NOT NULL,
                    action      TEXT NOT NULL,
                    matchKind   TEXT NOT NULL,
                    matchValue  TEXT NOT NULL DEFAULT '',
                    createdAt   REAL NOT NULL,
                    updatedAt   REAL NOT NULL
                );
                CREATE INDEX IF NOT EXISTS idx_ai_security_policy_enabled
                    ON ai_security_policy(enabled);
                CREATE INDEX IF NOT EXISTS idx_ai_security_policy_scope
                    ON ai_security_policy(scopeType, scopeValue);
                CREATE INDEX IF NOT EXISTS idx_ai_security_policy_category
                    ON ai_security_policy(category);
                """)
                let columns = try db.query("SELECT name FROM pragma_table_info('ai_security_policy')",
                                           map: { $0.text(0) })
                for required in ["id", "name", "enabled", "scopeType", "scopeValue",
                                 "category", "action", "matchKind", "matchValue",
                                 "createdAt", "updatedAt"]
                where !columns.contains(required) {
                    throw NSError(domain: "TermFlowDatabase", code: 18,
                                  userInfo: [NSLocalizedDescriptionKey:
                                             "schema 18 校验失败：ai_security_policy 缺少 \(required)"])
                }
                try db.exec("COMMIT")
            } catch {
                try? db.exec("ROLLBACK")
                throw error
            }
        }

        if current < 19 {
            // v0.28.123（Phase 9 补测）：服务器分组的稳定身份。
            // 分组名可改、可删、可复用；策略必须绑定稳定 groupID：
            // - 重命名：groupID 不变，旧策略继续作用于同一分组；
            // - 删除后重建同名：旧 groupID 已被清理，新分组获得新 ID，旧策略不会误套用；
            // - 服务器移动分组：写入目标 groupID，继承目标分组策略。
            try db.exec("BEGIN IMMEDIATE")
            do {
                try db.exec("""
                CREATE TABLE IF NOT EXISTS server_group (
                    id          TEXT PRIMARY KEY,
                    name        TEXT NOT NULL UNIQUE,
                    createdAt   REAL NOT NULL,
                    updatedAt   REAL NOT NULL
                );
                """)
                let sessionColumns = try db.query("SELECT name FROM pragma_table_info('session')",
                                                  map: { $0.text(0) })
                // 极小概率的历史/测试库可能没有 session 表：此时只建分组表与策略改写，
                // 不强行 ALTER，避免把整个迁移判为失败。
                let hasSessionTable = !sessionColumns.isEmpty
                if hasSessionTable, !sessionColumns.contains("groupID") {
                    try db.exec("ALTER TABLE session ADD COLUMN groupID TEXT NOT NULL DEFAULT ''")
                }
                let now = Date().timeIntervalSince1970
                if hasSessionTable {
                    // 为历史分组名建立稳定 ID（同名分组共用同一 ID）
                    try db.run("""
                        INSERT OR IGNORE INTO server_group(id, name, createdAt, updatedAt)
                        SELECT lower(hex(randomblob(16))), TRIM(groupName), ?, ?
                        FROM (SELECT DISTINCT TRIM(groupName) AS groupName
                              FROM session WHERE TRIM(groupName) <> '')
                        """, [.real(now), .real(now)])
                    try db.run("""
                        UPDATE session
                        SET groupID = COALESCE(
                            (SELECT id FROM server_group WHERE name = TRIM(session.groupName)), '')
                        WHERE TRIM(groupName) <> ''
                        """, [])
                }
                // 兼容此前按分组名保存的策略：名称能对应到分组时改写为稳定 ID；
                // 找不到分组的历史规则保持原值，界面会标记为作用范围已不存在，不会误套用到新分组。
                try db.run("""
                    UPDATE ai_security_policy
                    SET scopeValue = (SELECT id FROM server_group WHERE name = scopeValue)
                    WHERE scopeType = 'group'
                      AND EXISTS (SELECT 1 FROM server_group WHERE name = ai_security_policy.scopeValue)
                    """, [])
                if hasSessionTable {
                    try db.exec("CREATE INDEX IF NOT EXISTS idx_session_group_id ON session(groupID);")
                }
                try db.exec("""
                CREATE INDEX IF NOT EXISTS idx_server_group_name ON server_group(name);
                """)
                try db.exec("COMMIT")
            } catch {
                try? db.exec("ROLLBACK")
                throw error
            }
        }

        if current < 20 {
            // v0.29.x（Phase 12-C）：对话长期摘要。
            // 摘要是「较早消息的本地提取」，只用于控制模型输入长度；
            // 原始消息仍完整保留在 ai_message，可随时回看，摘要不替代原始记录。
            try db.exec("BEGIN IMMEDIATE")
            do {
                try addColumnIfMissing(db, table: "ai_conversation",
                                       column: "contextSummary",
                                       definition: "TEXT NOT NULL DEFAULT ''")
                try addColumnIfMissing(db, table: "ai_conversation",
                                       column: "contextSummaryAt",
                                       definition: "REAL")
                try addColumnIfMissing(db, table: "ai_conversation",
                                       column: "contextSummaryCovered",
                                       definition: "INTEGER NOT NULL DEFAULT 0")
                let columns = try db.query("SELECT name FROM pragma_table_info('ai_conversation')",
                                           map: { $0.text(0) })
                guard columns.contains("contextSummary"),
                      columns.contains("contextSummaryAt"),
                      columns.contains("contextSummaryCovered") else {
                    throw NSError(domain: "TermFlowDatabase", code: 20,
                                  userInfo: [NSLocalizedDescriptionKey:
                                             "schema 20 校验失败：ai_conversation 缺少上下文摘要列"])
                }
                try db.exec("COMMIT")
            } catch {
                try? db.exec("ROLLBACK")
                throw error
            }
        }

        if current < 21 {
            // v0.31.0 命令中心：
            // 1) snippet 表增量加 5 个可空列（适用范围与风险标注，旧数据原样保留，不改变旧命令行为）；
            // 2) 新建 command_preset_state 表（系统预置命令启停/排序状态；预置内容只在代码中，
            //    迁移不插入任何预置数据，多次启动幂等，升级不恢复已停用项）。
            // 事务内执行，失败回滚；升级前的 .pre-v21 备份已由 openAndMigrate 生成。
            try db.exec("BEGIN IMMEDIATE")
            do {
                // 兜底：正常库的 snippet 表由 v3 建库，必然存在；此处 IF NOT EXISTS
                // 仅为让异常旧库（表缺失）也能完成迁移，不进入外层「损坏重建」路径丢数据
                try db.exec("""
                CREATE TABLE IF NOT EXISTS snippet (
                    id          TEXT PRIMARY KEY,
                    name        TEXT NOT NULL,
                    content     TEXT NOT NULL,
                    note        TEXT NOT NULL DEFAULT '',
                    sortKey     INTEGER NOT NULL DEFAULT 0
                );
                """)
                try addColumnIfMissing(db, table: "snippet", column: "protocols",
                                       definition: "TEXT")
                try addColumnIfMissing(db, table: "snippet", column: "environments",
                                       definition: "TEXT")
                try addColumnIfMissing(db, table: "snippet", column: "vendors",
                                       definition: "TEXT")
                try addColumnIfMissing(db, table: "snippet", column: "risk",
                                       definition: "TEXT")
                try addColumnIfMissing(db, table: "snippet", column: "outputSensitivity",
                                       definition: "TEXT")
                try db.exec("""
                CREATE TABLE IF NOT EXISTS command_preset_state (
                    presetID TEXT PRIMARY KEY,
                    enabled  INTEGER NOT NULL DEFAULT 1,
                    sortKey  INTEGER NOT NULL DEFAULT 0
                );
                """)
                let snippetColumns = try db.query("SELECT name FROM pragma_table_info('snippet')",
                                                  map: { $0.text(0) })
                for column in ["protocols", "environments", "vendors", "risk", "outputSensitivity"] {
                    guard snippetColumns.contains(column) else {
                        throw NSError(domain: "TermFlowDatabase", code: 21,
                                      userInfo: [NSLocalizedDescriptionKey:
                                                 "schema 21 校验失败：snippet 缺少 \(column) 列"])
                    }
                }
                let stateColumns = try db.query("SELECT name FROM pragma_table_info('command_preset_state')",
                                                 map: { $0.text(0) })
                guard stateColumns.contains("presetID"),
                      stateColumns.contains("enabled"),
                      stateColumns.contains("sortKey") else {
                    throw NSError(domain: "TermFlowDatabase", code: 21,
                                  userInfo: [NSLocalizedDescriptionKey:
                                             "schema 21 校验失败：command_preset_state 列缺失"])
                }
                try db.exec("COMMIT")
            } catch {
                try? db.exec("ROLLBACK")
                throw error
            }
        }

        // MARK: v22 — TF-FMTS 传输任务持久化
        //
        // 只新增表，不修改既有表结构；不改写任何历史数据。
        // 用途：任务在应用退出后可识别（interrupted）并支持恢复、传输历史查询。
        if current < 22 {
            try db.exec("""
            CREATE TABLE IF NOT EXISTS transfer_job (
                id                   TEXT PRIMARY KEY,
                kind                 TEXT NOT NULL,
                state                TEXT NOT NULL,
                session_id           TEXT,
                source_connection_id TEXT,
                target_connection_id TEXT,
                source_label         TEXT NOT NULL DEFAULT '',
                target_label         TEXT NOT NULL DEFAULT '',
                source_path          TEXT,
                target_path          TEXT,
                file_name            TEXT NOT NULL,
                is_directory         INTEGER NOT NULL DEFAULT 0,
                total_bytes          INTEGER,
                transferred_bytes    INTEGER NOT NULL DEFAULT 0,
                error_message        TEXT,
                retry_count          INTEGER NOT NULL DEFAULT 0,
                created_at           TEXT NOT NULL,
                started_at           TEXT,
                finished_at          TEXT,
                resume_source_size   INTEGER,
                resume_source_modified TEXT,
                resume_offset        INTEGER NOT NULL DEFAULT 0,
                atomic_replace       INTEGER NOT NULL DEFAULT 1,
                temp_path            TEXT
            );
            """)
            try db.exec("""
            CREATE INDEX IF NOT EXISTS idx_transfer_job_created
            ON transfer_job(created_at DESC);
            """)
            try db.exec("""
            CREATE INDEX IF NOT EXISTS idx_transfer_job_state
            ON transfer_job(state);
            """)
        }

        // MARK: v23 — 传输任务归属（工作区 / 栏位 / 协议）
        //
        // 只加列与索引，不重写表、不动历史数据。
        // 为什么要落库：归属必须是「创建时」的事实，不能靠当前路径或名称推测；
        // 重启后 `workspace_id` 找不到对应窗口时一律按「未分类」进入历史，
        // 绝不因为路径相同就归到当时打开的工作区。
        if current < 23 {
            try db.exec("BEGIN IMMEDIATE")
            do {
                try addColumnIfMissing(db, table: "transfer_job",
                                       column: "protocol",
                                       definition: "TEXT NOT NULL DEFAULT 'sftp'")
                try addColumnIfMissing(db, table: "transfer_job",
                                       column: "workspace_id", definition: "TEXT")
                try addColumnIfMissing(db, table: "transfer_job",
                                       column: "origin_pane", definition: "TEXT")
                try addColumnIfMissing(db, table: "transfer_job",
                                       column: "workspace_label",
                                       definition: "TEXT NOT NULL DEFAULT ''")
                try db.exec("CREATE INDEX IF NOT EXISTS idx_transfer_job_workspace ON transfer_job(workspace_id, created_at DESC)")
                try db.exec("CREATE INDEX IF NOT EXISTS idx_transfer_job_protocol ON transfer_job(protocol)")
                try db.exec("COMMIT")
            } catch {
                try? db.exec("ROLLBACK")
                throw error
            }
        }

        // v24：AI 消息思考过程（reasoning_content）落盘
        if current < 24 {
            try addColumnIfMissing(db, table: "ai_message",
                                   column: "reasoning",
                                   definition: "TEXT NOT NULL DEFAULT ''")
        }

        // v25：AI 任务稳定归属 + 对话服务器归属（归属 ≠ 执行授权）
        //
        // - ai_task.assistantMessageID / generationID：任务创建时确定归属，重启后仍有效；
        //   旧任务为 NULL，视图层保留时间回退策略。
        // - ai_conversation.ownerConfigID：对话属于哪台服务器，仅用于会话跟随与分组，
        //   不参与 AI 执行目标（targetConfigIDs 仍是唯一授权来源）。
        //   旧数据用 targetConfigID 回填，保持历史归属连续。
        if current < 25 {
            try db.exec("BEGIN IMMEDIATE")
            do {
                try addColumnIfMissing(db, table: "ai_task",
                                       column: "assistantMessageID", definition: "TEXT")
                try addColumnIfMissing(db, table: "ai_task",
                                       column: "generationID", definition: "TEXT")
                try addColumnIfMissing(db, table: "ai_conversation",
                                       column: "ownerConfigID", definition: "TEXT")
                try db.exec("""
                UPDATE ai_conversation
                SET ownerConfigID = targetConfigID
                WHERE (ownerConfigID IS NULL OR ownerConfigID = '')
                  AND targetConfigID IS NOT NULL AND targetConfigID <> ''
                """)
                try db.exec("COMMIT")
            } catch {
                try? db.exec("ROLLBACK")
                throw error
            }
        }

        // v26：TF-OPS-01 统一资源模型（identity / ssh key / credential / proxy / forward / monitor panel / note）
        //
        // 只做 additive：新增表 + session 可空列；不迁移、不改写任何既有凭据或会话数据。
        // 资源之间的引用由应用层维护（引用计数/删除保护），不建级联外键，避免删除主机时误删笔记/凭据。
        if current < 26 {
            try db.exec("BEGIN IMMEDIATE")
            do {
                try addColumnIfMissing(db, table: "session",
                                       column: "identityID", definition: "TEXT")
                try addColumnIfMissing(db, table: "session",
                                       column: "proxyMode",
                                       definition: "TEXT NOT NULL DEFAULT 'direct'")
                try addColumnIfMissing(db, table: "session",
                                       column: "proxyProfileID", definition: "TEXT")
                try addColumnIfMissing(db, table: "session",
                                       column: "rdpCredentialID", definition: "TEXT")
                try db.exec("""
                CREATE TABLE IF NOT EXISTS ops_identity (
                    id              TEXT PRIMARY KEY,
                    name            TEXT NOT NULL DEFAULT '',
                    username        TEXT NOT NULL DEFAULT '',
                    authType        TEXT NOT NULL DEFAULT 'password',
                    keyID           TEXT,
                    credentialID    TEXT,
                    certificateID   TEXT,
                    agentMode       TEXT NOT NULL DEFAULT 'none',
                    createdAt       REAL NOT NULL,
                    updatedAt       REAL NOT NULL
                );
                CREATE TABLE IF NOT EXISTS ops_ssh_key (
                    id                  TEXT PRIMARY KEY,
                    name                TEXT NOT NULL DEFAULT '',
                    algorithm           TEXT NOT NULL DEFAULT 'ed25519',
                    publicKey           TEXT NOT NULL DEFAULT '',
                    fingerprintSHA256   TEXT NOT NULL DEFAULT '',
                    comment             TEXT NOT NULL DEFAULT '',
                    secretAccount       TEXT NOT NULL,
                    hasPassphrase       INTEGER NOT NULL DEFAULT 0,
                    managedFilePath     TEXT,
                    source              TEXT NOT NULL DEFAULT 'generated',
                    createdAt           REAL NOT NULL,
                    updatedAt           REAL NOT NULL
                );
                CREATE TABLE IF NOT EXISTS ops_credential (
                    id              TEXT PRIMARY KEY,
                    name            TEXT NOT NULL DEFAULT '',
                    kind            TEXT NOT NULL DEFAULT 'sshPassword',
                    username        TEXT,
                    secretAccount   TEXT NOT NULL,
                    createdAt       REAL NOT NULL,
                    updatedAt       REAL NOT NULL
                );
                CREATE TABLE IF NOT EXISTS ops_ssh_certificate (
                    id              TEXT PRIMARY KEY,
                    name            TEXT NOT NULL DEFAULT '',
                    publicCertPath  TEXT NOT NULL DEFAULT '',
                    createdAt       REAL NOT NULL,
                    updatedAt       REAL NOT NULL
                );
                CREATE TABLE IF NOT EXISTS ops_proxy_profile (
                    id              TEXT PRIMARY KEY,
                    name            TEXT NOT NULL DEFAULT '',
                    kind            TEXT NOT NULL DEFAULT 'socks5',
                    host            TEXT NOT NULL DEFAULT '',
                    port            INTEGER NOT NULL DEFAULT 1080,
                    username        TEXT NOT NULL DEFAULT '',
                    credentialID    TEXT,
                    command         TEXT NOT NULL DEFAULT '',
                    enabled         INTEGER NOT NULL DEFAULT 1,
                    createdAt       REAL NOT NULL,
                    updatedAt       REAL NOT NULL
                );
                CREATE TABLE IF NOT EXISTS ops_forward_rule (
                    id              TEXT PRIMARY KEY,
                    name            TEXT NOT NULL DEFAULT '',
                    kind            TEXT NOT NULL DEFAULT 'local',
                    sessionID       TEXT NOT NULL,
                    localHost       TEXT NOT NULL DEFAULT '127.0.0.1',
                    localPort       INTEGER NOT NULL DEFAULT 0,
                    remoteHost      TEXT NOT NULL DEFAULT '',
                    remotePort      INTEGER NOT NULL DEFAULT 0,
                    autoStart       INTEGER NOT NULL DEFAULT 0,
                    autoResume      INTEGER NOT NULL DEFAULT 0,
                    enabled         INTEGER NOT NULL DEFAULT 1,
                    createdAt       REAL NOT NULL,
                    updatedAt       REAL NOT NULL
                );
                CREATE TABLE IF NOT EXISTS ops_monitor_panel (
                    id              TEXT PRIMARY KEY,
                    name            TEXT NOT NULL DEFAULT '',
                    refreshInterval REAL NOT NULL DEFAULT 5,
                    layout          TEXT NOT NULL DEFAULT 'list',
                    metricsJSON     TEXT NOT NULL DEFAULT '[]',
                    createdAt       REAL NOT NULL,
                    updatedAt       REAL NOT NULL
                );
                CREATE TABLE IF NOT EXISTS ops_monitor_panel_host (
                    panelID         TEXT NOT NULL,
                    sessionID       TEXT NOT NULL,
                    sortOrder       INTEGER NOT NULL DEFAULT 0,
                    PRIMARY KEY (panelID, sessionID)
                );
                CREATE TABLE IF NOT EXISTS ops_note (
                    id              TEXT PRIMARY KEY,
                    title           TEXT NOT NULL DEFAULT '',
                    bodyMarkdown    TEXT NOT NULL DEFAULT '',
                    groupName       TEXT NOT NULL DEFAULT '',
                    createdAt       REAL NOT NULL,
                    updatedAt       REAL NOT NULL
                );
                CREATE TABLE IF NOT EXISTS ops_note_host (
                    noteID          TEXT NOT NULL,
                    sessionID       TEXT NOT NULL,
                    PRIMARY KEY (noteID, sessionID)
                );
                CREATE TABLE IF NOT EXISTS ops_note_tag (
                    noteID          TEXT NOT NULL,
                    tag             TEXT NOT NULL,
                    PRIMARY KEY (noteID, tag)
                );
                CREATE INDEX IF NOT EXISTS idx_ops_forward_rule_session ON ops_forward_rule(sessionID);
                CREATE INDEX IF NOT EXISTS idx_ops_monitor_panel_host_session ON ops_monitor_panel_host(sessionID);
                CREATE INDEX IF NOT EXISTS idx_ops_note_host_session ON ops_note_host(sessionID);
                CREATE INDEX IF NOT EXISTS idx_ops_note_tag_tag ON ops_note_tag(tag);
                """)
                try db.exec("COMMIT")
            } catch {
                try? db.exec("ROLLBACK")
                throw error
            }
        }

        // v27：TF-OPS-WORKBENCH-02 §7.4 —— 动态转发（-D）SOCKS5 认证
        //
        // 只做 additive：为端口转发规则补三列。旧规则 socksAuth = 0，行为与升级前一致
        // （仅本机无认证），不会因为升级突然要求密码。
        if current < 27 {
            try addColumnIfMissing(db, table: "ops_forward_rule",
                                   column: "socksAuth",
                                   definition: "INTEGER NOT NULL DEFAULT 0")
            try addColumnIfMissing(db, table: "ops_forward_rule",
                                   column: "socksUsername",
                                   definition: "TEXT NOT NULL DEFAULT ''")
            try addColumnIfMissing(db, table: "ops_forward_rule",
                                   column: "socksCredentialID", definition: "TEXT")
        }

        // v28：TF-OPS-WORKBENCH-02 §5.2 / §5.3 —— SSH Agent 与 SSH Certificate
        //
        // 只做 additive：
        // - 新表 ops_certificate（证书是可公开信息，原文与元数据都落库）；
        // - ops_identity 补 agentIdentity（选中的 agent 身份公钥 blob，base64）。
        // 旧身份 agentIdentity 为空 → 与升级前一致（Agent 不可用），不会突然改变行为。
        if current < 28 {
            try db.run("""
                CREATE TABLE IF NOT EXISTS ops_ssh_certificate (
                    id                          TEXT PRIMARY KEY,
                    name                        TEXT NOT NULL DEFAULT '',
                    certificateText             TEXT NOT NULL DEFAULT '',
                    publicCertPath              TEXT NOT NULL DEFAULT '',
                    keyType                     TEXT NOT NULL DEFAULT '',
                    baseAlgorithm               TEXT NOT NULL DEFAULT '',
                    keyID                       TEXT NOT NULL DEFAULT '',
                    principalsJSON              TEXT NOT NULL DEFAULT '[]',
                    validAfter                  REAL,
                    validBefore                 REAL,
                    caFingerprintSHA256         TEXT NOT NULL DEFAULT '',
                    publicKeyFingerprintSHA256  TEXT NOT NULL DEFAULT '',
                    createdAt                   REAL NOT NULL,
                    updatedAt                   REAL NOT NULL
                );
                """)
            try addColumnIfMissing(db, table: "ops_identity",
                                   column: "agentIdentity",
                                   definition: "TEXT NOT NULL DEFAULT ''")
        }

        // v22 表结构补齐：针对「transfer_job 已建但缺 temp_path」的半迁移库
        // （早期 v22 草案没有该列）。新建库的建表语句已包含，这里是幂等的。
        let transferTables = try db.query(
            "SELECT name FROM sqlite_master WHERE type='table' AND name='transfer_job'",
            map: { $0.text(0) }
        )
        if !transferTables.isEmpty {
            try addColumnIfMissing(db, table: "transfer_job",
                                   column: "temp_path", definition: "TEXT")
        }

        try db.run("PRAGMA user_version = \(schemaVersion)")
    }

    /// 仅当列不存在时补列。不能写成 `try? ALTER`：那样真正失败也会被吞掉，
    /// 最后仍把 user_version 提升到 15，留下「版本已升级但列缺失」的半迁移数据库。
    private static func addColumnIfMissing(_ db: SQLiteDatabase,
                                           table: String,
                                           column: String,
                                           definition: String) throws {
        let columns = try db.query("SELECT name FROM pragma_table_info('\(table)')",
                                   map: { $0.text(0) })
        guard !columns.contains(column) else { return }
        try db.exec("ALTER TABLE \(table) ADD COLUMN \(column) \(definition)")
    }
}
