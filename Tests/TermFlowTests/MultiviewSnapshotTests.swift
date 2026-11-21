import Testing
import SwiftUI
import AppKit
import Citadel
import Crypto
import NIO
import NIOSSH
@testable import TermFlow

/// SSH 多视图离屏渲染（TF-WORKSPACE-MULTISESSION 视觉证据；前身 TF-SSH-MULTIVIEW Phase 4）
///
/// 与 `SnapshotRenderTests` 分开放：后者属于 B5 保护清单，本任务不改它。
/// 这里只验证「多个 Shell 真的同时画出来」——标题栏数量、焦点描边、深浅两版。
@Suite(.serialized)
@MainActor
struct MultiviewSnapshotTests {

    private static var windowKeepAlive: [NSWindow] = []

    /// 最小 shell：连接后发一行 banner，其余 stdin 原样回显
    private struct EchoShell: ShellDelegate {
        func startShell(inbound: AsyncStream<ShellClientEvent>,
                        outbound: ShellOutboundWriter,
                        context: SSHShellContext) async throws {
            outbound.write("MULTIVIEW-SHELL-READY\r\n")
            for await event in inbound {
                if case .stdin(let buffer) = event {
                    outbound.write(String(buffer: buffer))
                }
            }
        }
    }

    /// 从 Shell 列表构造布局（顺序 = 布局位置）
    private func layout(_ mode: SSHWorkspacePaneMode,
                        shells: [TerminalSession],
                        focus: TerminalSession?) -> SSHWorkspaceLayout {
        var layout = SSHWorkspaceLayout()
        layout.mode = mode
        layout.views = shells.map { WorkspaceView(shellID: $0.id) }
        layout.focusedViewID = (focus ?? shells.first)?.id
        return layout.normalized(liveShells: Set(shells.map(\.id)))
    }

    @Test("四格网格 / 双视图 / 单视图离屏渲染（浅色 + 深色）")
    func renderGridAndSplit() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("termflow-multiview-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let db = try #require(try? AppDatabase.openDatabase(at: dir.appendingPathComponent("snap.sqlite").path),
                              "测试库打开失败")
        let appState = AppState(store: SessionStore(database: db))

        let hostKey = Curve25519.Signing.PrivateKey()
        let port = 32000 + Int.random(in: 0...1500)
        let server = try await SSHServer.host(
            host: "127.0.0.1",
            port: port,
            hostKeys: [NIOSSHPrivateKey(ed25519Key: hostKey)],
            authenticationDelegate: MockAuth(username: "tester", password: "s3cret")
        )
        // 终端会话需要真实 PTY + shell（只开 SFTP 的话 withPTY 会被拒）
        server.enableShell(withDelegate: EchoShell())

        var config = SessionConfig()
        config.name = "多视图渲染机"
        config.host = "127.0.0.1"
        config.port = port
        config.username = "tester"
        let main = TerminalSession(config: config, credentials: .password("s3cret"),
                                   hostKeyDecider: { _ in true })
        main.start()
        let start = Date()
        while Date().timeIntervalSince(start) < 10 {
            if main.phase == .connected { break }
            try? await Task.sleep(for: .milliseconds(50))
        }
        #expect(main.phase == .connected, "渲染前需先建立真实连接")

        // 其余 3 格不启动连接：布局渲染与连接状态无关（也能顺带看到 idle 灰点）
        for _ in 0..<3 {
            main.panes.append(TerminalSession(config: config, credentials: .password("s3cret"),
                                              hostKeyDecider: { _ in true }))
        }
        let shells = [main] + main.panes

        let size = CGSize(width: 1120, height: 700)
        func view(_ layout: SSHWorkspaceLayout) -> TerminalPaneGridView {
            TerminalPaneGridView(shells: shells, sessions: [main], appState: appState,
                                 layout: .constant(layout),
                                 activeSessionID: main.id,
                                 onFocusView: { _ in }, onAddShell: {}, onCreateShell: { _ in },
                                 onAssignShell: { _, _ in }, onCloseShell: { _ in },
                                 onRemoveView: { _ in }, onShowSingle: { _ in },
                                 onSwapViews: { _, _ in }, onConnectRestored: nil)
        }

        let grid = layout(.grid, shells: shells, focus: main.panes[0])
        let gridLight = try #require(renderPNG(view(grid), size: size, scheme: .light), "四格网格浅色渲染失败")
        let gridDark = try #require(renderPNG(view(grid), size: size, scheme: .dark), "四格网格深色渲染失败")
        #expect(gridLight.count > 15_000, "四格网格应有实际内容（当前 \(gridLight.count) 字节）")
        #expect(gridLight != gridDark, "深浅两版必须不同")

        let split = layout(.splitHorizontal, shells: [main, main.panes[0]], focus: main)
        let splitPNG = try #require(renderPNG(view(split), size: size, scheme: .light), "双视图渲染失败")
        #expect(splitPNG.count > 15_000)
        #expect(splitPNG != gridLight, "双视图与四格网格必须是不同布局")

        let single = layout(.single, shells: [main.panes[1]], focus: main.panes[1])
        let singlePNG = try #require(renderPNG(view(single), size: size, scheme: .light), "单视图渲染失败")
        #expect(singlePNG.count > 15_000)
        #expect(singlePNG != gridLight, "单视图不能被渲染成网格")

        // 空位添加器（FINAL-01 §1）：4 个 Shell 只摆 2 个 → 补一格「添加 Shell」，
        // 菜单里列出布局外的 shell3 / shell4；不能画成假终端
        let hidden = layout(.grid, shells: [main, main.panes[0]], focus: main.panes[0])
        let addSlotPNG = try #require(renderPNG(view(hidden), size: size, scheme: .light), "空位添加器渲染失败")
        #expect(addSlotPNG.count > 15_000)
        #expect(addSlotPNG != gridLight, "有空位时布局必须与四格网格不同")

        if let archive = archiveDir() {
            try? gridLight.write(to: archive.appendingPathComponent("ssh-multiview-grid-light.png"))
            try? gridDark.write(to: archive.appendingPathComponent("ssh-multiview-grid-dark.png"))
            try? splitPNG.write(to: archive.appendingPathComponent("ssh-multiview-split-light.png"))
            try? singlePNG.write(to: archive.appendingPathComponent("ssh-multiview-single-light.png"))
            try? addSlotPNG.write(to: archive.appendingPathComponent("ssh-multiview-add-slot-light.png"))
        }

        // 关键清理顺序：先让 SwiftUI 把 TerminalView 从图层里拆下来（进 detached 池），
        // 再让窗口留在 keepAlive 不释放。若不清 contentView，测试结束后 session 释放 →
        // Registry.prune() 会把仍挂在窗口里的 NSView 释放掉 → 后续测试 SIGTRAP。
        // 这里**不做 purgeAll**：全局单例里还有其他测试的 Surface，清了会互相干扰。
        detachHostingViews()
        nonisolated(unsafe) let s = server
        try? await s.close()
    }

    @Test("布局切换复用同一 NSView：网格 → 单视图 → 网格，Surface 不重建")
    func layoutSwitchReusesSurface() throws {
        _ = NSApplication.shared
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("termflow-multiview-reuse-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let db = try #require(try? AppDatabase.openDatabase(at: dir.appendingPathComponent("snap.sqlite").path))
        let appState = AppState(store: SessionStore(database: db))

        var config = SessionConfig()
        config.name = "复用测试机"
        config.host = "127.0.0.1"
        config.port = 1
        let main = TerminalSession(config: config, credentials: .password("x"), hostKeyDecider: { _ in false })
        for _ in 0..<3 {
            main.panes.append(TerminalSession(config: config, credentials: .password("x"),
                                              hostKeyDecider: { _ in false }))
        }
        let shells = [main] + main.panes

        func view(_ layout: SSHWorkspaceLayout) -> TerminalPaneGridView {
            TerminalPaneGridView(shells: shells, sessions: [main], appState: appState,
                                 layout: .constant(layout),
                                 activeSessionID: main.id,
                                 onFocusView: { _ in }, onAddShell: {}, onCreateShell: { _ in },
                                 onAssignShell: { _, _ in }, onCloseShell: { _ in },
                                 onRemoveView: { _ in }, onShowSingle: { _ in },
                                 onSwapViews: { _, _ in }, onConnectRestored: nil)
        }

        let grid = layout(.grid, shells: shells, focus: main)
        let single = layout(.single, shells: [main], focus: main)

        let size = CGSize(width: 900, height: 600)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let hosting = NSHostingView(rootView: view(grid).frame(width: size.width, height: size.height))
        window.contentView = hosting
        window.setFrame(NSRect(origin: .zero, size: size), display: true)
        window.display()
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))

        let paneID = main.panes[1].id
        let before = TerminalSurfaceRegistry.shared.surfaceViews(for: paneID).map(ObjectIdentifier.init)
        #expect(before.count == 1, "该 Shell 应已挂载一块 Surface")

        // 切单视图：该 Shell 的 View 离开视图树，Surface 进 detached 池
        hosting.rootView = view(single).frame(width: size.width, height: size.height)
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        #expect(TerminalSurfaceRegistry.shared.detachedSurfaceCount(for: paneID) >= 1,
                "切走后 Surface 应进入 detached 池（屏幕历史不能丢）")

        // 切回网格：必须复用同一块 NSView
        hosting.rootView = view(grid).frame(width: size.width, height: size.height)
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        let after = TerminalSurfaceRegistry.shared.surfaceViews(for: paneID).map(ObjectIdentifier.init)
        #expect(after == before, "切回网格必须复用同一 NSView（重建就等于丢屏幕历史）")

        Self.windowKeepAlive.append(window)
        detachHostingViews()
    }

    /// 把所有保活窗口的内容视图摘掉并跑一轮 RunLoop，保证 TerminalView 真正 dismantle。
    /// 窗口对象本身不释放（进程退出统一销毁），避免 NSView 析构时序问题。
    private func detachHostingViews() {
        for window in Self.windowKeepAlive {
            window.contentView = nil
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
    }

    // MARK: - 渲染

    private func renderPNG<V: View>(_ view: V, size: CGSize, scheme: ColorScheme) -> Data? {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
        let hosting = NSHostingView(rootView: view.frame(width: size.width, height: size.height))
        window.contentView = hosting
        window.setFrame(NSRect(origin: .zero, size: size), display: true)
        window.display()
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))

        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil,
                                         pixelsWide: Int(size.width), pixelsHigh: Int(size.height),
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                         isPlanar: false, colorSpaceName: .deviceRGB,
                                         bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        rep.size = size
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        Self.windowKeepAlive.append(window)
        return rep.representation(using: .png, properties: [:])
    }

    private func archiveDir() -> URL? {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent(".temp/ui-verify", isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }
}
