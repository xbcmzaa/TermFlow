import Testing
import SwiftUI
import AppKit
@testable import XTerm

/// TermFlow UI Phase 1 离屏截图存档（V2.0 §15 验收素材）
///
/// 用途：在无窗口/锁屏环境下也能产出三栏工作台的真实渲染图（真实 SwiftUI 渲染管线，
/// 非示意稿），用于 UI 结构回归验证与阶段留档。
/// 说明：不包含红绿灯等系统窗口装饰（需真实窗口）；写入项目 `.temp/ui-verify/`（可随时清理）。
/// 深浅色：NSColor 动态 provider 依赖有效 appearance → 同时注入 `\.colorScheme` 环境
/// 与 `NSAppearance.current` 双保险，并断言深浅两版像素确有差异。
@Suite(.serialized)
@MainActor
struct SnapshotRenderTests {

    @Test("离屏渲染三栏工作台（浅色/深色 PNG 存档）")
    func renderWorkspaceLightAndDark() throws {
        let size = CGSize(width: 1440, height: 900)

        let lightPNG = renderPNG(scheme: .light, size: size)
        let darkPNG = renderPNG(scheme: .dark, size: size)
        let lightData = try #require(lightPNG, "浅色渲染失败")
        let darkData = try #require(darkPNG, "深色渲染失败")

        // 内容非空（非纯白/纯黑占位）
        #expect(lightData.count > 50_000, "浅色渲染应有实际内容（当前 \(lightData.count) 字节）")
        #expect(darkData.count > 50_000, "深色渲染应有实际内容（当前 \(darkData.count) 字节）")
        // 深浅主题确实产生了不同渲染
        #expect(lightData != darkData, "深浅两版渲染结果应不同（调色板未随主题切换？）")

        // 落盘存档
        let dir = try #require(Self.archiveDir())
        try lightData.write(to: dir.appendingPathComponent("render-light.png"))
        try darkData.write(to: dir.appendingPathComponent("render-dark.png"))
    }

    // MARK: - 渲染

    /// 离屏渲染主工作台；返回 PNG 字节。
    ///
    /// ImageRenderer 对 Menu/TextField/HSplitView 等 NSView 后端内容只能画"禁止"占位，
    /// 故走真实 AppKit 管线：离屏 NSWindow + NSHostingView + `cacheDisplay` 同步绘制
    /// 到位图——不需要窗口上屏，锁屏/CI 环境可用。
    private func renderPNG(scheme: ColorScheme, size: CGSize) -> Data? {
        _ = NSApplication.shared   // 确保存在 AppKit 应用实例（agent 进程即可）

        // 隔离库注入：渲染存档不触真实用户数据（临时目录文件库，与固件模式一致；
        // ":memory:" 在按语句开连接的封装下表结构不跨语句保留，故用临时文件）
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("termflow-snap-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dbPath = dir.appendingPathComponent("snap.sqlite").path
        guard let db = try? AppDatabase.openDatabase(at: dbPath) else { return nil }
        let sessionStore = SessionStore(database: db)
        let snippetStore = SnippetStore(database: db)

        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "TermFlow"
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
        window.isOpaque = true
        window.backgroundColor = .white
        window.isReleasedWhenClosed = false   // 窗口生命周期由 keepAlive 静态数组托管，避免测试进程析构段崩溃

        let hosting = NSHostingView(
            rootView: MainWorkspaceView(
                appState: AppState(store: sessionStore),
                sessionStore: sessionStore,
                snippetStore: snippetStore,
                onNewSession: {},
                onEditSession: { _ in }
            )
            .frame(width: size.width, height: size.height)
            .environment(\.colorScheme, scheme)
        )
        window.contentView = hosting
        window.setFrame(NSRect(origin: .zero, size: size), display: true)

        // 强制同步布局+绘制，再让主 runloop 空转一拍（SwiftUI 异步布局落位）
        window.display()
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        window.displayIfNeeded()

        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: Int(size.width), pixelsHigh: Int(size.height),
            bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0
        ) else {
            window.close()
            return nil
        }
        rep.size = size
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        Self.windowKeepAlive.append(window)   // 不 close：进程退出时统一销毁，避免 AppKit 后台析构 SIGSEGV
        return rep.representation(using: .png, properties: [:])
    }

    /// 离屏渲染窗口保持存活到进程退出（测试结果先于进程退出上报，后续窗口不再被访问）
    private static var windowKeepAlive: [NSWindow] = []

    /// 存档目录：<项目根>/.temp/ui-verify（随 #filePath 定位，失败则跳过落盘但不影响断言）
    private static func archiveDir() -> URL? {
        let testsDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let projectRoot = testsDir.deletingLastPathComponent().deletingLastPathComponent()
        let dir = projectRoot.appendingPathComponent(".temp/ui-verify", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            return dir
        } catch {
            return nil
        }
    }
}
