import Testing
import AppKit
@testable import TermFlow

/// v0.28.39：RDP 首次自适应 + 连接阶段 + 窗口宿主切换——会话/引擎层回归锁。
///
/// 覆盖：
/// - 延迟启动：`.preparing` 不发起连接；按宿主视图上报的实际尺寸启动并固定；
/// - 连接阶段只由真实事件推进（CONNECTING → 通道就绪 → PostConnect → 首帧），
///   且单调不回退；
/// - 失败原因映射（登录失败/TLS/网络/账户锁定）；
/// - 准备阶段取消（不产生 C 引擎/线程）；
/// - 独立窗口 ↔ 工作区：同一会话/引擎、按原位置插回、不重连。
@MainActor
@Suite(.serialized)   // freerdp 全局初始化与引擎线程：并发起多引擎会竞态
final class RDPConnectionFlowTests {

    private func makeConfig() -> SessionConfig {
        var config = SessionConfig()
        config.host = "127.0.0.1"
        config.port = 1
        config.proto = .rdp
        return config
    }

    private func makeDeferredSession(initialSize: CGSize = CGSize(width: 640, height: 480)) -> RDPNativeSession {
        RDPNativeSession(config: makeConfig(), username: "u", domain: nil,
                         password: "p", fingerprint: nil,
                         initialSize: initialSize, deferredStart: true)
    }

    private func makeIsolatedAppState() throws -> AppState {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("termflow-rdp-flow-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let db = try #require(try? AppDatabase.openDatabase(at: dir.appendingPathComponent("flow.sqlite").path))
        return AppState(store: SessionStore(database: db))
    }

    /// 等待 C 引擎真正销毁（RDP 线程 join 完成）——FreeRDP 全局初始化非并发安全，
    /// 本套件创建过 C 引擎的用例必须在结束前确认线程已退出，避免与后续套件竞态。
    private func awaitTornDown(_ engine: RDPNativeEngine, timeout: TimeInterval = 3) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !engine.debugIsTornDown, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        #expect(engine.debugIsTornDown, "引擎应在 \(timeout)s 内完成销毁（线程 join）")
    }

    // MARK: 首次自适应（延迟启动 + 实际尺寸）

    @Test("延迟启动：preparing 不连接；startIfNeeded 以实际尺寸启动且固定 initialRemoteSize")
    func deferredStartUsesReportedWorkspaceSize() async {
        let session = makeDeferredSession()
        // 建立即 preparing，未触碰 C 引擎（无连接、无线程）
        #expect(session.phase == .preparing)
        #expect(session.engine.phase == .preparing)
        #expect(!session.hasStartedEngine)
        #expect(session.engine.initialRemoteSize == nil)
        #expect(session.engine.connectLog.contains { $0.text.contains("等待工作区") })

        // 宿主视图测量到 1129.5×796 逻辑点 @2x → 2259×1592 backing 像素
        session.startIfNeeded(remoteSize: CGSize(width: 2259, height: 1592))

        #expect(session.hasStartedEngine)
        #expect(session.engine.started)
        #expect(session.engine.initialRemoteSize == CGSize(width: 2259, height: 1592),
                "首次连接必须使用实际工作区尺寸，而非主屏估算值")
        #expect(session.phase == .connecting, "start 后进入连接态")
        // 幂等：再次上报不同尺寸不得二次启动（后续变化走动态分辨率）
        session.startIfNeeded(remoteSize: CGSize(width: 1280, height: 720))
        #expect(session.engine.initialRemoteSize == CGSize(width: 2259, height: 1592))
        session.close()
        await awaitTornDown(session.engine)
    }

    @Test("startIfNeeded 忽略无效尺寸（未完成布局/占位 0 尺寸）")
    func deferredStartIgnoresInvalidSize() {
        let session = makeDeferredSession()
        session.startIfNeeded(remoteSize: .zero)
        session.startIfNeeded(remoteSize: CGSize(width: 40, height: 30))
        #expect(!session.hasStartedEngine, "bounds 未就绪时不得发起连接")
        #expect(session.phase == .preparing)
        session.close()
    }

    @Test("准备阶段关闭：不启动引擎，直接收敛为断开（无 C 线程可泄漏）")
    func closeBeforeStartConverges() {
        let session = makeDeferredSession()
        session.close()
        #expect(session.engine.closed)
        #expect(session.phase == .disconnected)
        #expect(!session.engine.started)
    }

    // MARK: 连接阶段（真实事件驱动）

    @Test("阶段推进：CONNECTING → 通道就绪 → PostConnect → 首帧（单调不回退）")
    func stageAdvancesOnlyOnRealEvents() async {
        let session = makeDeferredSession()
        let engine = session.engine!
        engine.start(initialSize: CGSize(width: 2259, height: 1592))
        #expect(engine.stage == .securing, "start = 进入安全连接阶段（C 线程 CONNECTING）")

        engine.handleState(0, lastError: 0)      // freerdp_connect 开始（重复事件不得回退/重复记录）
        #expect(engine.stage == .securing)

        engine.handleState(4, lastError: 0)      // 首个 ChannelConnected（真实事件）
        #expect(engine.stage == .desktop)

        engine.handleState(0, lastError: 0)      // 迟到事件：不得回退
        #expect(engine.stage == .desktop)

        engine.handleResize(2259, 1592)
        engine.handleState(1, lastError: 0)      // PostConnect
        #expect(engine.stage == .syncing)
        #expect(engine.phase == .connected)

        engine.handleFrameReady()     // 首帧到达
        #expect(engine.stage == .ready)

        // 阶段日志与阶段数一致（每阶段有真实事件记录，不伪造百分比）
        let titles = [RDPNativeEngine.Stage.preparing.title,
                      RDPNativeEngine.Stage.securing.title,
                      RDPNativeEngine.Stage.desktop.title,
                      RDPNativeEngine.Stage.syncing.title,
                      RDPNativeEngine.Stage.ready.title]
        #expect(titles.count == 5)
        #expect(engine.connectLog.contains { $0.text.contains("虚拟通道") })
        #expect(engine.connectLog.contains { $0.text.contains("远程桌面已创建") })
        #expect(engine.connectLog.contains { $0.text.contains("首帧") })
        engine.close()
        await awaitTornDown(engine)
    }

    @Test("连接失败：保留当前阶段，给出可读原因并记录失败日志")
    func failureKeepsStageAndReportsReason() async {
        let session = makeDeferredSession()
        let engine = session.engine!
        engine.start(initialSize: CGSize(width: 800, height: 600))
        engine.handleState(3, lastError: 0x00020014)   // ERRCONNECT_LOGON_FAILURE
        if case .failed(let message) = engine.phase {
            #expect(message.contains("登录失败"))
        } else {
            Issue.record("应进入 failed 态，实际 \(engine.phase)")
        }
        #expect(engine.stage == .securing, "失败发生在该阶段，不得虚标后续阶段完成")
        #expect(engine.connectLog.contains { $0.level == .failure })
        await awaitTornDown(engine)
    }

    @Test("错误码映射：网络/TLS/登录/账户锁定/DNS")
    func errorNameMapping() {
        #expect(RDPNativeEngine.errorName(0x00020006).contains("网络"))
        #expect(RDPNativeEngine.errorName(0x00020008).contains("TLS"))
        #expect(RDPNativeEngine.errorName(0x00020014).contains("登录失败"))
        #expect(RDPNativeEngine.errorName(0x00020018).contains("锁定"))
        #expect(RDPNativeEngine.errorName(0x00020005).contains("DNS"))
        #expect(RDPNativeEngine.errorName(0xDEADBEEF).contains("0x"))
    }

    // MARK: 独立窗口 ↔ 工作区

    @Test("独立窗口 → 工作区：同一会话/引擎，不重连，按原位置插回")
    func attachKeepsSameSessionAndEngine() throws {
        let appState = try makeIsolatedAppState()
        let session = makeDeferredSession()
        appState.openTabs.append(.rdp(session))
        appState.activeTabID = session.id
        let engine = session.engine!

        appState.detachRDPSession(session)
        #expect(session.isDetached)
        #expect(session.detachedTabIndex == 0)
        #expect(appState.rdpDetachedSessions[session.id] != nil)

        appState.attachRDPSessionToWorkspace(session)

        #expect(!session.isDetached)
        #expect(appState.rdpDetachedSessions[session.id] == nil)
        #expect(appState.openTabs.count == 1)
        #expect(appState.activeTabID == session.id)
        if case .rdp(let restored) = appState.openTabs[0] {
            #expect(restored === session, "必须是同一会话对象（不重连/不重建引擎）")
        } else {
            Issue.record("插回的标签类型应为 .rdp")
        }
        #expect(session.engine === engine, "引擎实例不得替换")
        #expect(!engine.closed, "窗口切换不得断开连接")
        session.close()
    }

    @Test("返回工作区时收起独立窗口（同一会话只允许一个视图宿主）")
    func attachClosesDetachedWindow() throws {
        let appState = try makeIsolatedAppState()
        let session = makeDeferredSession()
        appState.openTabs.append(.rdp(session))
        appState.detachRDPSession(session)
        var closeCalls = 0
        appState.registerDetachedWindow(sessionID: session.id) { closeCalls += 1 }

        appState.attachRDPSessionToWorkspace(session)

        #expect(closeCalls == 1, "窗口未收起会与工作区视图争抢帧通道")
        session.close()
    }

    @Test("失败后重试：同配置标签原位替换为新会话（修复重试无反应）")
    func retryReplacesFailedTabInPlace() throws {
        let appState = try makeIsolatedAppState()
        let config = makeConfig()
        #expect(RDPNativeBridge.openNativeTab(appState: appState, config: config,
                                              username: "u", domain: nil, password: "p",
                                              fingerprint: nil) == nil)
        #expect(appState.openTabs.count == 1)
        guard case .rdp(let first) = appState.openTabs[0] else {
            Issue.record("首个标签应为 .rdp"); return
        }
        #expect(first.phase == .preparing, "openNativeTab 走延迟启动（等实际布局尺寸）")

        // 模拟失败（登录失败）
        first.engine.handleState(3, lastError: 0x00020014)
        #expect(first.isTerminalState)

        // 重试：同配置再次打开 → 位置不变、会话对象更新、旧会话关闭
        #expect(RDPNativeBridge.openNativeTab(appState: appState, config: config,
                                              username: "u", domain: nil, password: "p",
                                              fingerprint: nil) == nil)
        #expect(appState.openTabs.count == 1, "重试应原位替换而非叠加标签")
        guard case .rdp(let second) = appState.openTabs[0] else {
            Issue.record("替换后应为 .rdp"); return
        }
        #expect(second !== first)
        #expect(first.engine.closed)
        second.close()
    }

    @Test("连接中的同配置标签再次打开：仅聚焦，不新建/不重启")
    func openExistingConnectingTabFocuses() throws {
        let appState = try makeIsolatedAppState()
        let session = makeDeferredSession()
        appState.openTabs.append(.rdp(session))
        appState.activeTabID = nil

        #expect(RDPNativeBridge.openNativeTab(appState: appState, config: session.config,
                                              username: "u", domain: nil, password: "p",
                                              fingerprint: nil) == nil)
        #expect(appState.openTabs.count == 1)
        #expect(appState.activeTabID == session.id)
        #expect(!session.engine.closed)
        session.close()
    }
}