import AppKit
import SwiftUI

#if DEBUG
/// 命令中心 UI 视觉核对通道（v0.31.0，仅 DEBUG）。
///
/// 用法：`TERMFLOW_COMMAND_UI_SNAPSHOT=/path/to/dir TermFlow`
/// 启动后把本阶段新增的 UI 面板逐一渲染到独立窗口并截图，写盘后退出。
/// 与 TERMFLOW_MAIN_SNAPSHOT / RDP DIAG2 同属开发调试通道，不进入任何产品逻辑。
enum CommandUISnapshotRunner {

    static func scheduleIfNeeded() {
        guard let dir = ProcessInfo.processInfo.environment["TERMFLOW_COMMAND_UI_SNAPSHOT"] else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
            run(into: dir)
        }
    }

    @MainActor private static func run(into dir: String) {
        let outDir = URL(fileURLWithPath: dir)
        try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        defer { exit(0) }

        let store = SnippetStore()

        // 1. B4 命令中心 · 快捷命令区（侧栏 + 来源筛选 + 命令列表 + 详情）
        let catalogModel = CommandCenterCatalogModel(snippetStore: store)
        // 预选一条系统预置命令：详情区（命令说明 / 参数 / 适用范围 / 操作条）才有实际内容，
        // 与运行时的交互形态一致（空详情区在报告里没有核对价值）。
        catalogModel.selectionID = catalogModel.commands.first(where: { $0.source == .systemPreset })?.id
        for appearance in [Appearance.light, .dark] {
            captureRoot(CommandCenterLayout(section: .constant(.quickCommands),
                                            model: catalogModel,
                                            context: nil,
                                            fillTarget: nil),
                        title: "命令中心 · 快捷命令（\(appearance.rawValue)）",
                        size: NSSize(width: 1120, height: 720),
                        appearance: appearance,
                        to: outDir.appendingPathComponent("b4-command-center-quick-\(appearance.rawValue).png"))
        }

        // 2. B4 命令中心 · 命令补全区
        for appearance in [Appearance.light, .dark] {
            captureRoot(CommandCenterLayout(section: .constant(.completion),
                                            model: catalogModel,
                                            context: nil,
                                            fillTarget: nil),
                        title: "命令中心 · 命令补全（\(appearance.rawValue)）",
                        size: NSSize(width: 1120, height: 720),
                        appearance: appearance,
                        to: outDir.appendingPathComponent("b4-command-center-completion-\(appearance.rawValue).png"))
        }

        // 3. B4 命令中心 · 窄窗口（900×560）
        captureRoot(CommandCenterLayout(section: .constant(.quickCommands),
                                        model: catalogModel,
                                        context: nil,
                                        fillTarget: nil),
                    title: "命令中心 · 窄窗口",
                    size: NSSize(width: 900, height: 560),
                    appearance: .light,
                    to: outDir.appendingPathComponent("b4-command-center-narrow.png"))

        // 4. B4 设置页 · 终端增强（命令补全分组 + 「前往命令中心」入口）
        //
        // 设置页内容比窗口更高，离屏渲染才能完整取到「命令补全」分组（含迁移后的
        // 「前往命令中心」行），真实窗口会被屏幕高度钳制。
        for appearance in [Appearance.light, .dark] {
            SettingsView.debugInitialSection = .enhancements
            captureOffscreen(SettingsView(),
                             size: NSSize(width: 900, height: 1200),
                             appearance: appearance,
                             to: outDir.appendingPathComponent("b4-settings-enhancements-\(appearance.rawValue).png"))
        }
        SettingsView.debugInitialSection = nil

        // 4. 预置详情
        if let preset = PresetCommandLibrary.byID("cisco.ios.show-running-config") {
            captureRoot(PresetDetailView(preset: preset, vendor: .cisco),
                        title: "预置详情 · 敏感命令",
                        size: NSSize(width: 460, height: 430),
                        to: outDir.appendingPathComponent("preset-detail-sensitive.png"))
        }

        // 5. 参数填写面板（ping {IP}）
        if let ping = PresetCommandLibrary.byID("linux.posix.ping") {
            captureRoot(CommandParameterSheet(preset: ping) { _ in },
                        title: "参数面板 · ping {IP}",
                        size: NSSize(width: 460, height: 320),
                        to: outDir.appendingPathComponent("parameter-sheet.png"))
        }

        // 6. 命令编辑器（新建 · 含适用范围）
        captureRoot(CommandEditorView(store: store, snippet: Snippet()),
                    title: "命令编辑器 · 适用范围",
                    size: NSSize(width: 480, height: 700),
                    to: outDir.appendingPathComponent("editor-scope.png"))

        // 5. VNC 桌面动作栏（未连接态；桌面环境 = Windows 展示 5 项动作）
        var vncConfig = SessionConfig()
        vncConfig.proto = .vnc
        vncConfig.host = "windows-vnc"
        vncConfig.protoSettings.commandEnvironment = "desktop.windows"
        let model = VNCWindowModel(config: vncConfig, password: "")
        let bar = VStack(spacing: 0) {
            Rectangle().fill(Color.black).frame(height: 200)
            VNCQuickActionsBar(model: model)
            Rectangle().fill(TermFlowPalette.bottomBarBackground).frame(height: 24)
        }
        .frame(width: 760)
        captureRoot(bar,
                    title: "VNC 桌面动作栏",
                    size: NSSize(width: 760, height: 260),
                    to: outDir.appendingPathComponent("vnc-actions.png"))

        // 6. Telnet/串口快捷栏（未连接态 + Cisco 串口上下文）
        var serialConfig = SessionConfig()
        serialConfig.proto = .serial
        serialConfig.name = "核心交换机"
        serialConfig.host = "console-sw"
        serialConfig.protoSettings.commandEnvironment = "network.cisco-ios"
        serialConfig.protoSettings.commandVendor = "cisco"
        if let context = CommandCenterContext.resolve(for: serialConfig, isConnected: false) {
            let hostView = RawSessionQuickBar(session: MockSnapshotRawSession(config: serialConfig),
                                              store: store, context: context)
            captureRoot(hostView.frame(width: 760),
                        title: "串口快捷栏 · Cisco 环境（未连接）",
                        size: NSSize(width: 780, height: 90),
                        to: outDir.appendingPathComponent("serial-quickbar.png"))
        }
    }

    // MARK: 渲染 + 截图

    /// 截图时的外观（深浅色各出一份，用于核对深浅色一致性）
    enum Appearance: String {
        case light
        case dark

        var nsAppearance: NSAppearance? {
            switch self {
            case .light: return NSAppearance(named: .aqua)
            case .dark: return NSAppearance(named: .darkAqua)
            }
        }
    }

    @MainActor private static func captureRoot<Content: View>(_ root: Content,
                                                   title: String,
                                                   size: NSSize,
                                                   appearance: Appearance = .light,
                                                   to url: URL) {
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = title
        window.appearance = appearance.nsAppearance
        window.contentView = NSHostingView(rootView: root)
        window.center()
        window.makeKeyAndOrderFront(nil)
        window.displayIfNeeded()
        Thread.sleep(forTimeInterval: 0.5)
        var ok = RDPViewHierarchyDiagnostics.captureWindowPNG(window, to: url)
        if !ok {
            Thread.sleep(forTimeInterval: 0.8)
            ok = RDPViewHierarchyDiagnostics.captureWindowPNG(window, to: url)
        }
        if !ok, let view = window.contentView {
            let rep = NSBitmapImageRep(
                bitmapDataPlanes: nil,
                pixelsWide: Int(size.width), pixelsHigh: Int(size.height),
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
            if let rep {
                view.cacheDisplay(in: view.bounds, to: rep)
                if let data = rep.representation(using: .png, properties: [:]) {
                    try? data.write(to: url)
                    ok = true
                }
            }
        }
        NSLog("CommandUISnapshot: %@ -> %@ (%@)", title, url.path, ok ? "ok" : "FAILED")
        window.close()
    }

    /// 离屏渲染（不经过 window server 合成）
    ///
    /// 用于**内容高于窗口**的页面（如设置页的「终端增强」分区）：
    /// 真实窗口会被屏幕高度钳制，看不到下方的「命令补全」分组。
    @MainActor private static func captureOffscreen<Content: View>(_ root: Content,
                                                            size: NSSize,
                                                            appearance: Appearance = .light,
                                                            to url: URL) {
        // 设置页带 `.preferredColorScheme(nil)`（跟随系统），只设窗口外观不生效，
        // 必须同时覆盖 TerminalSettings 的进程内外观覆盖点才能拿到对应的深/浅色。
        let savedAppAppearance = NSApp.appearance
        let savedOverride = TerminalSettings.debugAppearanceOverride
        NSApp.appearance = appearance.nsAppearance
        TerminalSettings.debugAppearanceOverride = (appearance == .dark) ? "dark" : "light"
        defer {
            NSApp.appearance = savedAppAppearance
            TerminalSettings.debugAppearanceOverride = savedOverride
        }

        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = appearance.nsAppearance
        let hosting = NSHostingView(rootView: root)
        window.contentView = hosting
        window.setFrame(NSRect(origin: .zero, size: size), display: true)
        RunLoop.main.run(until: Date().addingTimeInterval(0.6))
        window.displayIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))

        var ok = false
        if let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: Int(size.width), pixelsHigh: Int(size.height),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) {
            hosting.cacheDisplay(in: hosting.bounds, to: rep)
            if let data = rep.representation(using: .png, properties: [:]) {
                try? data.write(to: url)
                ok = data.count > 5_000
            }
        }
        NSLog("CommandUISnapshot(offscreen): %@ -> %@ (%@)", url.path, url.path, ok ? "ok" : "FAILED")
        window.close()
    }
}

/// 快照专用串口会话（未连接态，不发数据）
@MainActor
private final class MockSnapshotRawSession: ObservableObject, RawTerminalSession {
    nonisolated let id = UUID()
    let title = "snapshot"
    @Published var statusText = "已断开"
    let config: SessionConfig
    init(config: SessionConfig) { self.config = config }
    var connectionPhase: RawConnectionPhase { .closed }
    var connectStage: Int { 0 }
    var connectStartedAt: Date? { nil }
    var connectLog: [ConnectionProgressEntry] { [] }
    func attachOutputSink(_ sink: @escaping ([UInt8]) -> Void) {}
    func detachOutputSink() {}
    func start() {}
    func reconnect() {}
    func send(_ bytes: [UInt8]) {}
    func resize(cols: Int, rows: Int) {}
    func disconnect() {}
}
#endif
