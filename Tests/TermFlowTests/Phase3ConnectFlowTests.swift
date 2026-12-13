import Testing
import Foundation
import Citadel
import Crypto
import NIO
import NIOFoundationCompat
import NIOSSH
@testable import TermFlow

/// Phase 3（v0.10.0）：工作台接线层的端到端验证
/// AppState.connectFlow（含恢复/分屏/关闭编排）× MockSSHServer 真实 SSH 通道——
/// 与 SSHIntegrationTests（服务层直测）互补，这里验证的是"工作台会用的编排路径"。
@MainActor
struct Phase3ConnectFlowTests {

    // MARK: - Mock 服务端（同 SSHIntegrationTests：banner + 回显）

    private struct MockShell: ShellDelegate {
        func startShell(
            inbound: AsyncStream<ShellClientEvent>,
            outbound: ShellOutboundWriter,
            context: SSHShellContext
        ) async throws {
            outbound.write("MOCK-SHELL-READY\r\n")
            for await event in inbound {
                if case .stdin(let buffer) = event {
                    let text = String(buffer: buffer)
                    outbound.write("ECHO[\(text)]")
                }
            }
        }
    }

    private func startServer(username: String, password: String) async throws -> (SSHServer, Int) {
        let hostKey = Curve25519.Signing.PrivateKey()
        let port = 33500 + Int.random(in: 0...1500)   // 独立端口段，避开其他套件
        let server = try await SSHServer.host(
            host: "127.0.0.1",
            port: port,
            hostKeys: [NIOSSHPrivateKey(ed25519Key: hostKey)],
            authenticationDelegate: MockAuth(username: username, password: password)
        )
        server.enableShell(withDelegate: MockShell())
        return (server, port)
    }

    // MARK: - 夹具（隔离临时库；WorkspaceService 快照库同步隔离）

    private struct Fixture {
        let dir: URL
        let store: SessionStore
        let knownHosts: KnownHostsStore
    }

    private func makeFixture() throws -> Fixture {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("xt-phase3-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let db = try AppDatabase.openDatabase(at: dir.appendingPathComponent("test.sqlite").path)
        WorkspaceService.overrideDatabase = db
        return Fixture(
            dir: dir,
            store: SessionStore(database: db),
            knownHosts: KnownHostsStore(database: db)
        )
    }

    private func teardown(_ fixture: Fixture) {
        WorkspaceService.overrideDatabase = nil
        try? FileManager.default.removeItem(at: fixture.dir)
    }

    private func waitUntil(
        timeout: TimeInterval = 10,
        _ condition: @MainActor () -> Bool
    ) async -> Bool {
        let start = Date()
        while Date().timeIntervalSince(start) < timeout {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(30))
        }
        return condition()
    }

    /// 等待连接完成，期间自动信任 TOFU 主机密钥弹窗（测试环境无 UI；
    /// 走真实决策链：knownHosts.trust + 队列推进，与用户点“信任并连接”等价）
    private func awaitConnected(_ appState: AppState, session: TerminalSession) async -> Bool {
        await waitUntil(timeout: 15) {
            if case .hostKey(let model)? = appState.activeSheet {
                model.resolve(true)
            }
            return session.phase == .connected
        }
    }

    // MARK: - 连接流端到端：安装标签 → 输出回环 → 分屏 → 关闭

    @Test("连接流端到端：标签安装、输出回环、分屏、关闭清理")
    func connectFlowInstallsLiveTerminalAndSplit() async throws {
        let fixture = try makeFixture()
        defer { teardown(fixture) }
        let (server, port) = try await startServer(username: "u", password: "pw")

        let appState = AppState(store: fixture.store, knownHosts: fixture.knownHosts)
        var config = SessionConfig()
        config.name = "Phase3直连机"
        config.host = "127.0.0.1"
        config.port = port
        config.username = "u"
        config.auth = .password
        fixture.store.upsert(config)

        // 连接流（面板点击路径；凭据 override 注入）
        await appState.connectFlow(config, intent: .terminal, overridePassword: "pw")

        guard case .terminal(let session)? = appState.openTabs.first else {
            Issue.record("连接流应安装终端标签")
            nonisolated(unsafe) let s = server
            try? await s.close()
            return
        }
        #expect(appState.activeTabID == session.id, "新标签应自动激活")

        let connected = await awaitConnected(appState, session: session)
        #expect(connected, "应连上 mock 服务器（含 TOFU 信任），实际: \(session.phase)")

        // 输出回环（banner；sink 挂载晚于连接时应经 backlog 一次性 flush）
        var collected = ""
        session.attachOutputSink(token: UUID()) { bytes in
            collected += String(decoding: bytes, as: UTF8.self)
        }
        let gotBanner = await waitUntil { collected.contains("MOCK-SHELL-READY") }
        #expect(gotBanner, "backlog 应 flush 出 banner，已收集: \(collected)")

        // 发送交互（sendToActiveTerminal = 片段"执行"路径：带换行）
        _ = appState.sendToActiveTerminal("hi")
        let gotEcho = await waitUntil { collected.contains("ECHO[hi") }
        #expect(gotEcho, "应可交互回显，已收集: \(collected)")

        // 分屏（二级标签"+"路径）：新 pane 同配置新连接
        #expect(appState.splitTerminal(session) == true, "已连接会话应可分屏")
        guard let pane = session.panes.first else {
            Issue.record("分屏应产生 pane")
            appState.close(appState.openTabs[0])
            nonisolated(unsafe) let s = server
            try? await s.close()
            return
        }
        let paneConnected = await waitUntil { pane.phase == .connected }
        #expect(paneConnected, "分屏 pane 应独立连上，实际: \(pane.phase)")
        // 二次分屏继续可用（上限 3 在 UI 层禁用）
        #expect(appState.splitTerminal(session) == true)
        #expect(session.panes.count == 2)

        // 关闭单个 pane（逐个关，验证移除）
        appState.closePane(of: session, paneID: pane.id)
        #expect(session.panes.count == 1, "关闭一个 pane 应剩一个")
        if let second = session.panes.first {
            appState.closePane(of: session, paneID: second.id)
            #expect(session.panes.isEmpty, "全部 pane 关闭后应清空")
        }

        // 关闭整个标签：断开 + 移除
        appState.close(appState.openTabs[0])
        #expect(appState.openTabs.isEmpty)
        #expect(session.phase == .closed, "关闭标签应断开会话")

        nonisolated(unsafe) let unsafeServer = server
        try? await unsafeServer.close()
    }

    @Test("连接流端到端：身份（钥匙串凭据）直接完成密码认证，不再二次索要密码")
    func connectFlowAuthenticatesWithIdentityCredential() async throws {
        let fixture = try makeFixture()
        defer { teardown(fixture) }
        let (server, port) = try await startServer(username: "u", password: "identity-pw")
        let vault = makeIsolatedSecretVault()
        defer { vault.deleteMasterKeyForTesting() }

        let appState = AppState(store: fixture.store, knownHosts: fixture.knownHosts,
                                secretVault: vault)
        // 走身份编辑器的「直接输入密码」路径：后台自动建专属凭据
        let credentialID = try #require(try appState.keychain.upsertIdentityPasswordCredential(
            identityName: "阶段三身份", username: "u", existingCredentialID: nil,
            password: "identity-pw"))
        var identity = OpsIdentity(name: "阶段三身份", username: "u", authType: .password)
        identity.credentialID = credentialID
        _ = try appState.keychain.saveIdentity(identity)

        var config = SessionConfig()
        config.name = "身份直连机"
        config.host = "127.0.0.1"
        config.port = port
        config.username = "u"
        config.identityID = identity.id
        fixture.store.upsert(config)

        await appState.connectFlow(config, intent: .terminal, overridePassword: nil)

        if case .credentials? = appState.activeSheet {
            Issue.record("已选身份时不应再弹会话密码框")
        }
        guard case .terminal(let session)? = appState.openTabs.first else {
            Issue.record("身份会话应安装终端标签")
            nonisolated(unsafe) let s = server
            try? await s.close()
            return
        }
        let connected = await awaitConnected(appState, session: session)
        #expect(connected, "身份凭据应完成认证并连上 mock 服务器，实际: \(session.phase)")

        appState.close(appState.openTabs[0])
        nonisolated(unsafe) let unsafeServer = server
        try? await unsafeServer.close()
    }

    @Test("统一填入调度：真实终端填入不带换行（回显不含独立回车行）")
    func fillSendsWithoutNewline() async throws {
        let fixture = try makeFixture()
        defer { teardown(fixture) }
        let (server, port) = try await startServer(username: "u", password: "pw")

        let appState = AppState(store: fixture.store, knownHosts: fixture.knownHosts)
        var config = SessionConfig()
        config.name = "填入目标机"
        config.host = "127.0.0.1"
        config.port = port
        config.username = "u"
        config.auth = .password
        fixture.store.upsert(config)

        await appState.connectFlow(config, intent: .terminal, overridePassword: "pw")
        guard case .terminal(let session)? = appState.openTabs.first else {
            Issue.record("连接流应安装终端标签")
            nonisolated(unsafe) let s = server
            try? await s.close()
            return
        }
        let connected2 = await awaitConnected(appState, session: session)
        #expect(connected2, "填入测试机应先连上，实际: \(session.phase)")

        var collected = ""
        session.attachOutputSink(token: UUID()) { bytes in
            collected += String(decoding: bytes, as: UTF8.self)
        }

        // 模拟工作台 fill 路径：send(内容) 不带换行（MainWorkspaceView.fillActiveTerminal 同款）
        session.send(Array("echo fill-only".utf8))
        let gotEcho = await waitUntil { collected.contains("ECHO[echo fill-only]") }
        #expect(gotEcho, "填入内容应原样到达远端（无换行），已收集: \(collected)")
        // 紧跟其后的字节不应有换行——若带了 \n，回显会立即闭合并出现多余 ECHO 段
        #expect(!collected.contains("ECHO[\n]"), "填入路径不得夹带换行")

        appState.close(appState.openTabs[0])
        nonisolated(unsafe) let unsafeServer2 = server
        try? await unsafeServer2.close()
    }

    // MARK: - 广播输入（v0.11.0：二级标签栏开关 → appState.broadcast 编排）

    @Test("广播输入：排除源会话，同步发送到其他已连接终端（含分屏 pane）")
    func broadcastSendsToAllConnectedTerminals() async throws {
        let fixture = try makeFixture()
        defer { teardown(fixture) }
        let (server, port) = try await startServer(username: "u", password: "pw")

        let appState = AppState(store: fixture.store, knownHosts: fixture.knownHosts)
        var configA = SessionConfig()
        configA.name = "广播源"
        configA.host = "127.0.0.1"; configA.port = port; configA.username = "u"; configA.auth = .password
        var configB = SessionConfig()
        configB.name = "广播目标"
        configB.host = "127.0.0.1"; configB.port = port; configB.username = "u"; configB.auth = .password
        fixture.store.upsert(configA)
        fixture.store.upsert(configB)

        await appState.connectFlow(configA, intent: .terminal, overridePassword: "pw")
        await appState.connectFlow(configB, intent: .terminal, overridePassword: "pw")

        guard case .terminal(let a)? = appState.openTabs.first,
              case .terminal(let b)? = appState.openTabs.last,
              a.id != b.id else {
            Issue.record("两个配置应各开一个终端标签")
            nonisolated(unsafe) let s = server
            try? await s.close()
            return
        }
        let aConnected = await awaitConnected(appState, session: a)
        let bConnected = await awaitConnected(appState, session: b)
        #expect(aConnected && bConnected, "两台都应连上（含 TOFU 信任）")

        var sinkA = "", sinkB = ""
        a.attachOutputSink(token: UUID()) { bytes in sinkA += String(decoding: bytes, as: UTF8.self) }
        b.attachOutputSink(token: UUID()) { bytes in sinkB += String(decoding: bytes, as: UTF8.self) }

        // TF-CODE-QUALITY Phase 1：广播按 Workspace 隔离（Workspace 占用的 Shell 才可作目标）
        let (wsID, broadcast) = appState.registerTestWorkspace(shells: [a, b])
        broadcast.isEnabled = true
        #expect(broadcast.targetCount == 2, "默认选中两台已连接 Shell")

        // 全量广播（源 = nil）：两台都收到
        let soloDelivered = broadcast.dispatch(Array("SOLO".utf8), excluding: nil)
        #expect(soloDelivered == 2, "两个目标都应投递成功")
        let bothSolo = await waitUntil { sinkA.contains("ECHO[SOLO]") && sinkB.contains("ECHO[SOLO]") }
        #expect(bothSolo, "全量广播应两台都收到，a: \(sinkA) b: \(sinkB)")

        // 排除源会话的广播：只有 b 收到（真实路径 = 在 a 中输入时 Coordinator 桥：
        // session.send(a) + broadcastInput(from: a)；此处直测广播入口的排除语义）
        let input = Array("XCLU".utf8)
        let excludedDelivered = appState.broadcastInput(input, from: a.id)
        #expect(excludedDelivered == 1)
        let gotExcl = await waitUntil { sinkB.contains("ECHO[XCLU]") }
        #expect(gotExcl, "广播应同步到 b，b 已收到: \(sinkB)")
        #expect(!sinkA.contains("ECHO[XCLU]"), "源会话 a 不应经广播收到 XCLU，a: \(sinkA)")

        // 分屏 pane：新 Shell 不自动加入目标；未加入时收不到广播
        #expect(appState.splitTerminal(a) == true)
        let paneConnected = await waitUntil {
            a.panes.first?.phase == .connected
        }
        #expect(paneConnected, "分屏 pane 应独立连上")
        guard let pane = a.panes.first else {
            Issue.record("应有一个分屏 pane")
            return
        }
        // pane 进入画布语义：占用进本 Workspace（真实路径 = adding/assign 时 acquire）
        appState.shellRegistry.sync(from: appState.terminalSessions)
        appState.shellRegistry.acquire(pane.id, by: wsID)
        #expect(!broadcast.isTarget(pane.id), "新建 Shell 不自动加入广播")
        #expect(broadcast.targetCount == 2, "目标集合不受新建 Shell 影响")

        var sinkPane = ""
        pane.attachOutputSink(token: UUID()) { bytes in sinkPane += String(decoding: bytes, as: UTF8.self) }
        appState.broadcastInput(Array("NOPANE".utf8), from: b.id)
        let mainGotNoPane = await waitUntil { sinkA.contains("ECHO[NOPANE]") }
        #expect(mainGotNoPane, "主会话在目标里，应收到")
        try? await Task.sleep(for: .milliseconds(300))
        #expect(!sinkPane.contains("ECHO[NOPANE]"), "未加入目标的 Shell 不得收到广播，pane: \(sinkPane)")

        // 显式把 pane 加入目标后：pane 与主会话都收到，且各只一次（来源 b 被排除）
        broadcast.setTarget(pane.id, isOn: true)
        #expect(broadcast.targetCount == 3)
        let paneDelivered = appState.broadcastInput(Array("PANE".utf8), from: b.id)
        #expect(paneDelivered == 2, "a 与 pane 两个目标")
        let paneGot = await waitUntil { sinkPane.contains("ECHO[PANE]") }
        #expect(paneGot, "加入目标后 pane 应收到，pane: \(sinkPane)")
        #expect(countOccurrences(of: "ECHO[PANE]", in: sinkPane) == 1, "同一事件不得向同一 Shell 重复分发")
        #expect(!sinkB.contains("ECHO[PANE]"), "未选中的 b 不得收到，b: \(sinkB)")

        appState.close(appState.openTabs[0])
        appState.close(appState.openTabs[0])
        nonisolated(unsafe) let unsafeServer3 = server
        try? await unsafeServer3.close()
    }

    private func countOccurrences(of needle: String, in haystack: String) -> Int {
        guard !needle.isEmpty else { return 0 }
        return haystack.components(separatedBy: needle).count - 1
    }

    // MARK: - Workspace 多 Session（TF-WORKSPACE-MULTISESSION M07/M19）

    @Test("多 Session 工作区：关闭一个 Session，其他 Session 的 Shell、占用与广播不受影响")
    func closingOneSessionKeepsOthersWorking() async throws {
        let fixture = try makeFixture()
        defer { teardown(fixture) }
        let (server, port) = try await startServer(username: "u", password: "pw")

        let appState = AppState(store: fixture.store, knownHosts: fixture.knownHosts)
        var configA = SessionConfig()
        configA.name = "将被关闭"
        configA.host = "127.0.0.1"; configA.port = port; configA.username = "u"; configA.auth = .password
        var configB = SessionConfig()
        configB.name = "保持运行"
        configB.host = "127.0.0.1"; configB.port = port; configB.username = "u"; configB.auth = .password
        fixture.store.upsert(configA)
        fixture.store.upsert(configB)

        await appState.connectFlow(configA, intent: .terminal, overridePassword: "pw")
        await appState.connectFlow(configB, intent: .terminal, overridePassword: "pw")
        guard case .terminal(let a)? = appState.openTabs.first,
              case .terminal(let b)? = appState.openTabs.last, a.id != b.id else {
            Issue.record("两个配置应各开一个终端标签")
            nonisolated(unsafe) let s = server
            try? await s.close()
            return
        }
        let aConnected = await awaitConnected(appState, session: a)
        let bConnected = await awaitConnected(appState, session: b)
        #expect(aConnected && bConnected)

        // Registry：两个 Session 的 Shell 均入索引；两个 Shell 都进同一 Workspace（画布多 Session 语义）
        #expect(appState.shellRegistry.count == 2)
        let (workspace, broadcast) = appState.registerTestWorkspace(shells: [a, b])

        // 广播：默认种子含 a、b（Workspace 占用的已连接 Shell）
        broadcast.isEnabled = true
        #expect(broadcast.targetCount == 2)
        var sinkB = ""
        b.attachOutputSink(token: UUID()) { bytes in sinkB += String(decoding: bytes, as: UTF8.self) }

        // 关闭 a 的标签（真实 close 路径）
        appState.closeTab(id: a.id)
        #expect(appState.openTabs.count == 1)

        // Registry：a 的索引消失，b 的索引与占用保留
        #expect(appState.shellRegistry.shell(a.id) == nil)
        #expect(appState.shellRegistry.shell(b.id) === b)
        #expect(appState.shellRegistry.workspaceID(occupying: b.id) == workspace)
        #expect(appState.shellRegistry.count == 1)

        // 广播目标：a 被裁掉，b 保留，仍能收到输入
        #expect(broadcast.isEnabled, "还有有效目标，广播不自动退出")
        #expect(broadcast.isTarget(b.id))
        #expect(!broadcast.isTarget(a.id))
        let delivered = broadcast.dispatch(Array("AFTER-CLOSE".utf8), excluding: nil)
        #expect(delivered == 1)
        let gotAfterClose = await waitUntil { sinkB.contains("ECHO[AFTER-CLOSE]") }
        #expect(gotAfterClose, "关闭一个 Session 后 b 应继续接收广播，b: \(sinkB)")

        appState.closeTab(id: b.id)
        nonisolated(unsafe) let unsafeServer = server
        try? await unsafeServer.close()
    }
}
