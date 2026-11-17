import Testing
import AppKit
@testable import TermFlow

/// Phase 4：RDP 拖出独立窗口（移动语义）。
///
/// 覆盖：detachRDPSession（Tab 移除 + 登记 + isDetached 置位 + 活跃标签修正）、
/// closeDetachedRDPSession（断开 + 登记清理）、独立窗口不落快照（rdpDetached
/// 与 openTabs 分离——快照仍只看 openTabs）。UI 渲染面（WindowGroup/红绿灯
/// 融合/按钮）由真机验收覆盖。
@MainActor
@Suite(.serialized)  // 引擎线程与 freerdp 全局初始化：并发起多引擎会竞态
final class RDPNativePhase4Tests {

    private func makeIsolatedAppState() throws -> AppState {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("termflow-rdp-detach-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let db = try #require(try? AppDatabase.openDatabase(at: dir.appendingPathComponent("snap.sqlite").path))
        return AppState(store: SessionStore(database: db))
    }

    private func makeDetachableSession(appState: AppState) -> RDPNativeSession {
        var config = SessionConfig()
        config.host = "127.0.0.1"
        config.port = 1
        config.proto = .rdp
        let session = RDPNativeSession(config: config, username: "u", domain: nil,
                                       password: "p", fingerprint: nil,
                                       initialSize: CGSize(width: 640, height: 480))
        appState.openTabs.append(.rdp(session))
        appState.activeTabID = session.id
        return session
    }

    @Test("拖出：Tab 移除 + 独立窗口登记 + isDetached 置位（引擎不中断）")
    func detachMovesSessionToStandaloneRegistry() throws {
        let appState = try makeIsolatedAppState()
        let session = makeDetachableSession(appState: appState)
        #expect(appState.openTabs.contains { $0.id == session.id })

        appState.detachRDPSession(session)

        #expect(!appState.openTabs.contains { $0.id == session.id }, "移动语义：Tab 移除")
        #expect(appState.rdpDetachedSessions[session.id] != nil, "独立窗口登记表接管")
        #expect(session.isDetached, "onDisappear 兜底不关引擎（窗口接管）")
        #expect(!session.engine.closed, "引擎不因拖出而断开")
        #expect(appState.activeTabID == nil, "被拖出 Tab 为活跃 Tab → 修正为空态")
        session.close()
    }

    @Test("独立窗口关闭：引擎断开 + 登记清理")
    func closeStandaloneWindowDetachesAndClears() throws {
        let appState = try makeIsolatedAppState()
        let session = makeDetachableSession(appState: appState)
        appState.detachRDPSession(session)

        appState.closeDetachedRDPSession(session)

        #expect(session.engine.closed, "窗口关闭 → 引擎优雅断开")
        #expect(appState.rdpDetachedSessions[session.id] == nil, "登记表清理")
        #expect(!session.isDetached, "断开后清拖出标志——窗口 onDisappear 不得把死会话归还工作区")
        // 幂等：重复关闭安全
        appState.closeDetachedRDPSession(session)
        #expect(appState.rdpDetachedSessions.isEmpty)
    }

    @Test("拖出会话不落工作区快照（与 RDP Tab 同语义——远程会话不恢复）")
    func detachedSessionsNeverEnterSnapshotSource() throws {
        let appState = try makeIsolatedAppState()
        let session = makeDetachableSession(appState: appState)
        appState.detachRDPSession(session)
        // 快照源仍是 openTabs（WorkspaceService.save(tabs:)）——拖出后 RDP 会话
        // 不在 openTabs，自然不落快照；此处显式断言来源集合不含拖出会话
        #expect(!appState.openTabs.contains { tab in
            if case .rdp(let s) = tab { return s.id == session.id }
            return false
        })
        appState.closeDetachedRDPSession(session)
    }
}
