import Testing
import Foundation
import AppKit
import SwiftUI
import SwiftTerm
@testable import TermFlow

/// 方案 A：Terminal Surface 生命周期与输出订阅回归测试
/// - A2：同一会话多 token 订阅（多窗口）互不覆盖、按序分发、精确摘除
/// - A3：Registry 复用、LRU 上限、purge/prune 释放
/// - A1：真实 SwiftUI 挂载/拆卸路径下切走再切回复用同一 NSView（VT 网格/滚动历史保留）
@Suite(.serialized)
@MainActor
struct TerminalSurfaceLifecycleTests {

    private static var windowKeepAlive: [NSWindow] = []
    private static var tempDirs: [URL] = []

    private func makeSession(name: String = "surface-test") -> TerminalSession {
        var config = SessionConfig()
        config.name = name
        config.host = "127.0.0.1"
        config.port = 1
        config.auth = .password
        return TerminalSession(config: config, credentials: .password("x"), hostKeyDecider: { _ in true })
    }

    private func makeView(session: TerminalSession) -> TermFlowTerminalView {
        var options = TerminalOptions.default
        options.cols = max(1, session.columns)
        options.rows = max(1, session.rows)
        return TermFlowTerminalView(
            frame: NSRect(x: 0, y: 0, width: 640, height: 400),
            font: .monospacedSystemFont(ofSize: 12, weight: .regular),
            options: options
        )
    }

    private func makeAppState() -> AppState {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("xt-surface-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        Self.tempDirs.append(dir)
        let db = try! AppDatabase.openDatabase(at: dir.appendingPathComponent("test.sqlite").path)
        return AppState(store: SessionStore(database: db), knownHosts: KnownHostsStore(database: db))
    }

    private func pumpRunLoop(_ seconds: TimeInterval = 0.25) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    // MARK: - A2：Token 订阅表

    @Test("token 订阅：多订阅按序分发，单个 token 摘除不影响其他订阅")
    func tokenSubscriptionsFanOut() {
        let session = makeSession()
        var a = "", b = ""
        let tokenA = UUID(), tokenB = UUID()
        session.attachOutputSink(token: tokenA) { a += String(decoding: $0, as: UTF8.self) }
        session.attachOutputSink(token: tokenB) { b += String(decoding: $0, as: UTF8.self) }
        #expect(session.debugOutputSubscriptionCount == 2)

        session.debugEmitOutput(Array("hello".utf8))
        session.debugEmitOutput(Array(" world".utf8))
        #expect(a == "hello world", "订阅 A 应按序收到全部字节，实际: \(a)")
        #expect(b == "hello world", "订阅 B 应按序收到全部字节，实际: \(b)")

        session.detachOutputSink(token: tokenA)
        #expect(session.debugOutputSubscriptionCount == 1)
        session.debugEmitOutput(Array("!".utf8))
        #expect(a == "hello world", "已摘除的订阅不得继续收到输出，实际: \(a)")
        #expect(b == "hello world!", "其他订阅应继续收到输出，实际: \(b)")

        session.detachAllOutputSinks()
        #expect(session.debugOutputSubscriptionCount == 0)
    }

    @Test("同一 token 重复 attach：沿用订阅槽只更新闭包，不重复投递")
    func sameTokenReattachReplacesClosure() {
        let session = makeSession()
        var first = "", second = ""
        let token = UUID()
        session.attachOutputSink(token: token) { first += String(decoding: $0, as: UTF8.self) }
        session.debugEmitOutput(Array("one".utf8))
        session.attachOutputSink(token: token) { second += String(decoding: $0, as: UTF8.self) }
        #expect(session.debugOutputSubscriptionCount == 1, "同一 token 不应新增订阅槽")
        session.debugEmitOutput(Array("two".utf8))
        #expect(first == "one", "旧闭包不应再收到后续输出，实际: \(first)")
        #expect(second == "two", "新闭包不应重收历史输出，实际: \(second)")
    }

    @Test("无订阅者时输出进入 backlog，首个订阅者挂载时一次性 flush")
    func backlogFlushesToFirstSubscriber() {
        let session = makeSession()
        session.debugEmitOutput(Array("EARLY".utf8))
        session.debugEmitOutput(Array("-BANNER".utf8))
        var collected = ""
        session.attachOutputSink(token: UUID()) { collected += String(decoding: $0, as: UTF8.self) }
        #expect(collected == "EARLY-BANNER", "backlog 应按序 flush，实际: \(collected)")
    }

    // MARK: - A3：Registry

    @Test("Registry：detached Surface 被同会话复用（同一 NSView + 同一 token）")
    func registryReusesDetachedSurface() {
        let registry = TerminalSurfaceRegistry.shared
        registry.purgeAll()
        let session = makeSession()
        defer { registry.purgeAll() }

        let first = registry.acquire(session: session) { makeView(session: session) }
        #expect(!first.reused)
        registry.markDetached(token: first.token)
        #expect(registry.detachedSurfaceCount(for: session.id) == 1)

        let second = registry.acquire(session: session) { makeView(session: session) }
        #expect(second.reused, "detached Surface 应被复用")
        #expect(second.view === first.view, "复用必须返回同一 NSView（VT 网格随 NSView 存续）")
        #expect(second.token == first.token, "复用应沿用原 Surface token")
        #expect(registry.surfaceCount(for: session.id) == 1, "复用不得新增登记")
    }

    @Test("Registry：不同会话不互相复用；同会话两个已挂载 Surface 各自独立")
    func registryIsolatesSessionsAndWindows() {
        let registry = TerminalSurfaceRegistry.shared
        registry.purgeAll()
        let sessionA = makeSession(name: "A")
        let sessionB = makeSession(name: "B")
        defer { registry.purgeAll() }

        let a = registry.acquire(session: sessionA) { makeView(session: sessionA) }
        let b = registry.acquire(session: sessionB) { makeView(session: sessionB) }
        #expect(!b.reused && b.view !== a.view, "不同会话不得复用同一 Surface")

        // 同一会话的第二个窗口（第一个仍挂载）必须新建，不能抢占
        let secondWindow = registry.acquire(session: sessionA) { makeView(session: sessionA) }
        #expect(!secondWindow.reused, "已挂载 Surface 不得被其他窗口抢占")
        #expect(secondWindow.view !== a.view)
        #expect(registry.surfaceCount(for: sessionA.id) == 2)
    }

    @Test("Registry：多 token 订阅互不影响——一个 Surface 拆卸/摘除不影响另一个继续收流")
    func multipleWindowSubscriptionsAreIndependent() {
        let registry = TerminalSurfaceRegistry.shared
        registry.purgeAll()
        let session = makeSession()
        defer { registry.purgeAll() }

        let windowA = registry.acquire(session: session) { makeView(session: session) }
        let windowB = registry.acquire(session: session) { makeView(session: session) }
        var a = "", b = ""
        session.attachOutputSink(token: windowA.token) { a += String(decoding: $0, as: UTF8.self) }
        session.attachOutputSink(token: windowB.token) { b += String(decoding: $0, as: UTF8.self) }

        // 窗口 A 切到 RDP：Surface 拆卸但订阅保留（保活屏幕），窗口 B 继续收流
        registry.markDetached(token: windowA.token)
        session.debugEmitOutput(Array("WHILE-A-HIDDEN".utf8))
        #expect(a == "WHILE-A-HIDDEN", "隐藏窗口的 Surface 应继续保活屏幕，实际: \(a)")
        #expect(b == "WHILE-A-HIDDEN", "窗口 B 不应因 A 切换而停流，实际: \(b)")

        // 窗口 A 切回：复用同一 Surface，重挂闭包不产生第二条订阅
        let reacquired = registry.acquire(session: session) { makeView(session: session) }
        #expect(reacquired.view === windowA.view)
        session.attachOutputSink(token: reacquired.token) { a += String(decoding: $0, as: UTF8.self) }
        #expect(session.debugOutputSubscriptionCount == 2)
        session.debugEmitOutput(Array("|BACK".utf8))
        #expect(a == "WHILE-A-HIDDEN|BACK")
        #expect(b == "WHILE-A-HIDDEN|BACK")
    }

    @Test("Registry：每会话最多保留 2 块 detached Surface，超出按 LRU 淘汰并摘除对应 token")
    func registryEvictsLRUAndDetachesToken() {
        let registry = TerminalSurfaceRegistry.shared
        registry.purgeAll()
        let session = makeSession()
        defer { registry.purgeAll() }

        // 同时挂载 3 块（模拟三窗口），再依次拆卸 → detached 池超限触发 LRU
        var tokens: [UUID] = []
        for _ in 0..<3 {
            let acquired = registry.acquire(session: session) { makeView(session: session) }
            session.attachOutputSink(token: acquired.token) { _ in }
            tokens.append(acquired.token)
        }
        #expect(Set(tokens).count == 3, "三块 Surface 应各有独立 token")
        for token in tokens {
            registry.markDetached(token: token)
            pumpRunLoop(0.01)   // 保证 lastUsedAt 单调，LRU 顺序确定
        }
        #expect(registry.surfaceCount(for: session.id) == 2, "detached 上限应为 2，实际: \(registry.surfaceCount(for: session.id))")
        #expect(registry.detachedSurfaceCount(for: session.id) == 2)
        #expect(session.debugOutputSubscriptionCount == 2, "被淘汰 Surface 的 token 必须摘除")
        // 最早进入 detached 池的那块被淘汰（LRU），其余两块保留
        #expect(!registry.hasSurface(token: tokens[0]), "最早 detached 的 Surface 应被 LRU 淘汰")
        #expect(registry.hasSurface(token: tokens[1]))
        #expect(registry.hasSurface(token: tokens[2]))
    }

    @Test("窗口 A 的 Surface 被淘汰释放，不影响窗口 B 的订阅与收流")
    func evictingOneWindowDoesNotAffectOther() {
        let registry = TerminalSurfaceRegistry.shared
        registry.purgeAll()
        let session = makeSession()
        defer { registry.purgeAll() }

        let windowB = registry.acquire(session: session) { makeView(session: session) }
        var b = ""
        session.attachOutputSink(token: windowB.token) { b += String(decoding: $0, as: UTF8.self) }

        let windowA = registry.acquire(session: session) { makeView(session: session) }
        var a = ""
        session.attachOutputSink(token: windowA.token) { a += String(decoding: $0, as: UTF8.self) }

        // 同时挂载两块额外 Surface（此时 A 仍 attached，不会被复用），再依次拆卸：
        // A 最先进入 detached 池 → 超限后成为 LRU 淘汰对象
        let extra1 = registry.acquire(session: session) { makeView(session: session) }
        let extra2 = registry.acquire(session: session) { makeView(session: session) }
        #expect(Set([windowA.token, extra1.token, extra2.token]).count == 3)
        session.attachOutputSink(token: extra1.token) { _ in }
        session.attachOutputSink(token: extra2.token) { _ in }
        registry.markDetached(token: windowA.token)   // A 切走
        pumpRunLoop(0.01)
        registry.markDetached(token: extra1.token)
        pumpRunLoop(0.01)
        registry.markDetached(token: extra2.token)

        #expect(!registry.hasSurface(token: windowA.token), "窗口 A 的 Surface 应被淘汰释放")
        #expect(registry.hasSurface(token: windowB.token), "窗口 B 的 Surface 不得被误释放")
        session.debugEmitOutput(Array("B-STILL-ALIVE".utf8))
        #expect(b == "B-STILL-ALIVE", "窗口 B 应继续收流，实际: \(b)")
        #expect(a == "", "已释放的窗口 A 不应再收到输出，实际: \(a)")
    }

    @Test("Registry：purge 释放会话（含 pane）全部 Surface、视图与订阅")
    func purgeReleasesSurfacesAndTokens() {
        let registry = TerminalSurfaceRegistry.shared
        registry.purgeAll()
        let session = makeSession()
        let pane = makeSession(name: "pane")
        session.panes.append(pane)
        defer { registry.purgeAll() }

        let main = registry.acquire(session: session) { makeView(session: session) }
        let paneSurface = registry.acquire(session: pane) { makeView(session: pane) }
        session.attachOutputSink(token: main.token) { _ in }
        pane.attachOutputSink(token: paneSurface.token) { _ in }
        registry.markDetached(token: main.token)
        registry.markDetached(token: paneSurface.token)
        #expect(session.debugOutputSubscriptionCount == 1)
        #expect(pane.debugOutputSubscriptionCount == 1)

        registry.purge(session: session)
        #expect(registry.surfaceCount(for: session.id) == 0, "主会话 Surface 应被释放")
        #expect(registry.surfaceCount(for: pane.id) == 0, "分屏 pane Surface 应被释放")
        #expect(session.debugOutputSubscriptionCount == 0, "主会话输出订阅应被摘除")
        #expect(pane.debugOutputSubscriptionCount == 0, "pane 输出订阅应被摘除")
    }

    @Test("Registry：weak session 失效后惰性清理登记（不残留 NSView）")
    func pruneDropsReleasedSession() {
        let registry = TerminalSurfaceRegistry.shared
        registry.purgeAll()
        var session: TerminalSession? = makeSession()
        let id = session!.id
        let acquired = registry.acquire(session: session!) { makeView(session: session!) }
        registry.markDetached(token: acquired.token)
        #expect(registry.surfaceCount(for: id) == 1)

        session = nil
        registry.prune()
        #expect(registry.surfaceCount(for: id) == 0, "session 释放后登记应被惰性清理")
    }

    @Test("连续创建/关闭/切换 20 轮：Registry 不持续增长")
    func registryDoesNotGrowAcrossLifecycle() {
        let registry = TerminalSurfaceRegistry.shared
        registry.purgeAll()
        defer { registry.purgeAll() }

        for i in 0..<20 {
            let session = makeSession(name: "loop-\(i)")
            let first = registry.acquire(session: session) { makeView(session: session) }
            registry.markDetached(token: first.token)       // 切走
            let second = registry.acquire(session: session) { makeView(session: session) }
            #expect(second.view === first.view, "第 \(i) 轮切回应复用")
            registry.purge(session: session)               // 关闭会话
            #expect(registry.surfaceCount(for: session.id) == 0)
            #expect(registry.totalSurfaceCount == 0, "第 \(i) 轮关闭后 Registry 应归零，实际 \(registry.totalSurfaceCount)")
        }
    }

    // MARK: - A1：真实 SwiftUI 挂载/拆卸路径

    /// 模拟主工作区切换协议：终端分支 ⇄ 非终端分支
    private struct SwitchHarness: View {
        let session: TerminalSession
        let appState: AppState
        let showTerminal: Bool

        var body: some View {
            Group {
                if showTerminal {
                    RealTerminalPane(session: session, appState: appState)
                } else {
                    Color.gray
                }
            }
            .frame(width: 640, height: 400)
        }
    }

    @Test("SwiftUI 切换分支 10 次：始终复用同一 NSView，Registry 不增长")
    func swiftUISwitchReusesSameSurface() {
        _ = NSApplication.shared
        let registry = TerminalSurfaceRegistry.shared
        registry.purgeAll()
        let session = makeSession()
        let appState = makeAppState()
        defer { registry.purgeAll() }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 400),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        let hosting = NSHostingView(
            rootView: SwitchHarness(session: session, appState: appState, showTerminal: true)
        )
        window.contentView = hosting
        window.setFrame(NSRect(x: 0, y: 0, width: 640, height: 400), display: true)
        window.display()
        pumpRunLoop()

        #expect(registry.surfaceCount(for: session.id) == 1, "首次挂载应登记 1 块 Surface")
        guard let mounted = registry.surfaceViews(for: session.id).first else {
            Issue.record("未找到已挂载的 Surface")
            Self.windowKeepAlive.append(window)
            return
        }

        // 有内容后反复切走/切回（SSH → RDP → SSH ×10）
        session.debugEmitOutput(Array("HISTORY-LINE-1\r\nHISTORY-LINE-2\r\n".utf8))
        pumpRunLoop(0.1)

        for cycle in 1...10 {
            hosting.rootView = SwitchHarness(session: session, appState: appState, showTerminal: false)
            pumpRunLoop(0.12)
            #expect(registry.detachedSurfaceCount(for: session.id) == 1,
                    "第 \(cycle) 次切走后 Surface 应进入 detached 池")

            hosting.rootView = SwitchHarness(session: session, appState: appState, showTerminal: true)
            pumpRunLoop(0.12)
            #expect(registry.surfaceCount(for: session.id) == 1,
                    "第 \(cycle) 次切回不得新建 Surface（实际 \(registry.surfaceCount(for: session.id))）")
            #expect(registry.surfaceViews(for: session.id).first === mounted,
                    "第 \(cycle) 次切回必须复用原 NSView")
            #expect(registry.detachedSurfaceCount(for: session.id) == 0)
        }

        // 网格内容仍在（同一 NSView 的 VT 状态未被重置）
        let text = String(decoding: mounted.getBufferAsData(kind: .active), as: UTF8.self)
        #expect(text.contains("HISTORY-LINE-1"), "切回后滚动历史应仍可读，实际: \(text.suffix(200))")

        Self.windowKeepAlive.append(window)   // 不 close：进程退出统一销毁，避免测试进程析构段崩溃
    }

    @Test("大量历史输出 + 备用屏（vim/top 类）切换后内容仍在")
    func largeHistoryAndAlternateScreenSurviveSwitch() {
        _ = NSApplication.shared
        let registry = TerminalSurfaceRegistry.shared
        registry.purgeAll()
        let session = makeSession()
        let appState = makeAppState()
        defer { registry.purgeAll() }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 400),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        let hosting = NSHostingView(
            rootView: SwitchHarness(session: session, appState: appState, showTerminal: true)
        )
        window.contentView = hosting
        window.setFrame(NSRect(x: 0, y: 0, width: 640, height: 400), display: true)
        window.display()
        pumpRunLoop()

        guard let mounted = registry.surfaceViews(for: session.id).first else {
            Issue.record("未找到已挂载的 Surface")
            Self.windowKeepAlive.append(window)
            return
        }

        // 大量普通输出
        var bulk = ""
        for i in 0..<3000 { bulk += "BULK-LINE-\(i)\r\n" }
        session.debugEmitOutput(Array(bulk.utf8))
        pumpRunLoop(0.2)
        // 进入备用屏并写入标记（模拟 vim/top）
        session.debugEmitOutput(Array("\u{1B}[?1049hALT-SCREEN-MARKER".utf8))
        pumpRunLoop(0.1)

        hosting.rootView = SwitchHarness(session: session, appState: appState, showTerminal: false)
        pumpRunLoop(0.2)
        hosting.rootView = SwitchHarness(session: session, appState: appState, showTerminal: true)
        pumpRunLoop(0.2)

        #expect(registry.surfaceViews(for: session.id).first === mounted, "备用屏切换必须复用原 NSView")
        let text = String(decoding: mounted.getBufferAsData(kind: .active), as: UTF8.self)
        #expect(text.contains("ALT-SCREEN-MARKER"), "备用屏内容应保留，实际: \(text.suffix(200))")
        // 备用屏之下的普通屏历史同样保留（vim/top 退出后可回到原输出）
        let normalText = String(decoding: mounted.getBufferAsData(kind: .normal), as: UTF8.self)
        #expect(normalText.contains("BULK-LINE-2999"), "普通屏历史不应被备用屏切换清空")

        Self.windowKeepAlive.append(window)
    }
}
