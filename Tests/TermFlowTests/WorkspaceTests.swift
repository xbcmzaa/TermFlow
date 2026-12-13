import Testing
import Foundation
import Citadel
import Crypto
import NIO
import NIOSSH
@testable import TermFlow

/// 工作区快照（Phase 1 骨架）：保存/恢复/过滤规则
/// 通过 WorkspaceService.overrideFileURL 注入临时路径，避免污染真实 workspace.json
@Suite(.serialized)
@MainActor
struct WorkspaceTests {

    // MARK: - 测试环境

    private struct Fixture {
        let dir: URL
        let store: SessionStore
        let knownHosts: KnownHostsStore
    }

    private func makeFixture() throws -> Fixture {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("xt-workspace-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let db = try AppDatabase.openDatabase(at: dir.appendingPathComponent("test.sqlite").path)
        WorkspaceService.overrideDatabase = db
        let store = SessionStore(database: db)
        let knownHosts = KnownHostsStore(database: db)
        return Fixture(dir: dir, store: store, knownHosts: knownHosts)
    }

    private func teardown(_ fixture: Fixture) {
        WorkspaceService.overrideDatabase = nil
        try? FileManager.default.removeItem(at: fixture.dir)
    }

    /// 密钥认证会话（恢复流程不读钥钥文件，路径随意）
    private func keyConfig(name: String) -> SessionConfig {
        var config = SessionConfig()
        config.name = name
        config.host = "127.0.0.1"
        config.auth = .key
        config.keyPath = "/nonexistent/id_ed25519"
        return config
    }

    /// 必然拒绝连接的配置（分屏等生命周期测试用，避免碰真实端口）
    private func deadConfig(name: String) -> SessionConfig {
        var config = SessionConfig()
        config.name = name
        config.host = "127.0.0.1"
        config.port = 1
        config.auth = .key
        config.keyPath = "/nonexistent/id_ed25519"
        return config
    }

    private func writeSnapshot(_ snapshot: WorkspaceSnapshot) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(snapshot)
        let db = try #require(WorkspaceService.overrideDatabase)
        try db.run(
            "INSERT INTO workspace(key, value) VALUES('snapshot', ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value",
            [.text(String(decoding: data, as: UTF8.self))]
        )
    }

    // MARK: - 恢复

    @Test("恢复工作区：按快照重建标签结构、恢复活跃标签且不自动连接")
    func restoreRebuildsTabsWithoutConnecting() throws {
        let fixture = try makeFixture()
        defer { teardown(fixture) }

        let termConfig = keyConfig(name: "终端机")
        let fileConfig = keyConfig(name: "文件机")
        fixture.store.upsert(termConfig)
        fixture.store.upsert(fileConfig)

        try writeSnapshot(WorkspaceSnapshot(
            tabs: [
                .init(configID: termConfig.id, kind: "terminal"),
                .init(configID: fileConfig.id, kind: "files"),
            ],
            activeConfigID: fileConfig.id
        ))

        let appState = AppState(store: fixture.store)
        appState.restoreWorkspaceIfAvailable()

        #expect(appState.openTabs.count == 2)

        guard case .terminal(let term)? = appState.openTabs.first else {
            Issue.record("第一个标签应为终端")
            return
        }
        #expect(term.config.id == termConfig.id)
        #expect(term.isRestored)
        #expect(term.phase == .idle)  // 恢复不自动连接，等用户点击

        guard case .files(let sftp)? = appState.openTabs.last else {
            Issue.record("第二个标签应为文件管理")
            return
        }
        #expect(sftp.config.id == fileConfig.id)
        #expect(sftp.isRestored)
        #expect(appState.activeTabID == sftp.id)  // 活跃标签恢复
        #expect(appState.openTabs.first?.isConnected == false)  // 恢复态不得显示为已连接
        #expect(appState.openTabs.last?.isConnected == false)

        // 恢复后磁盘快照规范化为实际恢复结果
        let saved = try #require(WorkspaceService.load())
        #expect(saved.tabs.map(\.configID) == [termConfig.id, fileConfig.id])
        #expect(saved.activeConfigID == fileConfig.id)

        // 幂等：重复调用不再恢复
        appState.restoreWorkspaceIfAvailable()
        #expect(appState.openTabs.count == 2)
    }

    @Test("恢复时跳过会话库中已删除的配置")
    func restoreSkipsDeletedConfigs() throws {
        let fixture = try makeFixture()
        defer { teardown(fixture) }

        let alive = keyConfig(name: "存活会话")
        fixture.store.upsert(alive)

        try writeSnapshot(WorkspaceSnapshot(
            tabs: [
                .init(configID: alive.id, kind: "terminal"),
                .init(configID: UUID(), kind: "terminal"),  // 已删除的配置
                .init(configID: alive.id, kind: "unknown"),  // 未知类型
            ],
            activeConfigID: nil
        ))

        let appState = AppState(store: fixture.store)
        appState.restoreWorkspaceIfAvailable()

        #expect(appState.openTabs.count == 1)
        guard case .terminal(let session)? = appState.openTabs.first else {
            Issue.record("应只恢复存活会话的终端标签")
            return
        }
        #expect(session.config.id == alive.id)

        // 失效条目在恢复后被从磁盘快照清理
        let saved = try #require(WorkspaceService.load())
        #expect(saved.tabs.count == 1)
        #expect(saved.tabs.first?.configID == alive.id)
    }

    // MARK: - 保存

    @Test("快照保存过滤已结束标签并记录活跃标签")
    func saveFiltersEndedTabsAndRecordsActive() throws {
        let fixture = try makeFixture()
        defer { teardown(fixture) }

        let a = keyConfig(name: "会话A")
        let b = keyConfig(name: "会话B")
        fixture.store.upsert(a)
        fixture.store.upsert(b)

        let appState = AppState(store: fixture.store)
        appState.openNewTerminal(a, restored: true)       // 标签变化 → didSet 自动保存
        appState.openNewFileBrowser(b, restored: true)

        // 模拟失效会话：关闭第一个终端标签但不移除（标签仍在列表，标记已结束）
        guard case .terminal(let dead)? = appState.openTabs.first else {
            Issue.record("前置失败：应有终端标签")
            return
        }
        dead.disconnect()  // phase → .closed → isEnded

        // 激活文件标签（触发 activeTabID didSet 自动保存）
        guard case .files(let sftp)? = appState.openTabs.last else {
            Issue.record("前置失败：应有文件标签")
            return
        }
        appState.activeTabID = sftp.id
        appState.saveWorkspaceSnapshot()  // 显式再保存一次，验证与自动保存一致

        let saved = try #require(WorkspaceService.load())
        #expect(saved.tabs.count == 1)                    // 已结束标签被过滤
        #expect(saved.tabs.first?.kind == "files")
        #expect(saved.tabs.first?.configID == b.id)
        #expect(saved.activeConfigID == b.id)

        // 回环验证：新 AppState 从该快照恢复出同样结构
        let restored = AppState(store: fixture.store)
        restored.restoreWorkspaceIfAvailable()
        #expect(restored.openTabs.count == 1)
        guard case .files(let resumed)? = restored.openTabs.first else {
            Issue.record("回环恢复应为文件标签")
            return
        }
        #expect(resumed.config.id == b.id)
        #expect(resumed.isRestored)
    }

    @Test("广播模式：输入只发到已连接终端且排除源会话")
    func broadcastOnlyReachesOtherTerminals() async throws {
        let fixture = try makeFixture()
        defer { teardown(fixture) }
        let appState = AppState(store: fixture.store)

        let config = keyConfig(name: "广播机")
        fixture.store.upsert(config)

        // 两个恢复态（idle 未连接）终端标签：广播不崩溃、不发送
        appState.openNewTerminal(config, restored: true)
        appState.openNewTerminal(config, restored: true)
        let shells = appState.terminalSessions
        let (_, broadcast) = appState.registerTestWorkspace(shells: shells)
        #expect(broadcast.isEnabled == false)
        broadcast.isEnabled = true

        if case .terminal(let first)? = appState.openTabs.first {
            broadcast.dispatch(Array("echo hi\n".utf8), excluding: first.id)
        }
        broadcast.dispatch(Array("echo hi\n".utf8), excluding: nil)
        #expect(broadcast.isEnabled == true)

        // 未连接的会话保持 idle（广播不影响状态）
        for tab in appState.openTabs {
            if case .terminal(let s) = tab {
                #expect(s.phase == TerminalSession.Phase.idle)
            }
        }
    }

    @Test("分屏：上限 3 个附加格、关闭 pane、关闭标签清理全部")
    func splitPanesLifecycle() throws {
        let fixture = try makeFixture()
        defer { teardown(fixture) }
        let appState = AppState(store: fixture.store)

        let config = deadConfig(name: "分屏机")
        fixture.store.upsert(config)
        appState.openNewTerminal(config, restored: false)

        // SFTP 标签不可分屏
        #expect(appState.splitActiveTerminal() == true)  // 首个：主会话 connected 前提不强制
        guard case .terminal(let main)? = appState.activeTab else {
            Issue.record("主标签应为终端")
            return
        }
        #expect(main.panes.count == 1)

        // TF-SSH-MULTIVIEW：上限提升到 8 个附加（主会话 + 8 = 9 格）
        while main.panes.count < 8 {
            #expect(appState.splitActiveTerminal() == true)
        }
        #expect(main.panes.count == 8)
        #expect(appState.splitActiveTerminal() == false, "超过 9 格必须拒绝")
        #expect(main.panes.count == 8)

        // 关闭一个 pane
        appState.closePane(of: main, paneID: main.panes[0].id)
        #expect(main.panes.count == 7)

        // 关闭整个标签 → 全部 pane 清理
        guard let tab = appState.openTabs.first else { return }
        appState.close(tab)
        #expect(appState.openTabs.isEmpty)
        #expect(main.panes.isEmpty)
        #expect(main.phase == .closed)
    }

    @Test("广播含分屏 pane：输入同步到 pane")
    func broadcastReachesPanes() throws {
        let fixture = try makeFixture()
        defer { teardown(fixture) }
        let appState = AppState(store: fixture.store)

        let config = deadConfig(name: "广播分屏机")
        fixture.store.upsert(config)
        appState.openNewTerminal(config, restored: true)  // 不连接，纯结构
        guard case .terminal(let main)? = appState.activeTab else { return }

        // 手动加一个恢复态 pane（不 start，避免真实连接）：广播只发 connected，idle pane 不受影响
        let pane = TerminalSession(
            config: config,
            credentials: .keyFile(config.keyPath, passphrase: nil),
            hostKeyDecider: { _ in true }
        )
        pane.isRestored = true
        main.panes.append(pane)
        let (_, broadcast) = appState.registerTestWorkspace(shells: [main, pane])
        broadcast.isEnabled = true

        // 主/pane 均 idle：广播不崩溃、状态不变
        broadcast.dispatch(Array("echo hi\n".utf8), excluding: nil)
        #expect(pane.phase == .idle)
        #expect(main.phase == .idle)
    }

    @Test("空标签列表保存为空快照，恢复时为 no-op")
    func emptyTabsSnapshotIsNoOpOnRestore() throws {
        let fixture = try makeFixture()
        defer { teardown(fixture) }

        let appState = AppState(store: fixture.store)
        // 全部标签关闭后保存 → 快照清空（防止旧快照残留导致下次误恢复）
        appState.saveWorkspaceSnapshot()

        let saved = try #require(WorkspaceService.load())
        #expect(saved.tabs.isEmpty)
        #expect(saved.activeConfigID == nil)

        // 空快照恢复 → 不开任何标签
        let restored = AppState(store: fixture.store)
        restored.restoreWorkspaceIfAvailable()
        #expect(restored.openTabs.isEmpty)
    }

    // MARK: - 连接流（v0.6.1：异步凭据解析 + Touch ID 路由 + 缺凭据防护）

    /// 密码认证会话（连接流测试用，端口 1 必然连接失败，不碰真实服务器）
    private func passwordConfig(name: String) -> SessionConfig {
        var config = SessionConfig()
        config.name = name
        config.host = "127.0.0.1"
        config.port = 1
        config.auth = .password
        config.username = "u"
        return config
    }

    @Test("连接流：密码会话缺凭据 → 弹凭据框且不开标签")
    func connectFlowPromptsWhenPasswordMissing() async throws {
        let fixture = try makeFixture()
        defer { teardown(fixture) }
        let appState = AppState(store: fixture.store, secretVault: makeIsolatedSecretVault())
        let config = passwordConfig(name: "缺密码机")
        fixture.store.upsert(config)

        await appState.connectFlow(config, intent: .terminal, overridePassword: nil)

        guard case .credentials(let model)? = appState.activeSheet else {
            Issue.record("应弹出凭据框")
            return
        }
        #expect(model.config.id == config.id)
        #expect(appState.openTabs.isEmpty)   // 没有凭据不得拿空密码硬连
    }

    @Test("连接流：加密库有密码 → 直接开标签不弹框")
    func connectFlowOpensTabWithStoredPassword() async throws {
        let fixture = try makeFixture()
        defer { teardown(fixture) }
        let vault = makeIsolatedSecretVault()
        let appState = AppState(store: fixture.store, secretVault: vault)
        let config = passwordConfig(name: "有密码机")
        fixture.store.upsert(config)
        try vault.save("pw", account: SecretStore.sessionAccount(config.id))
        defer {
            vault.delete(account: SecretStore.sessionAccount(config.id))
            vault.deleteMasterKeyForTesting()
        }

        await appState.connectFlow(config, intent: .terminal, overridePassword: nil)

        #expect(appState.openTabs.count == 1)
        if case .credentials? = appState.activeSheet {
            Issue.record("已有保存密码时不应再弹凭据框")
        }
        // 清理：断开会话，停止后台连接尝试
        appState.close(appState.openTabs[0])
    }

    @Test("连接流：选择身份后不再要求输入会话密码")
    func connectFlowSkipsPasswordPromptForIdentitySession() async throws {
        let fixture = try makeFixture()
        defer { teardown(fixture) }
        let vault = makeIsolatedSecretVault()
        defer { vault.deleteMasterKeyForTesting() }
        let appState = AppState(store: fixture.store, secretVault: vault)

        // 身份指向凭据：密码只存在「凭据」账号下，会话账号（session:<id>）本来就没有秘密
        let credential = try appState.keychain.saveCredential(name: "生产密码", kind: .sshPassword,
                                                              secret: "pw")
        var identity = OpsIdentity(name: "生产身份", username: "u", authType: .password)
        identity.credentialID = credential.id
        _ = try appState.keychain.saveIdentity(identity)

        var config = passwordConfig(name: "身份机")
        config.identityID = identity.id
        fixture.store.upsert(config)

        await appState.connectFlow(config, intent: .terminal, overridePassword: nil)

        if case .credentials? = appState.activeSheet {
            Issue.record("已选择身份时不应再弹凭据框（密码在钥匙串的凭据里）")
        }
        #expect(appState.openTabs.count == 1)
        guard case .terminal(let session)? = appState.openTabs.first else { return }
        if case .password(let password) = session.credentials {
            #expect(password == "pw")   // 用的是身份引用的凭据，不是会话账号
        } else {
            Issue.record("身份会话应解析为 .password 凭据")
        }
        appState.close(appState.openTabs[0])
    }

    @Test("连接流：身份不可用时不静默回退到会话密码")
    func connectFlowDoesNotFallBackToSessionPasswordWhenIdentityUnusable() async throws {
        let fixture = try makeFixture()
        defer { teardown(fixture) }
        let vault = makeIsolatedSecretVault()
        defer { vault.deleteMasterKeyForTesting() }
        let appState = AppState(store: fixture.store, secretVault: vault)

        // 凭据没有保存密码（用户只建了凭据壳）：身份不可用
        let credential = try appState.keychain.saveCredential(name: "空凭据", kind: .sshPassword,
                                                              secret: nil)
        var identity = OpsIdentity(name: "坏身份", username: "u", authType: .password)
        identity.credentialID = credential.id
        _ = try appState.keychain.saveIdentity(identity)

        var config = passwordConfig(name: "回退机")
        config.identityID = identity.id
        fixture.store.upsert(config)
        // 会话账号下留着旧密码：修复前会静默回退到它
        try vault.save("old-pw", account: SecretStore.sessionAccount(config.id))

        await appState.connectFlow(config, intent: .terminal, overridePassword: nil)

        if case .credentials? = appState.activeSheet {
            Issue.record("身份已配置时不应弹会话密码框")
        }
        #expect(appState.openTabs.count == 1)
        guard case .terminal(let session)? = appState.openTabs.first else { return }
        guard case .unresolvedIdentity(let reason) = session.credentials else {
            Issue.record("身份不可用应保留明确错误，而不是回退到会话密码")
            return
        }
        #expect(reason.contains("凭据"))
        appState.close(appState.openTabs[0])
    }

    @Test("连接流：恢复标签原位替换占位会话")
    func connectFlowReplacesRestoredTabInPlace() async throws {
        let fixture = try makeFixture()
        defer { teardown(fixture) }
        let appState = AppState(store: fixture.store, secretVault: makeIsolatedSecretVault())
        let config = passwordConfig(name: "恢复机")
        fixture.store.upsert(config)

        appState.openNewTerminal(config, restored: true)
        guard case .terminal(let placeholder)? = appState.openTabs.first else {
            Issue.record("前置失败：应有恢复标签")
            return
        }

        await appState.connectFlow(config, intent: .terminal, overridePassword: "pw", replaceID: placeholder.id)

        #expect(appState.openTabs.count == 1)   // 原位替换，不是追加
        guard case .terminal(let fresh)? = appState.openTabs.first else {
            Issue.record("替换后应为终端标签")
            return
        }
        #expect(fresh.id != placeholder.id)
        #expect(fresh.isRestored == false)
        #expect(appState.activeTabID == fresh.id)

        appState.close(appState.openTabs[0])
    }

    // MARK: - 分屏持久化（v0.7.0：paneCount 进快照 + 恢复占位 + 重连统一重建）

    private func waitUntil(
        timeout: TimeInterval = 12,
        _ condition: @MainActor () -> Bool
    ) async -> Bool {
        let start = Date()
        while Date().timeIntervalSince(start) < timeout {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(30))
        }
        return condition()
    }

    @Test("快照 paneCount 编解码：新字段往返 + 旧快照默认 0")
    func snapshotPaneCountCodable() throws {
        let snapshot = WorkspaceSnapshot(
            tabs: [
                .init(configID: UUID(), kind: "terminal", paneCount: 3),
                .init(configID: UUID(), kind: "files")
            ],
            activeConfigID: nil
        )
        let data = try JSONEncoder().encode(snapshot)
        let decoded = try JSONDecoder().decode(WorkspaceSnapshot.self, from: data)
        #expect(decoded.tabs[0].paneCount == 3)
        #expect(decoded.tabs[1].paneCount == 0)

        // 旧快照（v0.6.x，无 paneCount 字段）→ 默认 0，不崩
        let legacy = """
        {"tabs":[{"configID":"\(UUID().uuidString)","kind":"terminal"}],"activeConfigID":null}
        """
        let legacyDecoded = try JSONDecoder().decode(WorkspaceSnapshot.self, from: Data(legacy.utf8))
        #expect(legacyDecoded.tabs[0].paneCount == 0)
    }

    @Test("保存快照：分屏数随终端标签写入")
    func snapshotSavesPaneCount() throws {
        let fixture = try makeFixture()
        defer { teardown(fixture) }
        let appState = AppState(store: fixture.store)
        let config = deadConfig(name: "分屏保存机")
        fixture.store.upsert(config)

        // 恢复态占位标签（idle，不计 isEnded）+ 两次分屏
        appState.openNewTerminal(config, restored: true)
        #expect(appState.splitActiveTerminal())
        #expect(appState.splitActiveTerminal())

        appState.saveWorkspaceSnapshot()
        let saved = try #require(WorkspaceService.load())
        #expect(saved.tabs.count == 1)
        #expect(saved.tabs[0].paneCount == 2, "分屏数应写入快照")

        // 清理：断开重试中的分屏 pane
        appState.close(appState.openTabs[0])
    }

    @Test("恢复标签：按 paneCount 建占位分屏，不自动连接")
    func restoreRebuildsPlaceholderPanes() throws {
        let fixture = try makeFixture()
        defer { teardown(fixture) }
        let appState = AppState(store: fixture.store)
        let config = deadConfig(name: "恢复分屏机")
        fixture.store.upsert(config)

        try writeSnapshot(WorkspaceSnapshot(
            tabs: [.init(configID: config.id, kind: "terminal", paneCount: 2)],
            activeConfigID: config.id
        ))
        appState.restoreWorkspaceIfAvailable()

        guard case .terminal(let session)? = appState.openTabs.first else {
            Issue.record("前置失败：应有恢复标签")
            return
        }
        #expect(session.isRestored)
        #expect(session.phase == .idle)
        #expect(session.panes.count == 2)
        #expect(session.panes.allSatisfy { $0.isRestored }, "占位 pane 应标记 isRestored")
        #expect(session.panes.allSatisfy { $0.phase == .idle }, "占位 pane 不得自动连接")

        appState.close(appState.openTabs[0])
    }

    @Test("恢复标签：8 视图（7 附加 pane）全量恢复，超限截断到 maxPanes-1")
    func restorePaneCountEightViewsAndCap() throws {
        let fixture = try makeFixture()
        defer { teardown(fixture) }
        let appState = AppState(store: fixture.store)

        // 7 附加 pane = 8 视图满格：全量恢复
        let fullConfig = deadConfig(name: "满格恢复机")
        fixture.store.upsert(fullConfig)
        try writeSnapshot(WorkspaceSnapshot(
            tabs: [.init(configID: fullConfig.id, kind: "terminal", paneCount: 7)],
            activeConfigID: nil
        ))
        appState.restoreWorkspaceIfAvailable()
        guard case .terminal(let full)? = appState.openTabs.first else {
            Issue.record("前置失败：应有满格恢复标签")
            return
        }
        #expect(full.panes.count == 7, "8 视图快照应恢复 7 个附加 pane")
        appState.close(appState.openTabs[0])

        // 99 附加 pane（脏数据/未来版本）：截断到 maxPanes-1 = 7，不崩。
        // restoreWorkspaceIfAvailable 每实例只允许一次（didRestoreWorkspace 守卫）→ 新建实例
        let dirtyConfig = deadConfig(name: "脏数据恢复机")
        fixture.store.upsert(dirtyConfig)
        try writeSnapshot(WorkspaceSnapshot(
            tabs: [.init(configID: dirtyConfig.id, kind: "terminal", paneCount: 99)],
            activeConfigID: nil
        ))
        let dirtyState = AppState(store: fixture.store)
        dirtyState.restoreWorkspaceIfAvailable()
        guard case .terminal(let dirty)? = dirtyState.openTabs.first else {
            Issue.record("前置失败：应有脏数据恢复标签")
            return
        }
        #expect(dirty.panes.count == SSHWorkspaceLayout.maxPanes - 1, "超限 paneCount 应截断")
        dirtyState.close(dirtyState.openTabs[0])
    }

    @Test("重连恢复标签：分屏 pane 统一重建并共享凭据")
    func reconnectRestoredTabRebuildsPanes() async throws {
        // 真实 mock 服务器：主会话与 pane 都要真实连上
        let hostKey = Curve25519.Signing.PrivateKey()
        let port = 22000 + Int.random(in: 0...3000)
        let server = try await SSHServer.host(
            host: "127.0.0.1",
            port: port,
            hostKeys: [NIOSSHPrivateKey(ed25519Key: hostKey)],
            authenticationDelegate: MockAuth(username: "u", password: "pw")
        )
        server.enableShell(withDelegate: PaneReconnectShell())

        let fixture = try makeFixture()
        defer { teardown(fixture) }
        let vault = makeIsolatedSecretVault()
        let appState = AppState(store: fixture.store, knownHosts: fixture.knownHosts,
                                secretVault: vault)
        var config = SessionConfig()
        config.host = "127.0.0.1"
        config.port = port
        config.username = "u"
        config.auth = .password
        config.name = "分屏重连机"
        fixture.store.upsert(config)
        try vault.save("pw", account: SecretStore.sessionAccount(config.id))
        defer {
            vault.delete(account: SecretStore.sessionAccount(config.id))
            vault.deleteMasterKeyForTesting()
        }

        // 预信任 mock 服务器主机密钥（否则 TOFU 确认在测试里无人应答，握手 10s 超时）
        try trustMockHostKey(fixture.knownHosts, hostKey: hostKey, port: port)

        // 快照恢复：主 + 2 个占位 pane
        try writeSnapshot(WorkspaceSnapshot(
            tabs: [.init(configID: config.id, kind: "terminal", paneCount: 2)],
            activeConfigID: config.id
        ))
        appState.restoreWorkspaceIfAvailable()
        guard case .terminal(let placeholder)? = appState.openTabs.first else {
            Issue.record("前置失败：应有恢复标签")
            return
        }
        #expect(placeholder.panes.count == 2)

        // 点击"连接"：主会话与全部 pane 一起真实重连（凭据一次解析共享）
        appState.startRestoredTerminal(placeholder)

        let allConnected = await waitUntil(timeout: 15) {
            guard case .terminal(let s)? = appState.openTabs.first else { return false }
            return s.phase == .connected
                && s.panes.count == 2
                && s.panes.allSatisfy { $0.phase == .connected }
        }
        if !allConnected {
            if case .terminal(let s)? = appState.openTabs.first {
                print("诊断：主会话 phase=\(s.phase) panes=\(s.panes.map { String(describing: $0.phase) })")
            } else {
                print("诊断：无标签 tabs=\(appState.openTabs.count) sheet=\(String(describing: appState.activeSheet))")
            }
        }
        #expect(allConnected, "主会话与分屏 pane 应统一重建连接")

        appState.close(appState.openTabs[0])
        nonisolated(unsafe) let unsafeServer = server
        try? await unsafeServer.close()
    }

    /// 用测试生成的 ed25519 服务器密钥构造 wire 格式公钥并写入信任（免 TOFU 弹窗阻塞握手）
    private func trustMockHostKey(_ knownHosts: KnownHostsStore,
                                  hostKey: Curve25519.Signing.PrivateKey,
                                  port: Int) throws {
        var wire = ByteBuffer()
        let name = Array("ssh-ed25519".utf8)
        wire.writeInteger(UInt32(name.count))
        wire.writeContiguousBytes(name)
        let raw = Array(hostKey.publicKey.rawRepresentation)
        wire.writeInteger(UInt32(raw.count))
        wire.writeContiguousBytes(raw)
        let publicKey = try NIOSSHPublicKey(
            openSSHPublicKey: "ssh-ed25519 " + Data(wire.readableBytesView).base64EncodedString()
        )
        let challenge = try #require(HostKeyFingerprint.challenge(for: publicKey))
        knownHosts.trust(host: "127.0.0.1", port: port, challenge: challenge)
    }
}

/// 重连分屏测试用 shell：连接即发 banner
private struct PaneReconnectShell: ShellDelegate {
    func startShell(
        inbound: AsyncStream<ShellClientEvent>,
        outbound: ShellOutboundWriter,
        context: SSHShellContext
    ) async throws {
        outbound.write("PANE-READY\r\n")
        for await _ in inbound { }
    }
}
