import Foundation
import Testing
@testable import TermFlow

// MARK: - Phase 7-3 / D-4、D-5：资源生命周期
//
// D-4：TransferManager 的所有者是 AppState（应用级），退出时停机、关窗不停机；
// D-5：窗口只持引用，会话在有引用/有标签/有未结束任务时保留，否则释放。

@Suite("文件会话生命周期（D-4 / D-5）", .serialized)
@MainActor
struct FileSessionOwnershipTests {

    private func makeAppState() throws -> AppState {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tf-own-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let db = try AppDatabase.openDatabase(at: dir.appendingPathComponent("own.sqlite").path)
        return AppState(store: SessionStore(database: db))
    }

    private func isTerminal(_ state: TransferJob.State) -> Bool {
        state == .done || state == .cancelled || state == .interrupted || state.isFailed
    }

    @Test func 引用归零且无任务时释放会话() async throws {
        let h = try await TransferHarness.make()
        defer { Task { await h.shutdown() } }
        let app = try makeAppState()
        let configID = h.session.config.id
        app.attachFileSessionForTesting(h.session, for: configID)

        app.retainFileWindow(configID)
        app.releaseFileWindow(configID)

        #expect(app.sidebarFiles(for: configID) == nil, "没有引用、没有任务时应释放会话")
        #expect(h.session.phase == .closed, "释放时应断开连接")
    }

    @Test func 有未结束任务时保留会话() async throws {
        let h = try await TransferHarness.make(readDelay: .milliseconds(80))
        defer { Task { await h.shutdown() } }
        let app = try makeAppState()
        let configID = h.session.config.id
        app.attachFileSessionForTesting(h.session, for: configID)

        let local = h.localRoot.appendingPathComponent("keep.bin")
        try TransferFixtures.write(TransferFixtures.payload(bytes: 512 * 1024), to: local)
        let ids = await TransferManager.shared.enqueueUpload(local: local,
                                                             to: h.remoteRoot.path,
                                                             session: h.session)
        let id = try #require(ids.first)

        app.retainFileWindow(configID)
        app.releaseFileWindow(configID)      // 关窗，但任务还在跑

        #expect(app.sidebarFiles(for: configID) != nil,
                "关窗不得中断用户明确要求继续的后台任务")
        #expect(h.session.phase != .closed)

        // 任务结束后再判断，才允许释放
        _ = await TransferWait.state(TransferManager.shared, id, timeout: 60, is: isTerminal)
        app.pruneIdleFileSessions()
        #expect(app.sidebarFiles(for: configID) == nil, "任务结束后无主会话必须释放")
    }

    @Test func 有活跃标签时不释放会话() async throws {
        let h = try await TransferHarness.make()
        defer { Task { await h.shutdown() } }
        let app = try makeAppState()
        let configID = h.session.config.id
        app.attachFileSessionForTesting(h.session, for: configID)
        app.openTabs = [.files(h.session)]

        app.releaseFileSessionIfIdle(configID)
        #expect(app.sidebarFiles(for: configID) != nil, "标签还在用这个会话，不能释放")
    }

    @Test func 多窗口引用计数() async throws {
        let h = try await TransferHarness.make()
        defer { Task { await h.shutdown() } }
        let app = try makeAppState()
        let configID = h.session.config.id
        app.attachFileSessionForTesting(h.session, for: configID)

        app.retainFileWindow(configID)
        app.retainFileWindow(configID)
        app.releaseFileWindow(configID)
        #expect(app.sidebarFiles(for: configID) != nil, "还有一个窗口在用，不能释放")

        app.releaseFileWindow(configID)
        #expect(app.sidebarFiles(for: configID) == nil)
    }

    @Test func 关窗不调用传输管理器停机() async throws {
        let h = try await TransferHarness.make()
        defer { Task { await h.shutdown() } }
        let app = try makeAppState()
        let configID = h.session.config.id
        app.attachFileSessionForTesting(h.session, for: configID)

        app.retainFileWindow(configID)
        app.releaseFileWindow(configID)
        // shutdown() 之后管理器不再接收任务；关一个窗口绝不能触发它
        #expect(TransferManager.shared.acceptsNewJobs, "关窗不能让共享的传输管理器停机")
    }
}
