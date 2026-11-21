import Testing
import Foundation
import AppKit
import SwiftUI
import SwiftTerm
@testable import TermFlow

/// 多视图 ↔ 单视图切换的内容保持回归（bug：切到单视图后终端屏幕内容消失，只剩一行提示符）
///
/// 断言口径：
/// - 同一 Shell 在布局模式切换后仍只有 1 块 Surface（不得新建空 Surface）；
/// - 该 Surface 的 VT 缓冲仍包含切换前的输出（滚动历史不丢）。
@Suite(.serialized)
@MainActor
struct PaneLayoutSwitchReproTests {

    private static var windowKeepAlive: [NSWindow] = []
    private static var tempDirs: [URL] = []

    private func makeSession(name: String) -> TerminalSession {
        var config = SessionConfig()
        config.name = name
        config.host = "127.0.0.1"
        config.port = 1
        config.auth = .password
        return TerminalSession(config: config, credentials: .password("x"), hostKeyDecider: { _ in true })
    }

    private func makeAppState() -> AppState {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tf-pane-switch-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        Self.tempDirs.append(dir)
        let db = try! AppDatabase.openDatabase(at: dir.appendingPathComponent("test.sqlite").path)
        return AppState(store: SessionStore(database: db), knownHosts: KnownHostsStore(database: db))
    }

    private func pump(_ seconds: TimeInterval = 0.25) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    @Test("多视图 → 单视图：可见终端必须复用原 Surface 并保留屏幕内容")
    func switchingToSingleKeepsContent() {
        _ = NSApplication.shared
        let registry = TerminalSurfaceRegistry.shared
        registry.purgeAll()
        defer { registry.purgeAll() }

        let appState = makeAppState()
        let main = makeSession(name: "switch-main")
        let pane = makeSession(name: "switch-pane")
        main.panes.append(pane)
        let shells = [main, pane]

        var split = SSHWorkspaceLayout()
        split.mode = .splitHorizontal
        split.views = [WorkspaceView(shellID: main.id), WorkspaceView(shellID: pane.id)]
        split.focusedViewID = split.views[0].id

        let holder = PaneLayoutHolder(layout: split)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 520),
            styleMask: [.titled],
            backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(
            rootView: PaneSwitchHarness(holder: holder, shells: shells,
                                        sessions: [main], appState: appState)
        )
        window.setFrame(NSRect(x: 0, y: 0, width: 900, height: 520), display: true)
        window.display()
        pump(0.4)

        #expect(registry.surfaceCount(for: main.id) == 1, "初始分屏：主 Shell 应有 1 块 Surface")
        #expect(registry.surfaceCount(for: pane.id) == 1, "初始分屏：分屏 Shell 应有 1 块 Surface")

        // 主 Shell 产生可辨识的屏幕内容
        main.debugEmitOutput(Array("BEFORE-SWITCH-MARKER\r\n".utf8))
        pump(0.2)
        let before = registry.surfaceViews(for: main.id).first
        #expect(before != nil)
        let beforeText = before.map { String(decoding: $0.getBufferAsData(kind: .normal), as: UTF8.self) } ?? ""
        #expect(beforeText.contains("BEFORE-SWITCH-MARKER"), "切换前内容应已进入 VT 缓冲，实际: \(beforeText.suffix(120))")

        // 复刻「只显示这一格」：与 TerminalWorkspaceView.showSingle 同一路径
        holder.layout = holder.layout.switching(to: .single,
                                                shells: shells.map(\.id),
                                                focusShellID: main.id)
        pump(0.5)

        let count = registry.surfaceCount(for: main.id)
        let afterViews = registry.surfaceViews(for: main.id)
        let texts = afterViews.map { String(decoding: $0.getBufferAsData(kind: .normal), as: UTF8.self) }
        #expect(count == 1, "切到单视图不得为主 Shell 新建 Surface（实际 \(count) 块）")
        #expect(afterViews.contains(where: { $0.window != nil }), "单视图下必须有一块已挂载 Surface")
        #expect(texts.allSatisfy { $0.contains("BEFORE-SWITCH-MARKER") },
                "切到单视图后屏幕内容必须保留，实际: \(texts.map { $0.suffix(120) })")

        Self.windowKeepAlive.append(window)
    }

    @Test("单视图 → 左右分屏：两块终端都必须保留各自内容")
    func switchingBackToSplitKeepsContent() {
        _ = NSApplication.shared
        let registry = TerminalSurfaceRegistry.shared
        registry.purgeAll()
        defer { registry.purgeAll() }

        let appState = makeAppState()
        let main = makeSession(name: "back-main")
        let pane = makeSession(name: "back-pane")
        main.panes.append(pane)
        let shells = [main, pane]

        var single = SSHWorkspaceLayout()
        single.mode = .single
        single.views = [WorkspaceView(shellID: main.id)]
        single.focusedViewID = single.views[0].id

        let holder = PaneLayoutHolder(layout: single)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 520),
            styleMask: [.titled],
            backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(
            rootView: PaneSwitchHarness(holder: holder, shells: shells,
                                        sessions: [main], appState: appState)
        )
        window.setFrame(NSRect(x: 0, y: 0, width: 900, height: 520), display: true)
        window.display()
        pump(0.4)

        main.debugEmitOutput(Array("MAIN-SINGLE-MARKER\r\n".utf8))
        pump(0.2)

        holder.layout = holder.layout.switching(to: .splitHorizontal,
                                                shells: shells.map(\.id),
                                                focusShellID: main.id)
        pump(0.5)
        pane.debugEmitOutput(Array("PANE-SPLIT-MARKER\r\n".utf8))
        pump(0.2)

        let mainText = registry.surfaceViews(for: main.id)
            .map { String(decoding: $0.getBufferAsData(kind: .normal), as: UTF8.self) }
        let paneText = registry.surfaceViews(for: pane.id)
            .map { String(decoding: $0.getBufferAsData(kind: .normal), as: UTF8.self) }
        #expect(registry.surfaceCount(for: main.id) == 1, "主 Shell 不应因切分屏新建 Surface")
        #expect(mainText.allSatisfy { $0.contains("MAIN-SINGLE-MARKER") },
                "切分屏后主 Shell 内容必须保留，实际: \(mainText.map { $0.suffix(120) })")
        #expect(paneText.contains { $0.contains("PANE-SPLIT-MARKER") },
                "分屏 Shell 应能收到输出，实际: \(paneText.map { $0.suffix(120) })")

        Self.windowKeepAlive.append(window)
    }

    @Test("网格 → 单视图 → 网格：被移除的格子走 Surface 池，切回后内容仍在")
    func gridRoundTripKeepsContent() {
        _ = NSApplication.shared
        let registry = TerminalSurfaceRegistry.shared
        registry.purgeAll()
        defer { registry.purgeAll() }

        let appState = makeAppState()
        let main = makeSession(name: "grid-main")
        let second = makeSession(name: "grid-2")
        let third = makeSession(name: "grid-3")
        main.panes.append(contentsOf: [second, third])
        let shells = [main, second, third]

        var grid = SSHWorkspaceLayout()
        grid.mode = .grid
        grid.views = shells.map { WorkspaceView(shellID: $0.id) }
        grid.focusedViewID = grid.views[0].id

        let holder = PaneLayoutHolder(layout: grid)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 520),
            styleMask: [.titled],
            backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(
            rootView: PaneSwitchHarness(holder: holder, shells: shells,
                                        sessions: [main], appState: appState)
        )
        window.setFrame(NSRect(x: 0, y: 0, width: 900, height: 520), display: true)
        window.display()
        pump(0.4)

        main.debugEmitOutput(Array("GRID-MAIN\r\n".utf8))
        third.debugEmitOutput(Array("GRID-THIRD\r\n".utf8))
        pump(0.2)

        // 只显示第一格：另外两格离开布局
        holder.layout = holder.layout.switching(to: .single,
                                                shells: shells.map(\.id),
                                                focusShellID: main.id)
        pump(0.5)
        #expect(registry.surfaceCount(for: main.id) == 1, "单视图下主 Shell 不得新建 Surface")

        // 回到网格：被移除的两格重新进入布局
        holder.layout = holder.layout.switching(to: .grid,
                                                shells: shells.map(\.id),
                                                focusShellID: main.id)
        pump(0.6)

        let mainText = registry.surfaceViews(for: main.id)
            .map { String(decoding: $0.getBufferAsData(kind: .normal), as: UTF8.self) }
        let thirdText = registry.surfaceViews(for: third.id)
            .map { String(decoding: $0.getBufferAsData(kind: .normal), as: UTF8.self) }
        #expect(registry.surfaceCount(for: main.id) == 1, "网格往返后主 Shell 仍只应有 1 块 Surface")
        #expect(registry.surfaceCount(for: third.id) == 1, "池内 Surface 应被复用而不是新建")
        #expect(mainText.allSatisfy { $0.contains("GRID-MAIN") },
                "主 Shell 内容必须保留，实际: \(mainText.map { $0.suffix(80) })")
        #expect(thirdText.contains { $0.contains("GRID-THIRD") },
                "第三格内容必须随池复用保留，实际: \(thirdText.map { $0.suffix(80) })")

        Self.windowKeepAlive.append(window)
    }
}

// MARK: - 测试用布局持有者（触发与生产一致的就地 diff：TerminalPaneGridView 身份不变，仅布局值变化）

@MainActor
private final class PaneLayoutHolder: ObservableObject {
    @Published var layout: SSHWorkspaceLayout
    init(layout: SSHWorkspaceLayout) { self.layout = layout }
}

private struct PaneSwitchHarness: View {
    @ObservedObject var holder: PaneLayoutHolder
    let shells: [TerminalSession]
    let sessions: [TerminalSession]
    let appState: AppState

    var body: some View {
        TerminalPaneGridView(
            shells: shells,
            sessions: sessions,
            appState: appState,
            layout: $holder.layout,
            activeSessionID: sessions.first?.id,
            onFocusView: { _ in },
            onAddShell: {},
            onCreateShell: { _ in },
            onAssignShell: { _, _ in },
            onCloseShell: { _ in },
            onRemoveView: { _ in },
            onShowSingle: { _ in },
            onSwapViews: { _, _ in },
            onConnectRestored: nil
        )
    }
}
