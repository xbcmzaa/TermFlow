import Testing
import Foundation
import Crypto
@testable import TermFlow

/// 主机密钥信任库（TOFU）：存储与决策流程
@Suite(.serialized)
@MainActor
struct KnownHostsStoreTests {

    private struct Fixture {
        let dir: URL
        let dbPath: String
        let store: KnownHostsStore
        let appState: AppState
    }

    private func makeFixture() throws -> Fixture {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("xt-knownhosts-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let db = try AppDatabase.openDatabase(at: dir.appendingPathComponent("test.sqlite").path)
        let store = KnownHostsStore(database: db)
        let appState = AppState(
            store: SessionStore(database: db),
            knownHosts: store
        )
        return Fixture(dir: dir, dbPath: db.path, store: store, appState: appState)
    }

    private func teardown(_ fixture: Fixture) {
        try? FileManager.default.removeItem(at: fixture.dir)
    }

    private func challenge(blob: Data, keyType: String = "ssh-ed25519") -> HostKeyChallenge {
        let fp = Data(SHA256.hash(data: blob)).base64EncodedString()
            .replacingOccurrences(of: "=", with: "")
        return HostKeyChallenge(keyType: keyType, blob: blob, fingerprint: "SHA256:\(fp)")
    }

    private func waitUntil(timeout: TimeInterval = 3, _ cond: @MainActor () -> Bool) async -> Bool {
        let start = Date()
        while Date().timeIntervalSince(start) < timeout {
            if cond() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return cond()
    }

    // MARK: - 存储层

    @Test("信任后可查询、持久化可重载、可移除")
    func trustPersistReloadRemove() throws {
        let fixture = try makeFixture()
        defer { teardown(fixture) }
        let store = fixture.store

        #expect(store.known(host: "srv", port: 22) == nil)
        store.trust(host: "srv", port: 22, challenge: challenge(blob: Data([1, 2, 3])))

        let record = try #require(store.known(host: "srv", port: 22))
        #expect(record.keyType == "ssh-ed25519")
        #expect(record.blob == Data([1, 2, 3]))
        #expect(store.matches(record: record, challenge: challenge(blob: Data([1, 2, 3]))))
        #expect(!store.matches(record: record, challenge: challenge(blob: Data([9, 9]))))
        #expect(!store.matches(record: record, challenge: challenge(blob: Data([1, 2, 3]), keyType: "ecdsa-sha2-nistp256")))

        // 重载持久化数据（新连接同库）
        let store2 = KnownHostsStore(database: try AppDatabase.openDatabase(at: fixture.dbPath))
        let reloaded = try #require(store2.known(host: "srv", port: 22))
        #expect(reloaded.blob == Data([1, 2, 3]))
        #expect(reloaded.fingerprint.hasPrefix("SHA256:"))

        // 移除
        store2.remove(host: "srv", port: 22)
        #expect(store2.known(host: "srv", port: 22) == nil)
    }

    @Test("同一主机重复信任为覆盖、损坏文件备份后从空库启动")
    func overwriteAndCorruptedRecovery() throws {
        let fixture = try makeFixture()
        defer { teardown(fixture) }
        let store = fixture.store

        store.trust(host: "srv", port: 22, challenge: challenge(blob: Data([1])))
        store.trust(host: "srv", port: 22, challenge: challenge(blob: Data([2])))
        let record = try #require(store.known(host: "srv", port: 22))
        #expect(record.blob == Data([2]))  // 覆盖而非追加
        #expect(store.hosts.count == 1)

        // 损坏数据库 → 备份 + 空库
        let corruptPath = fixture.dir.appendingPathComponent("corrupt.sqlite").path
        try Data("not-sqlite{{".utf8).write(to: URL(fileURLWithPath: corruptPath))
        let db3 = try AppDatabase.openDatabase(at: corruptPath)
        let store3 = KnownHostsStore(database: db3)
        #expect(store3.hosts.isEmpty)
    }

    // MARK: - 决策流程

    @Test("决策：已信任且匹配直接放行，不弹窗")
    func decideKnownMatchShortCircuits() async throws {
        let fixture = try makeFixture()
        defer { teardown(fixture) }
        fixture.store.trust(host: "srv", port: 22, challenge: challenge(blob: Data([5])))

        let ok = await fixture.appState.decideHostKey(host: "srv", port: 22, challenge: challenge(blob: Data([5])))
        #expect(ok)
        #expect(fixture.appState.activeSheet == nil)  // 未弹任何确认框
    }

    @Test("决策：首次连接弹窗确认后信任并持久化")
    func decideUnknownPromptsAndPersists() async throws {
        let fixture = try makeFixture()
        defer { teardown(fixture) }
        let appState = fixture.appState

        async let decided = appState.decideHostKey(host: "srv", port: 22, challenge: challenge(blob: Data([7])))

        let shown = await waitUntil { appState.activeSheet != nil }
        #expect(shown, "应弹出主机密钥确认框")
        guard case .hostKey(let model)? = appState.activeSheet else {
            Issue.record("弹窗类型应为 hostKey")
            return
        }
        #expect(!model.isKeyChange)      // 首次场景
        #expect(model.endpointText == "srv:22")

        model.resolve(true)
        let accepted = await decided
        #expect(accepted)

        // 决策结果已持久化
        let record = try #require(fixture.store.known(host: "srv", port: 22))
        #expect(record.blob == Data([7]))
        #expect(appState.activeSheet == nil)
    }

    @Test("决策：密钥变更弹警告窗，拒绝后不覆盖已信任记录")
    func decideMismatchWarnsAndRejectKeepsRecord() async throws {
        let fixture = try makeFixture()
        defer { teardown(fixture) }
        let appState = fixture.appState
        fixture.store.trust(host: "srv", port: 22, challenge: challenge(blob: Data([1])))

        async let decided = appState.decideHostKey(host: "srv", port: 22, challenge: challenge(blob: Data([2])))

        let shown = await waitUntil { appState.activeSheet != nil }
        #expect(shown)
        guard case .hostKey(let model)? = appState.activeSheet else {
            Issue.record("弹窗类型应为 hostKey")
            return
        }
        #expect(model.isKeyChange)      // 变更场景：对比展示旧指纹
        #expect(model.existing?.blob == Data([1]))

        model.resolve(false)
        #expect(await decided == false)

        // 记录保持原样
        let record = try #require(fixture.store.known(host: "srv", port: 22))
        #expect(record.blob == Data([1]))
    }

    @Test("决策：弹窗被关闭（ESC 等）视为拒绝")
    func decideDismissedSheetMeansReject() async throws {
        let fixture = try makeFixture()
        defer { teardown(fixture) }
        let appState = fixture.appState

        async let decided = appState.decideHostKey(host: "srv", port: 22, challenge: challenge(blob: Data([8])))
        let shown = await waitUntil { appState.activeSheet != nil }
        #expect(shown)

        appState.activeSheet = nil  // 模拟 ESC 关闭
        #expect(await decided == false)
        #expect(fixture.store.known(host: "srv", port: 22) == nil)  // 未信任
    }

    @Test("决策：并发挑战依次弹窗（队列不丢）")
    func decideConcurrentChallengesQueueUp() async throws {
        let fixture = try makeFixture()
        defer { teardown(fixture) }
        let appState = fixture.appState

        async let first = appState.decideHostKey(host: "srv", port: 22, challenge: challenge(blob: Data([10])))
        async let second = appState.decideHostKey(host: "srv", port: 22, challenge: challenge(blob: Data([11])))

        // 第一个弹窗
        let firstShown = await waitUntil { appState.activeSheet != nil }
        #expect(firstShown)
        guard case .hostKey(let model1)? = appState.activeSheet else {
            Issue.record("第一个弹窗应为 hostKey")
            return
        }
        model1.resolve(true)
        #expect(await first)

        // 第二个应自动弹出
        let secondShown = await waitUntil {
            if case .hostKey(let m)? = appState.activeSheet { return m.id != model1.id }
            return false
        }
        #expect(secondShown, "第二个挑战应继续弹窗")
        guard case .hostKey(let model2)? = appState.activeSheet else {
            Issue.record("第二个弹窗应为 hostKey")
            return
        }
        model2.resolve(true)
        #expect(await second)

        // 同一主机覆盖为最后信任的密钥
        let record = try #require(fixture.store.known(host: "srv", port: 22))
        #expect(record.blob == Data([11]))
    }
}
