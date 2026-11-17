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

        // 1. 管理页·系统预置区（默认分段）
        captureRoot(CommandManagerView(store: store),
                    title: "命令管理 · 系统预置",
                    size: NSSize(width: 880, height: 620),
                    to: outDir.appendingPathComponent("manager-presets.png"))

        // 2. 预置详情
        if let preset = PresetCommandLibrary.byID("cisco.ios.show-running-config") {
            captureRoot(PresetDetailView(preset: preset, vendor: .cisco),
                        title: "预置详情 · 敏感命令",
                        size: NSSize(width: 460, height: 430),
                        to: outDir.appendingPathComponent("preset-detail-sensitive.png"))
        }

        // 3. 参数填写面板（ping {IP}）
        if let ping = PresetCommandLibrary.byID("linux.posix.ping") {
            captureRoot(CommandParameterSheet(preset: ping) { _ in },
                        title: "参数面板 · ping {IP}",
                        size: NSSize(width: 460, height: 320),
                        to: outDir.appendingPathComponent("parameter-sheet.png"))
        }

        // 4. 命令编辑器（新建 · 含适用范围）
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

    @MainActor private static func captureRoot<Content: View>(_ root: Content,
                                                   title: String,
                                                   size: NSSize,
                                                   to url: URL) {
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = title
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
