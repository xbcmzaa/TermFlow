import Testing
import SwiftUI
import AppKit
@testable import TermFlow

/// 广播目标面板离屏渲染（TF-BROADCAST-MULTISHELL 视觉证据）
///
/// 只验证「面板真的按会话分组画出 Shell 行、开关状态与数量可见、深浅两版都成立」。
/// 与 `SnapshotRenderTests` 分开放：后者属于 B5 保护清单，本任务不改它。
@Suite(.serialized)
@MainActor
struct BroadcastTargetPickerSnapshotTests {

    private static var windowKeepAlive: [NSWindow] = []

    @Test("广播目标面板：多会话 / 部分选中 / 未连接行 深浅两版渲染")
    func renderPicker() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("termflow-broadcast-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let db = try #require(try? AppDatabase.openDatabase(at: dir.appendingPathComponent("snap.sqlite").path))
        let store = SessionStore(database: db)
        let appState = AppState(store: store)

        var configA = SessionConfig()
        configA.name = "生产跳板 · 华东"
        configA.host = "10.0.0.1"
        var configB = SessionConfig()
        configB.name = "db-primary"
        configB.host = "10.0.0.2"
        store.upsert(configA)
        store.upsert(configB)

        appState.openNewTerminal(configA, restored: true)
        appState.openNewTerminal(configB, restored: true)
        guard case .terminal(let a)? = appState.openTabs.first,
              case .terminal(let b)? = appState.openTabs.last else {
            Issue.record("应有两个终端标签")
            return
        }
        func addPane(_ owner: TerminalSession, _ config: SessionConfig) {
            let pane = TerminalSession(config: config,
                                       credentials: .keyFile(config.keyPath, passphrase: nil),
                                       hostKeyDecider: { _ in true })
            pane.isRestored = true
            owner.panes.append(pane)
        }
        addPane(a, configA)
        addPane(b, configB)

        // TF-CODE-QUALITY Phase 1：广播按 Workspace 隔离，picker 数据源 = Workspace 自己的 manager
        let (_, broadcast) = appState.registerTestWorkspace(shells: [a, b, a.panes[0], b.panes[0]])
        broadcast.isEnabled = true
        broadcast.setTarget(a.id, isOn: true)
        broadcast.setTarget(a.panes[0].id, isOn: true)
        broadcast.setTarget(b.id, isOn: true)

        let size = CGSize(width: 312, height: 340)
        func view() -> some View {
            BroadcastTargetPopover(broadcast: broadcast, focusedShellID: a.id)
                .frame(width: size.width)
                .background(TermFlowPalette.panelBackground)
        }

        let light = try #require(renderPNG(view(), size: size, scheme: .light), "浅色渲染失败")
        let dark = try #require(renderPNG(view(), size: size, scheme: .dark), "深色渲染失败")
        #expect(light.count > 8_000, "面板应有实际内容（当前 \(light.count) 字节）")
        #expect(light != dark, "深浅两版必须不同")

        let archive = archiveDir()
        try? light.write(to: archive.appendingPathComponent("broadcast-target-picker-light.png"))
        try? dark.write(to: archive.appendingPathComponent("broadcast-target-picker-dark.png"))

        for window in Self.windowKeepAlive { window.contentView = nil }
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
    }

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
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))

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

    private func archiveDir() -> URL {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent(".temp/ui-verify", isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }
}
