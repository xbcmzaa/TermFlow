import Testing
import Foundation
import Citadel
import Crypto
import NIO
import NIOFoundationCompat
import NIOSSH
@testable import XTerm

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
        let original = KeychainStore.touchIDEnabled
        KeychainStore.touchIDEnabled = false
        defer { KeychainStore.touchIDEnabled = original }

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
        session.attachOutputSink { bytes in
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

    @Test("统一填入调度：真实终端填入不带换行（回显不含独立回车行）")
    func fillSendsWithoutNewline() async throws {
        let original = KeychainStore.touchIDEnabled
        KeychainStore.touchIDEnabled = false
        defer { KeychainStore.touchIDEnabled = original }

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
        session.attachOutputSink { bytes in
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
        let original = KeychainStore.touchIDEnabled
        KeychainStore.touchIDEnabled = false
        defer { KeychainStore.touchIDEnabled = original }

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
        a.attachOutputSink { bytes in sinkA += String(decoding: bytes, as: UTF8.self) }
        b.attachOutputSink { bytes in sinkB += String(decoding: bytes, as: UTF8.self) }

        // 全量广播（源 = nil）：两台都收到
        appState.broadcast(Array("SOLO".utf8), excluding: nil)
        let bothSolo = await waitUntil { sinkA.contains("ECHO[SOLO]") && sinkB.contains("ECHO[SOLO]") }
        #expect(bothSolo, "全量广播应两台都收到，a: \(sinkA) b: \(sinkB)")

        // 排除源会话的广播：只有 b 收到（真实路径 = 在 a 中输入时 Coordinator 桥：
        // session.send(a) + broadcast(excluding: a)；此处直测 broadcast 的排除语义）
        let input = Array("XCLU".utf8)
        appState.broadcast(input, excluding: a.id)
        let gotExcl = await waitUntil { sinkB.contains("ECHO[XCLU]") }
        #expect(gotExcl, "广播应同步到 b，b 已收到: \(sinkB)")
        #expect(!sinkA.contains("ECHO[XCLU]"), "源会话 a 不应经广播收到 XCLU，a: \(sinkA)")

        // 分屏 pane 同样是广播目标（主会话已收过 XCLU 的排除验证如上；pane 通道由 broadcast 汇入）
        #expect(appState.splitTerminal(a) == true)
        let paneConnected = await waitUntil {
            a.panes.first?.phase == .connected
        }
        #expect(paneConnected, "分屏 pane 应独立连上")
        var sinkPane = ""
        a.panes.first?.attachOutputSink { bytes in sinkPane += String(decoding: bytes, as: UTF8.self) }
        appState.broadcast(Array("PANE".utf8), excluding: b.id)
        let paneGot = await waitUntil { sinkPane.contains("ECHO[PANE]") }
        #expect(paneGot, "广播应覆盖主会话与全部 pane（b 被排除不影响 a 的 pane），pane: \(sinkPane)")

        appState.close(appState.openTabs[0])
        appState.close(appState.openTabs[0])
        nonisolated(unsafe) let unsafeServer3 = server
        try? await unsafeServer3.close()
    }
}
