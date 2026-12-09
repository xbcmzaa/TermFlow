import Testing
import SwiftUI
import AppKit
import Citadel
import Crypto
import NIO
import NIOSSH
import struct SwiftTerm.TerminalOptions
@testable import TermFlow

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

    // MARK: - Sheet 工厂回归护栏（v0.10.1「新建连接」闪退修复）

    /// v0.10.1 前置：TermFlowApp 的 sheet 内容未注入 AppState，SessionEditorView 读取
    /// @EnvironmentObject 以 EnvironmentObject.error() 断言直接闪退（EXC_BREAKPOINT）。
    /// 现由 AppSheetFactory 统一构造并在每个分支显式注入；本测试离屏渲染工厂产物——
    /// 任一分支漏注入会以同一断言让测试进程崩溃暴露，而非等用户点按钮。
    /// （hostKey 分支需 CheckedContinuation 难以离线构造，注入语句与另两分支同型，未单列。）
    @Test("AppSheetFactory sheet 内容离屏渲染（漏注入 AppState 即崩溃暴露）")
    func renderSheetFactoryContent() throws {
        // 隔离库注入（同 renderPNG；不触真实用户数据）
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("termflow-sheet-snap-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dbPath = dir.appendingPathComponent("snap.sqlite").path
        let db = try #require(try? AppDatabase.openDatabase(at: dbPath), "测试库打开失败")
        let appState = AppState(store: SessionStore(database: db))

        let editorPNG = try #require(
            renderViewPNG(
                AppSheetFactory.content(
                    .editor(SessionEditorModel(config: SessionConfig(), isNew: true)),
                    appState: appState
                ),
                size: CGSize(width: 600, height: 700)
            ),
            "editor sheet 离屏渲染失败"
        )
        #expect(editorPNG.count > 10_000, "editor sheet 渲染应有实际内容（当前 \(editorPNG.count) 字节）")
        if let dir = Self.archiveDir() {
            try? editorPNG.write(to: dir.appendingPathComponent("editor.png"))
        }

        let credentialsPNG = try #require(
            renderViewPNG(
                AppSheetFactory.content(
                    .credentials(CredentialPromptModel(config: SessionConfig(), intent: .terminal)),
                    appState: appState
                ),
                size: CGSize(width: 520, height: 420)
            ),
            "credentials sheet 离屏渲染失败"
        )
        #expect(credentialsPNG.count > 10_000, "credentials sheet 渲染应有实际内容（当前 \(credentialsPNG.count) 字节）")
    }

    /// 任意 SwiftUI 视图离屏渲染（复用真实 AppKit 管线；锁屏/无窗口环境可用）
    private func renderViewPNG<V: View>(
        _ view: V,
        size: CGSize,
        scheme: ColorScheme? = nil,
        contrast: ColorSchemeContrast = .standard,
        active: Bool = false,
        advanceFocus: Int = 0
    ) -> Data? {
        _ = NSApplication.shared

        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        if let scheme {
            let appearanceName: NSAppearance.Name
            if scheme == .dark {
                appearanceName = contrast == .increased
                    ? .accessibilityHighContrastDarkAqua : .darkAqua
            } else {
                appearanceName = contrast == .increased
                    ? .accessibilityHighContrastAqua : .aqua
            }
            window.appearance = NSAppearance(named: appearanceName)
        }

        let hosting = NSHostingView(
            rootView: view.frame(width: size.width, height: size.height)
        )
        window.contentView = hosting
        window.setFrame(NSRect(origin: .zero, size: size), display: true)

        let previousKeyWindow = NSApp.keyWindow
        if active {
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
        }
        defer {
            if active {
                window.orderOut(nil)
                if let previousKeyWindow, previousKeyWindow.isVisible {
                    previousKeyWindow.makeKey()
                }
            }
        }

        window.display()
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))
        if advanceFocus > 0 {
            window.makeFirstResponder(nil)
            let down = NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil,
                characters: "\t", charactersIgnoringModifiers: "\t", isARepeat: false, keyCode: 48
            )
            let up = NSEvent.keyEvent(
                with: .keyUp, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil,
                characters: "\t", charactersIgnoringModifiers: "\t", isARepeat: false, keyCode: 48
            )
            guard let down, let up else { return nil }
            NSApp.sendEvent(down)
            NSApp.sendEvent(up)
            // 测试进程通常不是活跃 Dock 应用，系统可能拒绝 key window；
            // selectNextKeyView 走同一 AppKit 焦点链，确保离屏环境也可回归。
            for _ in 0..<advanceFocus {
                window.selectNextKeyView(window.firstResponder as? NSView)
            }
            RunLoop.main.run(until: Date().addingTimeInterval(0.15))
        }
        window.displayIfNeeded()

        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: Int(size.width), pixelsHigh: Int(size.height),
            bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0
        ) else { return nil }
        rep.size = size
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        Self.windowKeepAlive.append(window)   // 不 close：进程退出统一销毁，避免析构 SIGSEGV
        return rep.representation(using: .png, properties: [:])
    }

    /// PNG 平均亮度（Rec.709 灰度，网格抽样）——v0.28.16 外观方向性断言用
    private static func meanLuminance(of png: Data) -> Double? {
        guard let rep = NSBitmapImageRep(data: png) else { return nil }
        let w = rep.pixelsWide, h = rep.pixelsHigh
        guard w > 0, h > 0 else { return nil }
        var total = 0.0
        var samples = 0
        let stride = max(1, min(w, h) / 24)
        var y = 0
        while y < h {
            var x = 0
            while x < w {
                if let c = rep.colorAt(x: x, y: y) {
                    var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
                    c.getRed(&r, green: &g, blue: &b, alpha: &a)
                    // Rec.709 加权，alpha 权重摊平透明区（按黑计入），换算 0-255 标度
                    total += (0.2126 * Double(r) + 0.7152 * Double(g) + 0.0722 * Double(b))
                        * Double(a) * 255.0
                    samples += 1
                }
                x += stride
            }
            y += stride
        }
        guard samples > 0 else { return nil }
        return total / Double(samples)
    }

    // MARK: - Phase 4 新视图冒烟（SFTP 浏览器）

    /// Phase 4（v0.11.0）：中央区 SFTP 浏览器（SFTPBrowserView）离屏渲染——
    /// 恢复态（idle + isRestored）渲染"文件会话已恢复"卡片 + 连接按钮，
    /// 覆盖路径栏/操作栏依赖的环境与状态分支，防接线回归。
    @Test("SFTP 浏览器离屏渲染（恢复态卡片 + 工具栏）")
    func renderSFTPBrowser() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("termflow-sftp-snap-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dbPath = dir.appendingPathComponent("snap.sqlite").path
        let db = try #require(try? AppDatabase.openDatabase(at: dbPath), "测试库打开失败")
        let appState = AppState(store: SessionStore(database: db))

        var config = SessionConfig()
        config.name = "渲染机"
        config.host = "192.0.2.10"
        config.port = 22
        config.username = "deploy"
        config.auth = .password
        let session = SFTPSession(
            config: config,
            credentials: .password(""),
            hostKeyDecider: { _ in false }
        )
        session.isRestored = true

        let png = try #require(
            renderViewPNG(
                SFTPBrowserView(session: session, onConnectRestored: {}, onFollowTerminalCWD: { nil }),
                size: CGSize(width: 720, height: 480)
            ),
            "SFTP 浏览器离屏渲染失败"
        )
        #expect(png.count > 10_000, "SFTP 浏览器渲染应有实际内容（当前 \(png.count) 字节）")
    }

    // MARK: - v0.25.0 会话编辑器可选设置

    @Test("新建会话编辑器·可选设置展开渲染")
    func renderSessionEditorExpanded() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("termflow-editor-snap-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let db = try #require(try? AppDatabase.openDatabase(at: dir.appendingPathComponent("snap.sqlite").path),
                              "测试库打开失败")
        let appState = AppState(store: SessionStore(database: db))
        let model = SessionEditorModel(config: SessionConfig(), isNew: true)

        let png = try #require(
            renderViewPNG(
                SessionEditorView(model: model, initiallyExpandedOptional: true)
                    .environmentObject(appState),
                size: CGSize(width: 600, height: 1300)
            ),
            "会话编辑器展开态渲染失败"
        )
        #expect(png.count > 30_000, "展开态渲染应有实际内容（当前 \(png.count) 字节）")
        if let dir = Self.archiveDir() {
            try png.write(to: dir.appendingPathComponent("editor-expanded.png"))
        }
    }

    // MARK: - v0.26.0 多协议编辑器

    @Test("新建会话编辑器·Telnet/串口/RDP/VNC 页面渲染")
    func renderSessionEditorProtocols() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("termflow-editor-proto-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let db = try #require(try? AppDatabase.openDatabase(at: dir.appendingPathComponent("snap.sqlite").path),
                              "测试库打开失败")
        let appState = AppState(store: SessionStore(database: db))

        let cases: [(SessionProtocol, String, Int)] = [
            (.telnet, "editor-telnet.png", 760),
            (.serial, "editor-serial.png", 900),
            (.rdp, "editor-rdp.png", 980),
            (.vnc, "editor-vnc.png", 900),
        ]

        for (proto, fileName, height) in cases {
            var config = SessionConfig()
            config.proto = proto
            switch proto {
            case .telnet:
                config.name = "核心交换机 Console"
                config.host = "192.0.2.40"
                config.port = 23
                config.username = "admin"
            case .serial:
                config.name = "机房串口 Console"
                config.protoSettings.serialPath = "/dev/cu.usbserial-1420"
            case .rdp:
                config.name = "办公 Windows"
                config.host = "192.0.2.50"
                config.port = 3389
                config.username = "administrator"
                config.protoSettings.domain = "CORP"
            case .vnc:
                config.name = "测试机桌面"
                config.host = "192.0.2.60"
                config.port = 5900
            case .ssh:
                break
            }

            let model = SessionEditorModel(config: config, isNew: true)
            let png = try #require(
                renderViewPNG(
                    SessionEditorView(model: model, initiallyExpandedOptional: true)
                        .environmentObject(appState),
                    size: CGSize(width: 600, height: CGFloat(height))
                ),
                "\(proto.label) 编辑器渲染失败"
            )
            #expect(png.count > 20_000, "\(proto.label) 编辑器渲染应有实际内容（当前 \(png.count) 字节）")
            if let dir = Self.archiveDir() {
                try png.write(to: dir.appendingPathComponent(fileName))
            }
        }
    }

    // MARK: - v0.28.62 串口路径控件（可编辑输入 + 设备面板）

    @Test("串口路径控件·编辑器与设备面板（浅色/深色）")
    func renderSerialPortPicker() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("termflow-serial-picker-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let db = try #require(try? AppDatabase.openDatabase(at: dir.appendingPathComponent("snap.sqlite").path),
                              "测试库打开失败")
        let appState = AppState(store: SessionStore(database: db))

        var config = SessionConfig()
        config.proto = .serial
        config.name = "机房串口 Console"
        config.protoSettings.serialPath = "/dev/cu.usbserial-1420"
        let model = SessionEditorModel(config: config, isNew: true)

        // 编辑器：已保存路径当前不存在 → 状态行显示「未连接」
        for (scheme, suffix) in [(ColorScheme.light, "light"), (.dark, "dark")] {
            let png = try #require(
                renderViewPNG(
                    SessionEditorView(model: model)
                        .environmentObject(appState),
                    size: CGSize(width: 600, height: 900),
                    scheme: scheme
                ),
                "串口编辑器（\(suffix)）渲染失败"
            )
            #expect(png.count > 20_000, "串口编辑器（\(suffix)）渲染应有实际内容（当前 \(png.count) 字节）")
            if let dir = Self.archiveDir() {
                try png.write(to: dir.appendingPathComponent("editor-serial-\(suffix).png"))
            }
        }

        // 设备面板：节点名回退（无 VID/PID 时不显示 USB 标签）
        let devices = [
            SerialPortInfo(path: "/dev/cu.usbserial-0001", displayName: "usbserial-0001"),
            SerialPortInfo(path: "/dev/cu.usbmodem1234", displayName: "usbmodem1234"),
            SerialPortInfo(path: "/dev/cu.Bluetooth-Incoming-Port", displayName: "Bluetooth-Incoming-Port"),
        ]
        for (scheme, suffix) in [(ColorScheme.light, "light"), (.dark, "dark")] {
            let listPNG = try #require(
                renderViewPNG(
                    SerialPortDevicePanel(devices: devices, query: .constant(""),
                                          onRefresh: {}, onSelect: { _ in })
                        .background(TermFlowPalette.windowBackground)
                        .padding(12),
                    size: CGSize(width: 420, height: 230),
                    scheme: scheme
                ),
                "设备面板（\(suffix)）渲染失败"
            )
            #expect(listPNG.count > 8_000, "设备面板（\(suffix)）渲染应有实际内容（当前 \(listPNG.count) 字节）")
            if let dir = Self.archiveDir() {
                try listPNG.write(to: dir.appendingPathComponent("serial-port-list-\(suffix).png"))
            }

            let emptyPNG = try #require(
                renderViewPNG(
                    SerialPortDevicePanel(devices: [], query: .constant(""),
                                          onRefresh: {}, onSelect: { _ in })
                        .background(TermFlowPalette.windowBackground)
                        .padding(12),
                    size: CGSize(width: 420, height: 210),
                    scheme: scheme
                ),
                "设备面板空态（\(suffix)）渲染失败"
            )
            #expect(emptyPNG.count > 6_000, "设备面板空态（\(suffix)）渲染应有实际内容（当前 \(emptyPNG.count) 字节）")
            if let dir = Self.archiveDir() {
                try emptyPNG.write(to: dir.appendingPathComponent("serial-port-empty-\(suffix).png"))
            }
        }
    }

    // MARK: - v0.27 命令补全弹窗（P2）

    @Test("补全弹窗·候选列表离屏渲染（浅色/暗色 + 翻转态）")
    func renderCommandSuggestionPopup() throws {
        let engine = CommandSuggestionEngine.shared
        let candidates = CommandMatcher.candidates(for: "ls", in: engine.catalog, maxCount: 8)
        #expect(!candidates.isEmpty, "知识库应有 ls 候选")

        // 常规态（向下弹出）
        let controller = SuggestionController(engine: engine)
        controller.debugPresent(candidates: candidates,
                                anchor: CGPoint(x: 36, y: 130), flippedUp: false)
        let normal = try #require(
            renderViewPNG(CommandSuggestionPopup(controller: controller)
                            .frame(width: 460, height: 320)
                            .background(TermFlowPalette.terminalBackground),
                          size: CGSize(width: 460, height: 320)),
            "补全弹窗渲染失败"
        )
        #expect(normal.count > 10_000, "弹窗渲染应有实际内容（当前 \(normal.count) 字节）")
        if let dir = Self.archiveDir() {
            try normal.write(to: dir.appendingPathComponent("suggestion-popup.png"))
        }

        // 底部翻转态（光标贴近底部时向上）
        let flipped = SuggestionController(engine: engine)
        flipped.debugPresent(candidates: candidates,
                             anchor: CGPoint(x: 36, y: 240), flippedUp: true)
        let flippedPNG = try #require(
            renderViewPNG(CommandSuggestionPopup(controller: flipped)
                            .frame(width: 460, height: 320)
                            .background(TermFlowPalette.terminalBackground),
                          size: CGSize(width: 460, height: 320)),
            "翻转态渲染失败"
        )
        #expect(flippedPNG.count > 10_000)
        if let dir = Self.archiveDir() {
            try flippedPNG.write(to: dir.appendingPathComponent("suggestion-popup-flipped.png"))
        }
    }

    // MARK: - v0.27 远程候选弹窗（P5：路径/进程载荷）

    @Test("补全弹窗·网络候选离屏渲染（知识库·未验证徽标 + 网络模式 footer，v0.32.0）")
    func renderNetworkSuggestionPopup() throws {
        // 网络模式控制器：attach Raw 会话（network.cisco-ios）→ isNetworkMode
        var config = SessionConfig()
        config.proto = .telnet
        config.protoSettings.commandEnvironment = "network.cisco-ios"
        let session = MockRawSuggestionSession(config: config)
        let view = TermFlowTerminalView(
            frame: .zero,
            font: NSFont.monospacedSystemFont(ofSize: 12, weight: .regular),
            options: TerminalOptions.default)
        view.terminalDelegate = RawProbeDelegate()
        let controller = SuggestionController(engine: .shared)
        controller.attach(view: view, rawSession: session)
        #expect(controller.isNetworkMode)

        // 真实引擎候选（show 族 + enable 模式切换命令——徽标与高亮全覆盖）
        let engine = NetworkCLICompletionEngine(vendor: .cisco)
        let context = CommandContextParser.parse(line: "s", cursorOffset: 1)
        let candidates = engine.suggestions(for: context, cliMode: .userView)
        #expect(!candidates.isEmpty)
        #expect(candidates.allSatisfy { $0.sourceBadgeLabel == "知识库·未验证" })
        controller.debugPresent(candidates: candidates,
                                anchor: CGPoint(x: 36, y: 130), flippedUp: false)

        let png = try #require(
            renderViewPNG(CommandSuggestionPopup(controller: controller)
                            .frame(width: 460, height: 320)
                            .background(TermFlowPalette.terminalBackground),
                          size: CGSize(width: 460, height: 320)),
            "网络候选弹窗渲染失败"
        )
        #expect(png.count > 10_000, "网络候选渲染应有实际内容（当前 \(png.count) 字节）")
        if let dir = Self.archiveDir() {
            try png.write(to: dir.appendingPathComponent("suggestion-popup-network.png"))
        }
    }

    @Test("补全弹窗·远程候选离屏渲染（cd 路径 + kill 进程）")
    func renderRemoteSuggestionPopup() throws {
        let engine = CommandSuggestionEngine.shared

        // cd /etc/ 场景：路径候选（目录带尾 /，说明为「目录/文件」）
        let paths: [RemoteCandidate] = [
            .init(kind: .path, displayName: "hosts/", insertText: "/etc/hosts/", summary: "目录"),
            .init(kind: .path, displayName: "resolv.conf", insertText: "/etc/resolv.conf", summary: "文件"),
            .init(kind: .path, displayName: "sshd_config", insertText: "/etc/sshd_config", summary: "文件"),
        ]
        let pathCandidates = paths.map {
            SuggestionCandidate.makeRemote($0, token: "/etc/", parentCommand: "cd")
        }
        let pathController = SuggestionController(engine: engine)
        pathController.debugPresent(candidates: pathCandidates,
                                    anchor: CGPoint(x: 36, y: 130), flippedUp: false)
        let pathPNG = try #require(
            renderViewPNG(CommandSuggestionPopup(controller: pathController)
                            .frame(width: 460, height: 320)
                            .background(TermFlowPalette.terminalBackground),
                          size: CGSize(width: 460, height: 320)),
            "远程路径候选弹窗渲染失败"
        )
        #expect(pathPNG.count > 10_000, "路径候选渲染应有实际内容（当前 \(pathPNG.count) 字节）")
        if let dir = Self.archiveDir() {
            try pathPNG.write(to: dir.appendingPathComponent("suggestion-popup-remote-paths.png"))
        }

        // kill 场景：进程候选（PID + 命令名，填入 PID）
        let processes: [RemoteCandidate] = [
            .init(kind: .process, displayName: "142 sshd", insertText: "142", summary: "进程"),
            .init(kind: .process, displayName: "900 zsh", insertText: "900", summary: "进程"),
        ]
        let processCandidates = processes.map {
            SuggestionCandidate.makeRemote($0, token: "1", parentCommand: "kill")
        }
        let processController = SuggestionController(engine: engine)
        processController.debugPresent(candidates: processCandidates,
                                       anchor: CGPoint(x: 36, y: 130), flippedUp: false)
        let processPNG = try #require(
            renderViewPNG(CommandSuggestionPopup(controller: processController)
                            .frame(width: 460, height: 320)
                            .background(TermFlowPalette.terminalBackground),
                          size: CGSize(width: 460, height: 320)),
            "远程进程候选弹窗渲染失败"
        )
        #expect(processPNG.count > 10_000, "进程候选渲染应有实际内容（当前 \(processPNG.count) 字节）")
        if let dir = Self.archiveDir() {
            try processPNG.write(to: dir.appendingPathComponent("suggestion-popup-remote-process.png"))
        }
    }

    // MARK: - v0.27.3 弹窗挂载层级回归（overlay 误挂 EmptyView 宿主事故）

    /// v0.27.2 事故：删状态栏行重构时补全弹窗的 .overlay 被挪进 ZStack 内部、挂在
    /// stateOverlay 之后——.connected（及非恢复 .idle）时 stateOverlay 是 EmptyView（零
    /// 尺寸宿主），弹窗坐标系随之失效：控制器 isVisible=true、候选就绪，用户却看不到。
    /// 控制器层端到端测试全绿（只断言控制器状态），视图层挂载回归是单测盲区——本测试
    /// 离屏渲染整个终端格，用「弹窗可见/隐藏」两版像素差分定位弹窗实际落点：
    ///   修复形态：差分包围盒应从锚点 (36,130)+offset 附近开始（左上区域）；
    ///   回归形态：overlay 挂 EmptyView → 弹窗落在 pane 中心（差分 minX≈1/2 宽度）
    ///           或被整体吞掉（无差分）——两种形态都让断言失败。
    @Test("补全弹窗·终端格挂载层级回归（overlay 宿主必须是 pane 全域 ZStack）")
    func renderPanePopupAttachment() throws {
        // 隔离 AppState + 未启动会话：phase=.idle 且非恢复 → stateOverlay=EmptyView，
        // 与生产 .connected 态同宿主形态（v0.27.2 回归正是在 EmptyView 宿主下丢坐标）
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("termflow-pane-snap-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let db = try #require(try? AppDatabase.openDatabase(at: dir.appendingPathComponent("snap.sqlite").path),
                              "测试库打开失败")
        let appState = AppState(store: SessionStore(database: db))
        let session = TerminalSession(config: SessionConfig(), credentials: .password(""),
                                      hostKeyDecider: { _ in true })
        #expect(session.phase == .idle, "未启动会话应为 idle（stateOverlay=EmptyView 形态）")

        let engine = CommandSuggestionEngine.shared
        let candidates = CommandMatcher.candidates(for: "ls", in: engine.catalog, maxCount: 3)
        #expect(!candidates.isEmpty, "知识库应有 ls 候选")

        let size = CGSize(width: 460, height: 320)

        // 可见版：注入已呈现候选的控制器（锚点 (36,130) → 弹窗左上角应落在 (34,133) 附近）
        let visibleController = SuggestionController(engine: engine)
        visibleController.debugPresent(candidates: candidates,
                                        anchor: CGPoint(x: 36, y: 130), flippedUp: false)
        let visiblePNG = try #require(
            renderViewPNG(
                RealTerminalPane(session: session, appState: appState, suggestion: visibleController)
                    .frame(width: size.width, height: size.height),
                size: size
            ),
            "终端格（弹窗可见）离屏渲染失败"
        )

        // 隐藏版：同构布局、弹窗不可见 → 两版像素差分区域即弹窗实际渲染位置
        let hiddenController = SuggestionController(engine: engine)
        let hiddenPNG = try #require(
            renderViewPNG(
                RealTerminalPane(session: session, appState: appState, suggestion: hiddenController)
                    .frame(width: size.width, height: size.height),
                size: size
            ),
            "终端格（弹窗隐藏）离屏渲染失败"
        )

        let bbox = try #require(
            Self.pixelDiffBounds(visiblePNG, hiddenPNG),
            "可见/隐藏两版应有像素差异——弹窗被 EmptyView 宿主整体吞掉（挂载层级回归）"
        )
        // 修复形态：弹窗含阴影从 (22,121) 附近开始；回归形态（EmptyView 中心宿主）
        // 差分 minX 会落到 pane 中心（≈230+），或差分整体缺失
        #expect(bbox.minX < 80,
                "弹窗应在锚点 x≈34 附近渲染（差分 minX=\(bbox.minX)）——overlay 误挂非 pane 全域宿主")
        #expect(bbox.minY > 100 && bbox.minY < 175,
                "弹窗应在锚点 y≈133 附近渲染（差分 minY=\(bbox.minY)）")
        if let dir = Self.archiveDir() {
            try? visiblePNG.write(to: dir.appendingPathComponent("suggestion-pane-attachment.png"))
        }
    }

    /// 两张同尺寸 PNG 的差异像素包围盒（renderViewPNG 产物：8bit/4样本/非平面）。
    /// 弹窗区域大面积像素差异，无抗锯齿噪声顾虑；返回 nil 表示两图完全一致。
    private static func pixelDiffBounds(_ a: Data, _ b: Data) -> CGRect? {
        guard let repA = NSBitmapImageRep(data: a), let repB = NSBitmapImageRep(data: b) else { return nil }
        let width = repA.pixelsWide, height = repA.pixelsHigh
        guard width > 0, height > 0,
              width == repB.pixelsWide, height == repB.pixelsHigh,
              repA.bitsPerSample == 8, repA.samplesPerPixel == 4,
              repB.bitsPerSample == 8, repB.samplesPerPixel == 4,
              repA.isPlanar == false, repB.isPlanar == false,
              let dataA = repA.bitmapData, let dataB = repB.bitmapData else { return nil }
        let rowA = repA.bytesPerRow, rowB = repB.bytesPerRow
        var minX = Int.max, minY = Int.max, maxX = 0, maxY = 0
        var found = false
        for y in 0..<height {
            let rowOffA = y * rowA, rowOffB = y * rowB
            for x in 0..<width {
                let offA = rowOffA + x * 4, offB = rowOffB + x * 4
                if dataA[offA] != dataB[offB] || dataA[offA + 1] != dataB[offB + 1]
                    || dataA[offA + 2] != dataB[offB + 2] || dataA[offA + 3] != dataB[offB + 3] {
                    found = true
                    if x < minX { minX = x }
                    if x > maxX { maxX = x }
                    if y < minY { minY = y }
                    if y > maxY { maxY = y }
                }
            }
        }
        guard found else { return nil }
        return CGRect(x: minX, y: minY, width: maxX - minX + 1, height: maxY - minY + 1)
    }

    // MARK: - v0.28.0 会话导航新布局（分组树 + 服务器列表）

    /// 概览已移除（导航首项为会话）；会话导航 = 左栏分组树 + 中央服务器列表。
    /// 带分组数据渲染整窗：防概览复活 / 左栏分组结构 / 中央列表卡片三层回归。
    @Test("会话导航布局：左栏分组树 + 中央服务器列表（概览已移除）")
    func renderGroupedSessionHub() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("termflow-hub-snap-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let db = try #require(try? AppDatabase.openDatabase(at: dir.appendingPathComponent("snap.sqlite").path),
                              "测试库打开失败")
        let store = SessionStore(database: db)
        let appState = AppState(store: store)

        // 三组数据：两个真实分组 + 未分组（空 group）+ 收藏置顶 + 非 SSH 协议
        var energy = SessionConfig()
        energy.name = "能源·核心生产"
        energy.host = "192.0.2.10"
        energy.username = "root"
        energy.group = "能源行业"
        energy.note = "生产整改服务器"
        var energy2 = SessionConfig()
        energy2.name = "能源·备份库"
        energy2.host = "192.0.2.11"
        energy2.group = "能源行业"
        energy2.isFavorite = true
        var gov = SessionConfig()
        gov.name = "政务·等保测评"
        gov.host = "192.0.2.30"
        gov.group = "政务行业"
        var ungrouped = SessionConfig()
        ungrouped.name = "跳板机"
        ungrouped.host = "192.0.2.8"
        ungrouped.username = "ops"
        // v0.28.2：主机规格缓存（表格 CPU/内存列数据源；VNC 无缓存 → 如实显示「—」）
        ungrouped.cpuCores = 2
        ungrouped.memTotalBytes = 4_081_000_000
        ungrouped.hostSpecAt = Date()
        var vnc = SessionConfig()
        vnc.proto = .vnc
        vnc.name = "办公 Windows"
        vnc.host = "192.0.2.50"
        energy.cpuCores = 8
        energy.memTotalBytes = 16_000_000_000
        energy.hostSpecAt = Date()
        for config in [energy, energy2, gov, ungrouped, vnc] {
            store.upsert(config)
        }

        let png = try #require(
            renderViewPNG(
                MainWorkspaceView(
                    appState: appState,
                    sessionStore: store,
                    snippetStore: SnippetStore(database: db),
                    onNewSession: {},
                    onEditSession: { _ in }
                ),
                size: CGSize(width: 1280, height: 760)
            ),
            "会话导航整窗离屏渲染失败"
        )
        #expect(png.count > 50_000, "整窗渲染应有实际内容（当前 \(png.count) 字节）")
        if let dir = Self.archiveDir() {
            try? png.write(to: dir.appendingPathComponent("session-hub-grouped.png"))
        }
    }

    // MARK: - v0.28.1 连接过程弹窗 / 实时监控三 Tab

    /// 连接弹窗两个形态：进行中（步骤半绿半蓝 + 日志滚动区）与失败（红 X + 重试按钮）
    @Test("连接过程弹窗离屏渲染（进行中 + 失败两形态）")
    func renderConnectProgressOverlay() throws {
        var config = SessionConfig()
        config.name = "核心生产"
        config.host = "192.0.2.252"
        config.username = "root"

        // 进行中：推进到「启动 Shell」，3 行日志
        let connecting = TerminalSession(config: config, credentials: .password("x"),
                                         hostKeyDecider: { _ in true })
        connecting.debugInjectConnectTrace(step: .launchingShell, log: [
            ("连接开始 → 192.0.2.252:22", .info),
            ("TCP 连接与 SSH 协议协商中…", .info),
            ("SSH 连接建立，身份认证成功", .success),
            ("请求 PTY 并启动 Shell…", .info),
        ])
        let appState = try makeIsolatedAppState()
        let flow = appState.makeDebugConnectFlow(session: connecting)
        let connectingPNG = try #require(
            renderViewPNG(ConnectProgressOverlay(
                flow: flow, onAbort: {}, onDismiss: {}, onRetry: {}
            ).frame(width: 640, height: 360), size: CGSize(width: 640, height: 360)),
            "连接弹窗（进行中）渲染失败"
        )
        #expect(connectingPNG.count > 15_000, "连接弹窗应有实际内容（当前 \(connectingPNG.count)）")
        if let dir = Self.archiveDir() {
            try? connectingPNG.write(to: dir.appendingPathComponent("connect-progress.png"))
        }

        // 失败：红 X + 错误信息 + 重试按钮（phase 注入驱动失败分支）
        let failedSession = TerminalSession(config: config, credentials: .password("x"),
                                            hostKeyDecider: { _ in true })
        failedSession.debugInjectConnectTrace(step: .connecting, log: [
            ("连接开始 → 192.0.2.252:22", .info),
            ("连接失败：Connection refused", .failure),
        ], simulateFailed: "Connection refused（192.0.2.252:22）")
        // 失败态由 phase == .failed 驱动：经渲染观察桥注入（真实路径是 runLoop catch 分支）
        let failedFlow = appState.makeDebugConnectFlow(session: failedSession)
        let failedPNG = try #require(
            renderViewPNG(ConnectProgressOverlay(
                flow: failedFlow, onAbort: {}, onDismiss: {}, onRetry: {}
            ).frame(width: 640, height: 360), size: CGSize(width: 640, height: 360)),
            "连接弹窗（失败）渲染失败"
        )
        #expect(failedPNG.count > 15_000)
        if let dir = Self.archiveDir() {
            try? failedPNG.write(to: dir.appendingPathComponent("connect-progress-failed.png"))
        }
    }

    /// 实时监控三 Tab（v0.28.1：主机卡由 RealMonitorContent 承载，此处渲染 Tab 主体）
    @Test("实时监控三 Tab 离屏渲染（性能分段条/折线 + 进程列表 + 磁盘）")
    func renderRealtimeMonitorTabs() throws {
        let monitor = MonitorSession(config: SessionConfig(), credentials: .password("x"),
                                     hostKeyDecider: { _ in true })
        // 样例（口径与截图一致：在用 1.1G / 缓存 2.1G / 剩余 0.6G / Swap 0）
        var sample = MonitorSession.Metrics()
        sample.host.osName = "Ubuntu 22.04.4 LTS"
        sample.host.kernelRelease = "5.15.0-125-generic"
        sample.host.hostname = "0422454"
        sample.host.arch = "x86_64"
        sample.host.bootTime = "2026-01-21 16:55:30"
        sample.load1 = 0.52; sample.load5 = 0.58; sample.load15 = 0.59
        sample.cpuPercent = 3.2; sample.cpuCount = 8
        // 低占用可见性样例：1.9% / 2% / 0.4% / 8% / 25% / 61% / 84% / 100%
        sample.cpuCores = [1.9, 2, 0.4, 8, 25, 61, 84, 100]
        sample.uptimeSeconds = 2_516_500
        sample.memTotalBytes = 4_294_967_296
        sample.memUsedBytes = 1_182_000_000
        sample.memCachedBytes = 2_256_588_000
        sample.swapTotalBytes = 4_294_967_296
        sample.swapUsedBytes = 0
        sample.netRxRate = 3_000; sample.netTxRate = 10_200
        sample.netRxBytes = 123_456_789; sample.netTxBytes = 987_654_321
        sample.diskReadRate = 0; sample.diskWriteRate = 112_000
        sample.disks = [
            .init(mount: "/", device: "/dev/sda2", usedBytes: 10_090_000_000,
                  totalBytes: 37_700_000_000, percent: 26.8),
            .init(mount: "/data", device: "/dev/sdb1", usedBytes: 1_009_000_000_000,
                  totalBytes: 527_000_000_000_000, percent: 0.2),
        ]
        sample.processes = [
            .init(pid: 1, cpu: 0.0, mem: 0.2, command: "systemd"),
            .init(pid: 2_775_293, cpu: 0.2, mem: 0.1, command: "secAgent"),
            .init(pid: 1_302_038, cpu: 0.1, mem: 0.1, command: "sshd"),
        ]
        sample.processCount = 29
        monitor.debugInjectMetrics(
            sample,
            cpu: Array(0..<60).map { _ in Double.random(in: 2...6) },
            net: Array(0..<60).map { _ in (rx: Double.random(in: 1_000...5_000), tx: Double.random(in: 8_000...12_000)) },
            diskIO: Array(0..<60).map { _ in (read: Double.random(in: 0...2_000), write: Double.random(in: 0...180_000)) }
        )

        let perfPNG = try #require(
            renderViewPNG(RealPerformanceTab(monitor: monitor), size: CGSize(width: 340, height: 760)),
            "性能 Tab 渲染失败"
        )
        #expect(perfPNG.count > 15_000, "性能 Tab 应有实际内容（当前 \(perfPNG.count)）")
        let procPNG = try #require(
            renderViewPNG(RealProcessTab(monitor: monitor), size: CGSize(width: 340, height: 560)),
            "进程 Tab 渲染失败"
        )
        #expect(procPNG.count > 15_000, "进程 Tab 应有实际内容（当前 \(procPNG.count)）")
        let diskPNG = try #require(
            renderViewPNG(RealDiskTab(monitor: monitor), size: CGSize(width: 340, height: 620)),
            "磁盘 Tab 渲染失败"
        )
        #expect(diskPNG.count > 15_000, "磁盘 Tab 应有实际内容（当前 \(diskPNG.count)）")
        if let dir = Self.archiveDir() {
            try? perfPNG.write(to: dir.appendingPathComponent("monitor-tab-perf.png"))
            try? procPNG.write(to: dir.appendingPathComponent("monitor-tab-proc.png"))
            try? diskPNG.write(to: dir.appendingPathComponent("monitor-tab-disk.png"))
        }
    }

    private func makeIsolatedAppState() throws -> AppState {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("termflow-connect-snap-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let db = try #require(try? AppDatabase.openDatabase(at: dir.appendingPathComponent("snap.sqlite").path),
                              "测试库打开失败")
        return AppState(store: SessionStore(database: db))
    }

    /// v0.28.3 布局协作回归：窄窗下中央表格（12 列固定宽 ~1130）不得挤掉左栏/右栏
    /// ——修复方式为表格横向可滚（硬宽度不再向父级传播）。渲染 1024 窄窗整窗，
    /// 左栏分组树 + 中央表格必须共存；v0.28.4 起无已连接会话时右栏监控默认
    /// 不展示（只允许在有连接时展开），故此处为两栏形态，存档供人工核对。
    /// v0.28.4 同修复真实窗口下双轴 ScrollView 垂直居中导致的中央大片空白
    /// （minHeight ≥ 视口高顶部对齐），存档亦用于核对表格紧贴统计行。
    @Test("窄窗两栏共存回归（表格不挤左栏；右栏无连接不展示）")
    func renderNarrowWindowThreeColumns() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("termflow-narrow-snap-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let db = try #require(try? AppDatabase.openDatabase(at: dir.appendingPathComponent("snap.sqlite").path),
                              "测试库打开失败")
        let store = SessionStore(database: db)
        let appState = AppState(store: store)
        // v0.28.5：osName 覆盖多发行版 + RDP 推断 Windows + 未知（OS 图标回归数据）
        let osNames: [String?] = ["Ubuntu 22.04.4 LTS", nil, "CentOS Linux 7.9.2009", "Debian GNU/Linux 12"]
        let protos: [SessionProtocol] = [.ssh, .rdp, .ssh, .ssh]
        for (i, host) in ["192.0.2.101", "192.0.2.102", "192.0.2.103", "192.0.2.104"].enumerated() {
            var config = SessionConfig()
            config.name = "服务器 \(i + 1)"
            config.host = host
            config.username = "root"
            config.group = i % 2 == 0 ? "能源行业" : ""
            config.cpuCores = 2 * (i + 1)
            config.memTotalBytes = UInt64(4_000_000_000) * UInt64(i + 1)
            config.hostSpecAt = Date()
            config.osName = osNames[i]
            config.proto = protos[i]
            store.upsert(config)
        }

        let png = try #require(
            renderViewPNG(
                MainWorkspaceView(
                    appState: appState,
                    sessionStore: store,
                    snippetStore: SnippetStore(database: db),
                    onNewSession: {},
                    onEditSession: { _ in }
                ),
                size: CGSize(width: 1024, height: 680)
            ),
            "窄窗整窗渲染失败"
        )
        #expect(png.count > 50_000, "窄窗渲染应有实际内容（当前 \(png.count)）")
        if let dir = Self.archiveDir() {
            try? png.write(to: dir.appendingPathComponent("narrow-two-columns.png"))
        }
    }

    /// v0.28.7 操作列吸右 + v0.28.8 宽窗铺满回归：表格结构由双轴 ScrollView 拆为
    /// 「垂直滚动 + 横向滚动（前 12 列）+ 固定操作列（右 60pt）」。窄窗（上一测试）
    /// 下超宽列横向滚出画面但操作列恒可见；本测试渲染两种宽窗（1800 大屏 /
    /// 1440 常见宽窗）——v0.28.8 全列等比伸缩：可用宽超过基准宽时 11 列按富余
    /// 等比变宽恰好铺满到操作列，不出现集中于末列与操作列间的空白带（用户
    /// 截图反馈的「分割」）。存档供人工核对铺满/吸右/背景连续性。
    @Test("宽窗操作列吸右回归（全列可见时操作列收末尾）")
    func renderWideWindowActionColumn() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("termflow-wide-snap-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let db = try #require(try? AppDatabase.openDatabase(at: dir.appendingPathComponent("snap.sqlite").path),
                              "测试库打开失败")
        let store = SessionStore(database: db)
        let appState = AppState(store: store)
        let osNames: [String?] = ["Ubuntu 22.04.4 LTS", "Microsoft Windows Server 2019", "CentOS Linux 7.9.2009", "Debian GNU/Linux 12"]
        let protos: [SessionProtocol] = [.ssh, .rdp, .ssh, .ssh]
        for (i, host) in ["192.0.2.201", "192.0.2.202", "192.0.2.203", "192.0.2.204"].enumerated() {
            var config = SessionConfig()
            config.name = "宽窗服务器 \(i + 1)"
            config.host = host
            config.username = "root"
            config.group = i % 2 == 0 ? "能源行业" : "政务行业"
            config.cpuCores = 4 * (i + 1)
            config.memTotalBytes = UInt64(8_000_000_000) * UInt64(i + 1)
            config.hostSpecAt = Date()
            config.osName = osNames[i]
            config.proto = protos[i]
            config.note = "备注\(i + 1)"
            store.upsert(config)
        }

        // v0.28.8：两种宽窗形态——1800（大屏）与 1440（常见宽窗）均须铺满：
        // 全列等比伸缩后内容恰好到操作列，不出现集中于末列的空白带
        for (name, size) in [
            ("hub-wide-action-column", CGSize(width: 1800, height: 800)),
            ("hub-mid-action-column", CGSize(width: 1440, height: 760)),
        ] {
            let png = try #require(
                renderViewPNG(
                    MainWorkspaceView(
                        appState: appState,
                        sessionStore: store,
                        snippetStore: SnippetStore(database: db),
                        onNewSession: {},
                        onEditSession: { _ in }
                    ),
                    size: size
                ),
                "\(name) 整窗渲染失败"
            )
            #expect(png.count > 50_000, "\(name) 渲染应有实际内容（当前 \(png.count)）")
            if let dir = Self.archiveDir() {
                try? png.write(to: dir.appendingPathComponent("\(name).png"))
            }
        }
    }

    // MARK: - v0.28.9 传输中心浮层

    /// 传输中心空态渲染（无任何 SFTP 会话/任务）：核对标题区（图标+标题+统计+关闭）、
    /// 筛选标签行（全部/传输中/等待中/已完成/失败 + 倒序）、空态（文件夹图标+提示）、
    /// 底部统计（完成/失败/累计 + 清空历史）。任务行样式与 SFTP 浏览器队列一致
    /// （复用同一 TransferJob 模型），真实任务列表留待真机传文件验收。
    @Test("传输中心浮层空态渲染（标题/筛选/空态/底部统计）")
    func renderTransferCenterEmpty() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("termflow-tc-snap-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let db = try #require(try? AppDatabase.openDatabase(at: dir.appendingPathComponent("snap.sqlite").path),
                              "测试库打开失败")
        let appState = AppState(store: SessionStore(database: db))

        let png = try #require(
            renderViewPNG(
                TransferCenterView(appState: appState, onClose: {})
                    .background(TermFlowPalette.windowBackground)
                    .padding(20),
                size: CGSize(width: 760, height: 616)
            ),
            "传输中心空态渲染失败"
        )
        #expect(png.count > 15_000, "传输中心渲染应有实际内容（当前 \(png.count)）")
        if let dir = Self.archiveDir() {
            try? png.write(to: dir.appendingPathComponent("transfer-center-empty.png"))
        }
    }

    // MARK: - 标准分段控件

    @Test("标准分段控件离屏渲染（选中/未选/单项禁用/整体禁用 + 深浅色）")
    func renderStandardSegmentedControl() throws {
        struct Harness: View {
            var body: some View {
                VStack(alignment: .leading, spacing: 12) {
                    Text("常规")
                        .font(.system(size: 11))
                        .foregroundStyle(TermFlowPalette.textSecondary)
                    TermFlowStandardSegmentedPicker(
                        segments: [
                            TermFlowSegment(item: "enc", title: "加密", systemImage: "lock.fill"),
                            TermFlowSegment(item: "raw", title: "原始", systemImage: "doc"),
                            TermFlowSegment(item: "off", title: "关闭", systemImage: "xmark.circle")
                        ],
                        selection: .constant("enc")
                    )
                    Text("单项禁用")
                        .font(.system(size: 11))
                        .foregroundStyle(TermFlowPalette.textSecondary)
                    TermFlowStandardSegmentedPicker(
                        segments: [
                            TermFlowSegment(item: "single", title: "单屏", systemImage: "display"),
                            TermFlowSegment(item: "dual", title: "双屏", systemImage: "display.2"),
                            TermFlowSegment(item: "all", title: "全部", systemImage: "display.2",
                                            isEnabled: false)
                        ],
                        selection: .constant("single")
                    )
                    Text("整体禁用")
                        .font(.system(size: 11))
                        .foregroundStyle(TermFlowPalette.textSecondary)
                    TermFlowStandardSegmentedPicker(
                        segments: [
                            TermFlowSegment(item: "enc", title: "加密", systemImage: "lock.fill"),
                            TermFlowSegment(item: "raw", title: "原始", systemImage: "doc"),
                            TermFlowSegment(item: "off", title: "关闭", systemImage: "xmark.circle")
                        ],
                        selection: .constant("enc")
                    )
                    .disabled(true)
                    Text("窄栏（4 项 + 计数）")
                        .font(.system(size: 11))
                        .foregroundStyle(TermFlowPalette.textSecondary)
                    TermFlowStandardSegmentedPicker(
                        segments: [
                            TermFlowSegment(item: "all", title: "全部", badge: "12"),
                            TermFlowSegment(item: "term", title: "终端", badge: "3"),
                            TermFlowSegment(item: "rdp", title: "远程桌面", badge: "2"),
                            TermFlowSegment(item: "fav", title: "已收藏", badge: "0")
                        ],
                        selection: .constant("all")
                    )
                    .frame(width: 280)
                    Spacer(minLength: 0)
                }
                .padding(20)
                .frame(width: 380, height: 380)
                .background(TermFlowPalette.windowBackground)
            }
        }

        let light = try #require(renderViewPNG(Harness(),
                                              size: CGSize(width: 380, height: 380)),
                                 "标准分段浅色渲染失败")
        let dark = try #require(renderViewPNG(Harness(),
                                             size: CGSize(width: 380, height: 380),
                                             scheme: .dark),
                                "标准分段深色渲染失败")
        #expect(light.count > 8_000)
        #expect(dark.count > 8_000)
        if let dir = Self.archiveDir() {
            try? light.write(to: dir.appendingPathComponent("segmented-standard-light.png"))
            try? dark.write(to: dir.appendingPathComponent("segmented-standard-dark.png"))
        }
    }

    // MARK: - v0.28.5 操作系统品牌徽标（表格名称列图标）

    @Test("OS 品牌检测：osName 映射 + RDP 协议推断")
    func osBrandDetect() {
        // osName（/etc/os-release PRETTY_NAME）→ 品牌
        #expect(OSBrand.detect(osName: "Ubuntu 22.04.4 LTS", proto: .ssh) == .ubuntu)
        #expect(OSBrand.detect(osName: "ubuntu 24.04 LTS", proto: .ssh) == .ubuntu)       // 大小写不敏感
        #expect(OSBrand.detect(osName: "Debian GNU/Linux 12 (bookworm)", proto: .ssh) == .debian)
        #expect(OSBrand.detect(osName: "CentOS Linux 7.9.2009 (Core)", proto: .ssh) == .centos)
        #expect(OSBrand.detect(osName: "Red Hat Enterprise Linux Server 9.4", proto: .ssh) == .rhel)
        #expect(OSBrand.detect(osName: "Rocky Linux 9.4", proto: .ssh) == .rocky)
        #expect(OSBrand.detect(osName: "AlmaLinux 9.4", proto: .ssh) == .alma)
        #expect(OSBrand.detect(osName: "Fedora Linux 40", proto: .ssh) == .fedora)
        #expect(OSBrand.detect(osName: "openSUSE Leap 15.6", proto: .ssh) == .suse)
        #expect(OSBrand.detect(osName: "Arch Linux", proto: .ssh) == .arch)
        #expect(OSBrand.detect(osName: "Microsoft Windows Server 2019", proto: .ssh) == .windows)
        #expect(OSBrand.detect(osName: "macOS 15.2", proto: .ssh) == .macos)
        #expect(OSBrand.detect(osName: "Darwin Kernel Version 24", proto: .ssh) == .macos)
        #expect(OSBrand.detect(osName: "Gentoo Linux", proto: .ssh) == .linux)           // 未列发行版 → 通用 Linux

        // osName 未知 → 协议推断（RDP 基本只有 Windows 用）；SSH 未知 → unknown
        #expect(OSBrand.detect(osName: nil, proto: .rdp) == .windows)
        #expect(OSBrand.detect(osName: nil, proto: .vnc) == .unknown)
        #expect(OSBrand.detect(osName: nil, proto: .ssh) == .unknown)
        #expect(OSBrand.detect(osName: "", proto: .ssh) == .unknown)
    }

    @Test("OS 品牌徽标渲染（全系列条带 + 差异校验）")
    func renderOSBrandBadges() throws {
        // 全品牌横向条带（含名称标签），存档供人工核对形状与品牌色
        let strip = HStack(spacing: 14) {
            ForEach(Array(OSBrand.allCases.enumerated()), id: \.element) { _, brand in
                VStack(spacing: 6) {
                    OSBrandBadge(kind: brand)
                    Text(brand.rawValue)
                        .font(.system(size: 8, design: .monospaced))
                        .foregroundStyle(.black)
                }
            }
        }
        .padding(20)
        .background(.white)

        let png = try #require(
            renderViewPNG(strip, size: CGSize(width: 720, height: 90)),
            "OS 徽标条带渲染失败"
        )
        #expect(png.count > 5_000, "徽标条带应有实际内容（当前 \(png.count)）")
        if let dir = Self.archiveDir() {
            try? png.write(to: dir.appendingPathComponent("os-brand-badges.png"))
        }

        // 逐徽标渲染：非空且各不相同（颜色/形状差异即不同 PNG）
        var seen: [Data] = []
        for brand in OSBrand.allCases {
            let single = try #require(
                renderViewPNG(
                    OSBrandBadge(kind: brand).background(.white).padding(8),
                    size: CGSize(width: 44, height: 44)
                ),
                "\(brand.rawValue) 徽标渲染失败"
            )
            #expect(single.count > 200, "\(brand.rawValue) 徽标应有实际像素")
            for other in seen {
                #expect(single != other, "\(brand.rawValue) 徽标应与其他品牌可区分")
            }
            seen.append(single)
        }
    }

    // MARK: - v0.15.0 终端外观设置（v0.28.14 七分类形态回归）

    @Test("设置页离屏渲染（NavigationSplitView + 通用/关于/终端增强）")
    func renderTerminalSettings() throws {
        SettingsView.pendingSection = nil
        let generalPNG = try #require(
            renderViewPNG(SettingsView(), size: CGSize(width: 900, height: 680)),
            "设置页（通用）离屏渲染失败"
        )
        #expect(generalPNG.count > 20_000, "设置页渲染应有实际内容（当前 \(generalPNG.count) 字节）")

        SettingsView.pendingSection = .about
        let aboutPNG = try #require(
            renderViewPNG(SettingsView(), size: CGSize(width: 900, height: 680)),
            "设置页（关于）离屏渲染失败"
        )
        #expect(aboutPNG.count > 20_000, "关于页渲染应有实际内容（当前 \(aboutPNG.count) 字节）")
        #expect(generalPNG != aboutPNG, "切换分类后内容应不同")

        // v0.27 智能补全设置节（P6；v0.28.14 并入「终端增强」分类）
        SettingsView.pendingSection = .enhancements
        let enhancementsPNG = try #require(
            renderViewPNG(SettingsView(), size: CGSize(width: 900, height: 680)),
            "设置页（终端增强）离屏渲染失败"
        )
        #expect(enhancementsPNG.count > 20_000, "终端增强节渲染应有实际内容（当前 \(enhancementsPNG.count) 字节）")

        if let dir = Self.archiveDir() {
            try generalPNG.write(to: dir.appendingPathComponent("settings-general.png"))
            try aboutPNG.write(to: dir.appendingPathComponent("settings-about.png"))
            try enhancementsPNG.write(to: dir.appendingPathComponent("settings-enhancements.png"))
        }
    }

    // MARK: - v0.28.14 设置窗口 macOS 27 原生形态（七分类内容渲染）

    /// 新设置页七分类逐个离屏渲染存档（内容层）；窗口级真实截图（含标题栏与红绿灯）
    /// 走调试通道 TERMFLOW_SETTINGS_SNAPSHOT 实跑正式二进制——cacheDisplay 抓不到
    /// NSThemeFrame 层即红绿灯（v0.28.11 的验证缺口），内容回归仍在测试内完成。
    /// 断言：各分类非空、内容互异、深浅色确有差异。
    @Test("设置页七分类离屏渲染（内容互异 + 深浅色差异）")
    func renderSettingsWindowNative() throws {
        var seen: [Data] = []
        // v0.40.x：设置页合并为 7 个一级分区；二级分区只保留导航兼容，不再逐页截图。
        let sections = SettingsView.SettingsSection.navGroups.flatMap(\.items)
        for section in sections {
            SettingsView.pendingSection = section
            let png = try #require(
                renderViewPNG(
                    SettingsView().preferredColorScheme(.dark),
                    size: CGSize(width: 900, height: 680)
                ),
                "设置页（\(section.rawValue)）离屏渲染失败"
            )
            #expect(png.count > 20_000, "\(section.rawValue)渲染应有实际内容（当前 \(png.count) 字节）")
            for other in seen {
                #expect(png != other, "\(section.rawValue)应与其他分类内容可区分")
            }
            seen.append(png)
            if let dir = Self.archiveDir() {
                try png.write(to: dir.appendingPathComponent("settings-new-\(section.key).png"))
            }
        }

        // 浅色 vs 深色（同一分类）确有差异
        SettingsView.pendingSection = .general
        let lightPNG = try #require(
            renderViewPNG(SettingsView().preferredColorScheme(.light), size: CGSize(width: 900, height: 680)),
            "设置页（通用·浅色）离屏渲染失败"
        )
        let darkGeneral = try #require(seen.first, "通用分类渲染缺失")
        #expect(lightPNG != darkGeneral, "深浅色应产出不同渲染")
        if let dir = Self.archiveDir() {
            try lightPNG.write(to: dir.appendingPathComponent("settings-new-general-light.png"))
        }
        SettingsView.pendingSection = nil
    }

    // MARK: - v0.28.64 命令管理与快捷命令栏

    @Test("命令管理与底部快捷栏离屏渲染")
    func renderCommandManager() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("termflow-command-snap-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let db = try #require(try? AppDatabase.openDatabase(at: dir.appendingPathComponent("snap.sqlite").path),
                              "测试库打开失败")
        let store = SnippetStore(database: db)
        let appState = AppState(store: SessionStore(database: db))

        let samples: [(String, String, String, String, Bool)] = [
            ("服务状态", "systemctl status nginx", "查看 nginx 运行状态", "运维", true),
            ("docker ps", "docker ps --format 'table {{.Names}}\\t{{.Status}}'", "列出运行中的容器", "运维", true),
            ("free -h", "free -h", "内存使用情况", "监控", true),
            ("磁盘使用", "df -h", "查看各分区占用", "监控", true),
            ("端口监听", "ss -lntp", "查看本地监听端口", "网络", true),
            ("发布到生产", "./deploy.sh production", "执行生产发布脚本", "部署", false),
        ]
        for (name, content, note, category, quick) in samples {
            var snippet = Snippet(name: name, content: content, note: note)
            snippet.category = category
            snippet.showInQuickBar = quick
            store.upsert(snippet)
        }

        // 命令管理已收敛到「设置 › 终端与命令 › 快捷命令」；渲染该设置页分区
        let center = try #require(
            renderViewPNG(
                QuickCommandsSettingsPane(),
                size: CGSize(width: 900, height: 1200)
            ),
            "快捷命令设置页离屏渲染失败"
        )
        #expect(center.count > 20_000, "快捷命令设置页应有实际内容")
        if let dir = Self.archiveDir() {
            try center.write(to: dir.appendingPathComponent("settings-quick-commands.png"))
        }

        // 命令补全设置页（纯行为配置）
        let completionPane = try #require(
            renderViewPNG(
                CommandCompletionSettingsPane(),
                size: CGSize(width: 900, height: 1000)
            ),
            "命令补全设置页离屏渲染失败"
        )
        #expect(completionPane.count > 15_000, "命令补全设置页应有实际内容")
        if let dir = Self.archiveDir() {
            try completionPane.write(to: dir.appendingPathComponent("settings-command-completion.png"))
        }

        // v0.36.0：横向 chips 已改为「快捷命令」单一入口（面板另行渲染）
        let bar = try #require(
            renderViewPNG(
                CommandQuickBar(appState: appState, onManage: {}, onOpenPanel: {}),
                size: CGSize(width: 900, height: 40)
            ),
            "快捷命令入口离屏渲染失败"
        )
        #expect(bar.count > 2_000, "快捷命令入口应有实际内容（单一入口 PNG 比旧 chips 栏小，当前 \(bar.count) 字节）")
        if let dir = Self.archiveDir() {
            try bar.write(to: dir.appendingPathComponent("command-quickbar.png"))
        }

        if let sample = store.snippets.first {
            let editor = try #require(
                renderViewPNG(CommandEditorView(store: store, snippet: sample),
                              size: CGSize(width: 480, height: 560)),
                "命令编辑表单离屏渲染失败"
            )
            #expect(editor.count > 12_000, "命令编辑表单应有实际内容")
            if let dir = Self.archiveDir() {
                try editor.write(to: dir.appendingPathComponent("command-editor.png"))
            }
        }
    }

    // MARK: - v0.28.67 命令管理（命令补全）

    @Test("补全命令设置页内嵌管理：频次/加成/置顶/加锁/自定义命令")
    func renderCommandCompletionManager() throws {
        let suite = "termflow.completion.snapshot.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = CommandCompletionStore.makeForTesting(
            builtins: CommandSpecRepository.loadBuiltins(), defaults: defaults)

        for (name, times) in [("ls", 3), ("docker", 12), ("git", 8), ("journalctl", 2)] {
            for _ in 0..<times { store.recordUsage(name) }
        }
        store.setBoost("journalctl", to: 6)
        store.togglePinned("git")
        store.toggleLocked("docker")
        try store.upsertCustom(CustomCompletionCommand(command: "kubectl get pods -A",
                                                       note: "查看全部 Pod"))
        try store.upsertCustom(CustomCompletionCommand(command: "systemctl restart nginx",
                                                       note: "重启 nginx"))

        // B6：补全命令管理已内嵌到「设置 › 终端与命令 › 命令补全」，
        // 不再存在独立窗口；快照直接渲染该设置分区（含行为配置 + 命令管理）。
        let size = CGSize(width: 820, height: 900)
        let light = try #require(
            renderViewPNG(CommandCompletionSettingsPane(store: store).preferredColorScheme(.light),
                          size: size),
            "补全命令设置页（浅色）离屏渲染失败"
        )
        let dark = try #require(
            renderViewPNG(CommandCompletionSettingsPane(store: store).preferredColorScheme(.dark),
                          size: size),
            "补全命令设置页（深色）离屏渲染失败"
        )
        #expect(light.count > 20_000, "补全命令设置页渲染应有实际内容（当前 \(light.count) 字节）")
        #expect(light != dark, "深浅色应产出不同渲染")

        if let dir = Self.archiveDir() {
            try light.write(to: dir.appendingPathComponent("settings-command-completion-managed-light.png"))
            try dark.write(to: dir.appendingPathComponent("settings-command-completion-managed-dark.png"))
        }
    }

    // MARK: - v0.28.63 会话批量操作面板

    @Test("会话批量操作面板离屏渲染（连接/修改凭据/批量删除）")
    func renderSessionBatchSheet() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("termflow-batch-snap-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let db = try #require(try? AppDatabase.openDatabase(at: dir.appendingPathComponent("snap.sqlite").path),
                              "测试库打开失败")
        let store = SessionStore(database: db)
        let appState = AppState(store: store)

        var ssh1 = SessionConfig()
        ssh1.name = "192.0.2.240"
        ssh1.host = "192.0.2.240"
        ssh1.username = "root"
        var ssh2 = SessionConfig()
        ssh2.name = "192.0.2.252"
        ssh2.host = "192.0.2.252"
        ssh2.username = "root"
        var rdp = SessionConfig()
        rdp.proto = .rdp
        rdp.name = "192.0.2.122"
        rdp.host = "192.0.2.122"
        rdp.port = 3389
        rdp.username = "administrator"
        for config in [ssh1, ssh2, rdp] { store.upsert(config) }

        let cases: [(SessionBatchSheet.Mode, String)] = [
            (.connect, "batch-connect.png"),
            (.credentials, "batch-credentials.png"),
            (.delete, "batch-delete.png"),
        ]
        for (mode, fileName) in cases {
            let png = try #require(
                renderViewPNG(
                    SessionBatchSheet(configs: store.sessions, appState: appState,
                                      onClose: {}, onFinish: {},
                                      initialMode: mode),
                    size: CGSize(width: 640, height: 660)
                ),
                "批量操作（\(mode.label)）离屏渲染失败"
            )
            #expect(png.count > 20_000, "批量操作（\(mode.label)）应有实际内容（当前 \(png.count) 字节）")
            if let dir = Self.archiveDir() {
                try png.write(to: dir.appendingPathComponent(fileName))
            }
        }
    }

    // MARK: - v0.28.12 RDP 原生认证卡（P1）

    /// RDP 认证卡四形态渲染：表单（深/浅色）、错误回执、连接中 Loading。
    /// 样式对齐需求 §2.2（居中卡片：图标+标题+服务器地址/用户名/域(折叠)/密码/
    /// 记住凭据/取消+连接）；错误卡按 P0 退出分类文案（需求 §3.4）。
    @Test("RDP 认证卡渲染（表单深浅色 + 错误 + 连接中）")
    func renderRDPAuthenticationCard() throws {
        _ = NSApplication.shared
        // v0.28.16：卡片改为跟随应用外观设置——钉住「跟随系统」确保外层注入生效（确定性），
        // 避免宿主环境预设浅/深时内外偏好冲突导致深浅断言失效
        let savedAppearance = TerminalSettings.shared.appearance
        defer { TerminalSettings.shared.appearance = savedAppearance }
        TerminalSettings.shared.appearance = "system"

        func authCardModel() -> RDPAuthFormModel {
            var config = SessionConfig()
            config.name = "渲染机"
            config.host = "192.0.2.4"
            config.port = 3389
            config.username = "Administrator"
            config.proto = .rdp
            return RDPAuthFormModel(config: config, savedCredentialExists: false)
        }

        func card(_ model: RDPAuthFormModel, scheme: ColorScheme) -> some View {
            RDPAuthenticationView(model: model, onSubmit: {}, onCancel: {})
                .background(TermFlowPalette.windowBackground)
                .preferredColorScheme(scheme)
                .padding(20)
        }

        // 表单 · 深色（默认色）
        let formDark = try #require(
            renderViewPNG(card(authCardModel(), scheme: .dark), size: CGSize(width: 500, height: 460)),
            "认证卡（表单·深色）渲染失败"
        )
        #expect(formDark.count > 15_000, "表单深色渲染应有实际内容（当前 \(formDark.count)）")

        // 表单 · 浅色
        let formLight = try #require(
            renderViewPNG(card(authCardModel(), scheme: .light), size: CGSize(width: 500, height: 460)),
            "认证卡（表单·浅色）渲染失败"
        )
        #expect(formLight.count > 15_000, "表单浅色渲染应有实际内容（当前 \(formLight.count)）")
        #expect(formDark != formLight, "深浅色应产出不同渲染")

        // 错误回执（凭据被拒）
        let errorModel = RDPAuthFormModel(
            config: {
                var config = SessionConfig()
                config.host = "192.0.2.4"
                config.port = 3389
                config.username = "Administrator"
                config.proto = .rdp
                return config
            }(),
            savedCredentialExists: false,
            initialOutcome: .credentialsRejected
        )
        let errorPNG = try #require(
            renderViewPNG(card(errorModel, scheme: .dark), size: CGSize(width: 500, height: 460)),
            "认证卡（错误）渲染失败"
        )
        #expect(errorPNG != formDark, "错误态应与表单态不同")

        // 连接中 Loading
        let connectingModel = authCardModel()
        connectingModel.phase = .connecting
        let connectingPNG = try #require(
            renderViewPNG(card(connectingModel, scheme: .dark), size: CGSize(width: 500, height: 460)),
            "认证卡（连接中）渲染失败"
        )
        #expect(connectingPNG != formDark, "Loading 态应与表单态不同")

        if let dir = Self.archiveDir() {
            try formDark.write(to: dir.appendingPathComponent("rdp-auth-form-dark.png"))
            try formLight.write(to: dir.appendingPathComponent("rdp-auth-form-light.png"))
            try errorPNG.write(to: dir.appendingPathComponent("rdp-auth-error.png"))
            try connectingPNG.write(to: dir.appendingPathComponent("rdp-auth-connecting.png"))
        }
    }

    // MARK: - v0.28.13 RDP 证书确认卡 + 重认证卡（P2）

    /// P2 新增两类卡片渲染：证书确认卡（§3.5 六字段：服务器地址/主体/颁发者/有效期/
    /// 指纹/验证失败原因；首连信任与变更警告两态、深浅色）与 askpass 重认证卡
    /// （§7.3：标注请求来源、隐藏记住凭据）。证书数据用 openssl 自签名夹具
    /// （CN=p2-test-cert），存档供人工核对。
    @Test("RDP 证书确认卡渲染（首连深浅色 + 变更警告）与重认证卡")
    func renderRDPCertificateAndReauthCards() throws {
        _ = NSApplication.shared
        // v0.28.16：同认证卡——钉住「跟随系统」确保外层注入生效（确定性）
        let savedAppearance = TerminalSettings.shared.appearance
        defer { TerminalSettings.shared.appearance = savedAppearance }
        TerminalSettings.shared.appearance = "system"

        let cert = try #require(
            RDPServerCertificate(pemData: RDPAuthP2Fixtures.fixturePEMData),
            "夹具证书应可解析"
        )

        func certCard(_ model: RDPCertCardModel, scheme: ColorScheme) -> some View {
            RDPCertificateView(model: model, onTrust: {}, onDeny: {})
                .background(TermFlowPalette.windowBackground)
                .preferredColorScheme(scheme)
                .padding(20)
        }

        // 首连信任 · 深色
        let firstUseDark = try #require(
            renderViewPNG(certCard(
                RDPCertCardModel(mode: .firstUse, hostDisplay: "192.0.2.4:3389", cert: cert),
                scheme: .dark), size: CGSize(width: 500, height: 560)),
            "证书卡（首连·深色）渲染失败"
        )
        #expect(firstUseDark.count > 15_000, "首连深色渲染应有实际内容（当前 \(firstUseDark.count)）")

        // 首连信任 · 浅色
        let firstUseLight = try #require(
            renderViewPNG(certCard(
                RDPCertCardModel(mode: .firstUse, hostDisplay: "192.0.2.4:3389", cert: cert),
                scheme: .light), size: CGSize(width: 500, height: 560)),
            "证书卡（首连·浅色）渲染失败"
        )
        #expect(firstUseLight != firstUseDark, "深浅色应产出不同渲染")

        // 变更警告（含旧/新指纹对比块 + 中止语义）
        let changedPNG = try #require(
            renderViewPNG(certCard(
                RDPCertCardModel(mode: .changed(oldFingerprint: "aabbccddeeff00112233"),
                                  hostDisplay: "192.0.2.4:3389", cert: cert),
                scheme: .dark), size: CGSize(width: 500, height: 620)),
            "证书卡（变更警告）渲染失败"
        )
        #expect(changedPNG != firstUseDark, "变更态应与首连态不同")

        // askpass 重认证卡（§7.3：来源标注 + 不保存凭据说明）
        var config = SessionConfig()
        config.host = "192.0.2.4"
        config.port = 3389
        config.username = "Administrator"
        config.proto = .rdp
        let reauthModel = RDPAuthFormModel(config: config, savedCredentialExists: false,
                                           reauthTarget: "gw.example.com")
        let reauthPNG = try #require(
            renderViewPNG(
                RDPAuthenticationView(model: reauthModel, onSubmit: {}, onCancel: {})
                    .background(TermFlowPalette.windowBackground)
                    .preferredColorScheme(.dark)
                    .padding(20),
                size: CGSize(width: 500, height: 460)),
            "重认证卡渲染失败"
        )
        #expect(reauthPNG.count > 15_000, "重认证卡渲染应有实际内容")

        if let dir = Self.archiveDir() {
            try firstUseDark.write(to: dir.appendingPathComponent("rdp-cert-firstuse-dark.png"))
            try firstUseLight.write(to: dir.appendingPathComponent("rdp-cert-firstuse-light.png"))
            try changedPNG.write(to: dir.appendingPathComponent("rdp-cert-changed.png"))
            try reauthPNG.write(to: dir.appendingPathComponent("rdp-auth-reauth.png"))
        }
    }

    // MARK: - v0.28.16 RDP 卡片外观跟随应用设置（用户反馈：全局浅色时认证卡误呈深色）

    /// 认证卡/证书卡为独立 NSWindow，修复前 `.preferredColorScheme(nil)` 跟随
    /// **系统**外观（系统深色 + 应用浅色 → 卡片深色）；修复后跟随 TermFlow 外观
    /// 设置（与主窗/设置页/SFTP 一致）。断言含方向性：设置浅色时平均亮度应显著
    /// 高于设置深色（卡片背景为大面 TermFlowPalette.windowBackground 动态色）。
    @Test("RDP 认证卡/证书卡外观跟随应用外观设置（v0.28.16 修复回归）")
    func renderRDPCardsFollowAppAppearance() throws {
        _ = NSApplication.shared
        let settings = TerminalSettings.shared
        let saved = settings.appearance
        defer { settings.appearance = saved }

        func authCard() -> some View {
            var config = SessionConfig()
            config.host = "192.0.2.4"
            config.port = 3389
            config.username = "Administrator"
            config.proto = .rdp
            let model = RDPAuthFormModel(config: config, savedCredentialExists: false)
            return RDPAuthenticationView(model: model, onSubmit: {}, onCancel: {})
                .background(TermFlowPalette.windowBackground)
                .padding(20)
        }

        settings.appearance = "light"
        let authLight = try #require(
            renderViewPNG(authCard(), size: CGSize(width: 500, height: 460)),
            "认证卡（应用浅色）渲染失败"
        )
        settings.appearance = "dark"
        let authDark = try #require(
            renderViewPNG(authCard(), size: CGSize(width: 500, height: 460)),
            "认证卡（应用深色）渲染失败"
        )
        #expect(authLight != authDark, "应用外观浅色/深色应产出不同渲染（跟随未生效则完全一致）")
        let lightLum = try #require(Self.meanLuminance(of: authLight), "浅色渲染应可解码")
        let darkLum = try #require(Self.meanLuminance(of: authDark), "深色渲染应可解码")
        #expect(lightLum > darkLum + 40,
                "应用浅色平均亮度应显著高于深色（当前 \(lightLum) vs \(darkLum)）")

        // 证书卡同窗口形态，一并验证跟随
        let cert = try #require(
            RDPServerCertificate(pemData: RDPAuthP2Fixtures.fixturePEMData),
            "夹具证书应可解析"
        )
        func certCard() -> some View {
            RDPCertificateView(
                model: RDPCertCardModel(mode: .firstUse, hostDisplay: "192.0.2.4:3389", cert: cert),
                onTrust: {}, onDeny: {}
            )
            .background(TermFlowPalette.windowBackground)
            .padding(20)
        }
        settings.appearance = "light"
        let certLight = try #require(
            renderViewPNG(certCard(), size: CGSize(width: 500, height: 560)),
            "证书卡（应用浅色）渲染失败"
        )
        settings.appearance = "dark"
        let certDark = try #require(
            renderViewPNG(certCard(), size: CGSize(width: 500, height: 560)),
            "证书卡（应用深色）渲染失败"
        )
        #expect(certLight != certDark, "证书卡应跟随应用外观设置")

        if let dir = Self.archiveDir() {
            try authLight.write(to: dir.appendingPathComponent("rdp-auth-follow-light.png"))
            try authDark.write(to: dir.appendingPathComponent("rdp-auth-follow-dark.png"))
            try certLight.write(to: dir.appendingPathComponent("rdp-cert-follow-light.png"))
        }
    }

    // MARK: - v0.13.0 双栏快照

    /// 真实 SFTP 连接下的双栏窗口离屏渲染：验证左右栏、传输队列与工具栏布局可正常绘制，
    /// 并输出 `.temp/ui-verify/render-sftp-dual.png` 供人工比对。
    @Test("SFTP 浏览器窗口离屏渲染（真实连接 + 双栏 + 队列）")
    func renderSFTPDualPane() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("termflow-dual-snap-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try "deploy notes".data(using: .utf8)!.write(to: root.appendingPathComponent("README.md"))
        try String(repeating: "log", count: 500).data(using: .utf8)!.write(to: root.appendingPathComponent("app.log"))
        try FileManager.default.createDirectory(at: root.appendingPathComponent("releases"), withIntermediateDirectories: true)

        let hostKey = Curve25519.Signing.PrivateKey()
        let port = 27000 + Int.random(in: 0...2000)
        let server = try await SSHServer.host(
            host: "127.0.0.1",
            port: port,
            hostKeys: [NIOSSHPrivateKey(ed25519Key: hostKey)],
            authenticationDelegate: MockAuth(username: "tester", password: "s3cret")
        )
        server.enableSFTP(withDelegate: FileSystemSFTPDelegate(root: root))

        var config = SessionConfig()
        config.name = "双栏渲染机"
        config.host = "127.0.0.1"
        config.port = port
        config.username = "tester"
        let session = SFTPSession(config: config, credentials: .password("s3cret"), hostKeyDecider: { _ in true })
        session.connect()

        let start = Date()
        while Date().timeIntervalSince(start) < 10 {
            if session.phase == .connected, !session.entries.isEmpty { break }
            try? await Task.sleep(for: .milliseconds(50))
        }
        #expect(session.phase == .connected, "双栏渲染需先建立真实连接")

        let png = try #require(
            renderViewPNG(DualPaneContent(session: session), size: CGSize(width: 1100, height: 660)),
            "SFTP 浏览器窗口离屏渲染失败"
        )
        #expect(png.count > 20_000, "双栏渲染应有实际内容（当前 \(png.count) 字节）")
        if let dir = Self.archiveDir() {
            try png.write(to: dir.appendingPathComponent("render-sftp-dual.png"))
        }

        session.disconnect()
        nonisolated(unsafe) let s = server
        try? await s.close()
    }

    /// 图标视图离屏渲染：真机反馈「切到图标模式后本地栏空白 / 滑不动 / 选不中」，
    /// 这里先把渲染侧的确定性证据固定下来（视图模式按左右栏持久化，故直接注入偏好后渲染）。
    @Test("SFTP 浏览器图标模式离屏渲染（左右栏均为图标）")
    func renderSFTPDualPaneIconMode() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("termflow-icon-snap-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for name in ["README.md", "app.log", "deploy.sh", "notes.txt"] {
            try name.data(using: .utf8)!.write(to: root.appendingPathComponent(name))
        }
        try FileManager.default.createDirectory(at: root.appendingPathComponent("releases"),
                                                withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("空目录"),
                                                withIntermediateDirectories: true)

        // 视图模式是持久化偏好（FilePaneSettings）：注入 icon，测后完整还原
        let defaults = UserDefaults.standard
        let leftKey = "tf.workspace.left.display"
        let rightKey = "tf.workspace.right.display"
        let savedLeft = defaults.data(forKey: leftKey)
        let savedRight = defaults.data(forKey: rightKey)
        defer {
            if let savedLeft { defaults.set(savedLeft, forKey: leftKey) }
            else { defaults.removeObject(forKey: leftKey) }
            if let savedRight { defaults.set(savedRight, forKey: rightKey) }
            else { defaults.removeObject(forKey: rightKey) }
        }
        var icon = FilePaneSettings()
        icon.viewMode = .icon
        icon.save(side: "left")
        icon.save(side: "right")

        let hostKey = Curve25519.Signing.PrivateKey()
        let port = 29000 + Int.random(in: 0...2000)
        let server = try await SSHServer.host(
            host: "127.0.0.1",
            port: port,
            hostKeys: [NIOSSHPrivateKey(ed25519Key: hostKey)],
            authenticationDelegate: MockAuth(username: "tester", password: "s3cret")
        )
        server.enableSFTP(withDelegate: FileSystemSFTPDelegate(root: root))

        var config = SessionConfig()
        config.name = "图标模式渲染机"
        config.host = "127.0.0.1"
        config.port = port
        config.username = "tester"
        let session = SFTPSession(config: config, credentials: .password("s3cret"), hostKeyDecider: { _ in true })
        session.connect()

        let start = Date()
        while Date().timeIntervalSince(start) < 10 {
            if session.phase == .connected, !session.entries.isEmpty { break }
            try? await Task.sleep(for: .milliseconds(50))
        }
        #expect(session.phase == .connected, "图标模式渲染需先建立真实连接")

        let size = CGSize(width: 1100, height: 660)
        let iconPNG = try #require(renderViewPNG(DualPaneContent(session: session), size: size),
                                   "图标模式离屏渲染失败")
        #expect(iconPNG.count > 15_000, "图标模式渲染应有实际内容（当前 \(iconPNG.count) 字节）")

        icon.viewMode = .list
        icon.save(side: "left")
        icon.save(side: "right")
        let listPNG = try #require(renderViewPNG(DualPaneContent(session: session), size: size),
                                   "列表模式离屏渲染失败")
        #expect(iconPNG != listPNG, "图标与列表两种模式应渲染出不同结果（视图模式未生效？）")

        if let dir = Self.archiveDir() {
            try iconPNG.write(to: dir.appendingPathComponent("render-sftp-dual-icon.png"))
            try listPNG.write(to: dir.appendingPathComponent("render-sftp-dual-list.png"))
        }

        session.disconnect()
        nonisolated(unsafe) let s = server
        try? await s.close()
    }

    @Test("广播文件向导第一步离屏渲染")
    func renderFileBroadcastPicker() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("termflow-broadcast-snap-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dbPath = dir.appendingPathComponent("snap.sqlite").path
        let db = try #require(try? AppDatabase.openDatabase(at: dbPath), "测试库打开失败")
        let store = SessionStore(database: db)
        let appState = AppState(store: store)

        let size = CGSize(width: 920, height: 620)
        let light = try #require(
            renderViewPNG(FileBroadcastView(appState: appState, store: store)
                .preferredColorScheme(.light), size: size),
            "广播文件向导（浅色）渲染失败"
        )
        let dark = try #require(
            renderViewPNG(FileBroadcastView(appState: appState, store: store)
                .preferredColorScheme(.dark), size: size),
            "广播文件向导（深色）渲染失败"
        )
        #expect(light.count > 10_000, "应有实际内容（当前 \(light.count) 字节）")
        #expect(light != dark, "深浅色应产出不同渲染")
        if let dir = Self.archiveDir() {
            try? light.write(to: dir.appendingPathComponent("file-broadcast-light.png"))
            try? dark.write(to: dir.appendingPathComponent("file-broadcast-dark.png"))
        }
    }

    @Test("会话行展开详情离屏渲染")
    func renderSessionRowExpanded() throws {
        var config = SessionConfig()
        config.name = "192.0.2.252"
        config.host = "192.0.2.252"
        config.username = "root"
        config.proto = .ssh

        let row = SessionConfigRow(
            config: config, isOnline: true, isExpanded: true,
            onSelect: {}, onToggleDetails: {}, onConnect: {},
            onOpenNewTerminal: {}, onNewSession: {},
            onEdit: {}, onDuplicate: {}, onDelete: {}, onToggleFavorite: {}
        )
        .frame(width: 280)
        .background(TermFlowPalette.panelBackground)

        let png = try #require(
            renderViewPNG(row, size: CGSize(width: 280, height: 190)),
            "会话行展开卡渲染失败"
        )
        #expect(png.count > 5_000, "应有实际内容（当前 \(png.count) 字节）")
        if let dir = Self.archiveDir() {
            try? png.write(to: dir.appendingPathComponent("session-row-expanded.png"))
        }
    }

    // MARK: - TermFlow Design System v1.1 · Phase 4 外观与可访问性

    @Test("共享控件矩阵（Light/Dark、高对比度与 Accent PNG 存档）")
    func renderControlSystemMatrix() throws {
        let defaults = UserDefaults.standard
        let savedAccent = defaults.object(forKey: "app.accent")
        defer {
            if let savedAccent {
                defaults.set(savedAccent, forKey: "app.accent")
            } else {
                defaults.removeObject(forKey: "app.accent")
            }
        }

        func gallery(scheme: ColorScheme) -> some View {
            VStack(alignment: .leading, spacing: 18) {
                HStack(spacing: 10) {
                    TermFlowPrimaryButton("连接", systemImage: "network") {}
                    Button("取消") {}
                        .buttonStyle(.bordered)
                        .controlSize(.regular)
                    Button("删除", role: .destructive) {}
                        .buttonStyle(.bordered)
                        .controlSize(.regular)
                    TermFlowPrimaryButton("不可用") {}
                        .disabled(true)
                }

                HStack(spacing: 10) {
                    TermFlowSearchField("搜索主机、用户或分组…", text: .constant(""), width: 220)
                    TermFlowSearchField("搜索当前目录", text: .constant("nginx.conf"))
                    TermFlowSecondaryButton("按名称排列", systemImage: "arrow.up") {}
                    TermFlowMenuLabel(title: "位置")
                        .frame(width: 108)
                }

                HStack(spacing: 10) {
                    TermFlowIconButton(systemImage: "arrow.clockwise", help: "刷新") {}
                    TermFlowIconButton(systemImage: "square.split.2x1", isActive: true, help: "分屏") {}
                    TermFlowIconButton(systemImage: "trash", role: .destructive, help: "删除") {}
                    TermFlowIconButton(systemImage: "xmark", help: "不可用") {}
                        .disabled(true)
                }

                HStack(spacing: 8) {
                    TermFlowTab(
                        title: "生产 SSH", detail: "192.0.2.10",
                        leading: .dot(TermFlowPalette.statusOK), isActive: true,
                        help: "生产 SSH", onSelect: {}, onClose: {}
                    ) { EmptyView() }
                    .frame(width: 250, alignment: .leading)
                    TermFlowTab(
                        title: "文件会话", leading: .symbol("folder", TermFlowPalette.textSecondary),
                        isActive: false, help: "文件会话", onSelect: {}, onClose: nil
                    ) { EmptyView() }
                }

                HStack(alignment: .top, spacing: 24) {
                    TermFlowStateCard(
                        icon: "desktopcomputer", tint: TermFlowPalette.accent,
                        title: "远程桌面已断开", detail: "状态卡与主按钮共享语义色板"
                    )
                    VStack(alignment: .leading, spacing: 7) {
                        Text("主要正文 · Primary").foregroundStyle(TermFlowPalette.textPrimary)
                        Text("辅助正文 · Secondary").foregroundStyle(TermFlowPalette.textSecondary)
                        Text("补充信息 · Tertiary").foregroundStyle(TermFlowPalette.textTertiary)
                        Label("成功状态同时提供图标与文字", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(TermFlowPalette.statusOK)
                    }
                    .font(.system(size: 11))
                    .padding(.top, 12)
                }
            }
            .padding(24)
            .frame(width: 600, height: 500, alignment: .topLeading)
            .background(TermFlowPalette.windowBackground)
            .environment(\.colorScheme, scheme)
            .preferredColorScheme(scheme)
        }

        defaults.set("blue", forKey: "app.accent")
        let size = CGSize(width: 600, height: 500)
        let light = try #require(
            renderViewPNG(gallery(scheme: .light), size: size, scheme: .light),
            "共享控件浅色渲染失败"
        )
        let dark = try #require(
            renderViewPNG(gallery(scheme: .dark), size: size, scheme: .dark),
            "共享控件深色渲染失败"
        )
        let lightContrast = try #require(
            renderViewPNG(gallery(scheme: .light), size: size, scheme: .light, contrast: .increased),
            "共享控件浅色高对比度渲染失败"
        )
        let darkContrast = try #require(
            renderViewPNG(gallery(scheme: .dark), size: size, scheme: .dark, contrast: .increased),
            "共享控件深色高对比度渲染失败"
        )
        for png in [light, dark, lightContrast, darkContrast] {
            #expect(png.count > 10_000, "共享控件矩阵应有实际内容（当前 \(png.count) 字节）")
        }
        #expect(light != dark, "Light/Dark 应产生不同渲染")
        // 高对比度 Appearance 在离屏渲染中允许与标准 Appearance 像素一致；
        // 此处验证四种组合均可完整布局并输出，不用系统渲染是否改变像素作为通过条件。
        let lightLum = try #require(Self.meanLuminance(of: light))
        let darkLum = try #require(Self.meanLuminance(of: dark))
        #expect(lightLum > darkLum + 40, "浅色平均亮度应显著高于深色")

        defaults.set("purple", forKey: "app.accent")
        let purple = try #require(
            renderViewPNG(gallery(scheme: .light), size: size, scheme: .light),
            "紫色 Accent 渲染失败"
        )
        #expect(purple != light, "Accent 设置应改变主按钮与选中态渲染")

        let dir = try #require(Self.archiveDir())
        try light.write(to: dir.appendingPathComponent("control-matrix-light.png"))
        try dark.write(to: dir.appendingPathComponent("control-matrix-dark.png"))
        try lightContrast.write(to: dir.appendingPathComponent("control-matrix-light-contrast.png"))
        try darkContrast.write(to: dir.appendingPathComponent("control-matrix-dark-contrast.png"))
        try purple.write(to: dir.appendingPathComponent("control-matrix-accent-purple.png"))
    }

    @Test("语义正文对比度（Light/Dark 窗口与面板均 ≥ 4.5:1）")
    func semanticTextContrast() throws {
        func luminance(_ color: NSColor) -> Double {
            var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
            color.getRed(&red, green: &green, blue: &blue, alpha: &alpha)
            let channels = [red, green, blue].map { channel -> Double in
                let value = Double(channel)
                return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * channels[0] + 0.7152 * channels[1] + 0.0722 * channels[2]
        }
        func contrast(_ text: NSColor, _ background: NSColor) -> Double {
            let high = max(luminance(text), luminance(background))
            let low = min(luminance(text), luminance(background))
            return (high + 0.05) / (low + 0.05)
        }

        let previousAppearance = NSAppearance.current
        defer { NSAppearance.current = previousAppearance }
        let cases: [(String, NSAppearance.Name, [Color], [Color])] = [
            ("Light", .aqua,
             [TermFlowPalette.textPrimary, TermFlowPalette.textSecondary, TermFlowPalette.textTertiary],
             [TermFlowPalette.windowBackground, TermFlowPalette.panelBackground]),
            ("Dark", .darkAqua,
             [TermFlowPalette.textPrimary, TermFlowPalette.textSecondary, TermFlowPalette.textTertiary],
             [TermFlowPalette.windowBackground, TermFlowPalette.panelBackground]),
        ]
        for (scheme, appearanceName, texts, backgrounds) in cases {
            NSAppearance.current = try #require(NSAppearance(named: appearanceName))
            for (textIndex, text) in texts.enumerated() {
                let resolvedText = try #require(NSColor(text).usingColorSpace(.deviceRGB))
                for (backgroundIndex, background) in backgrounds.enumerated() {
                    let resolvedBackground = try #require(NSColor(background).usingColorSpace(.deviceRGB))
                    let ratio = contrast(resolvedText, resolvedBackground)
                    #expect(ratio >= 4.5,
                            "\(scheme) 文本 \(textIndex) / 背景 \(backgroundIndex) 对比度仅 \(ratio):1")
                }
            }
        }
    }

    @Test("共享图标按钮焦点环（AppKit key-view + Tab 事件）")
    func renderIconButtonFocusRing() throws {
        func control() -> some View {
            TermFlowIconButton(systemImage: "arrow.clockwise", size: .toolbar, help: "刷新") {}
                .padding(36)
                .frame(width: 180, height: 120)
                .background(TermFlowPalette.windowBackground)
                .environment(\.colorScheme, .dark)
                .preferredColorScheme(.dark)
        }

        let size = CGSize(width: 180, height: 120)
        let unfocused = try #require(
            renderViewPNG(control(), size: size, scheme: .dark),
            "未聚焦图标按钮渲染失败"
        )
        let focused = try #require(
            renderViewPNG(control(), size: size, scheme: .dark, active: true, advanceFocus: 1),
            "聚焦图标按钮渲染失败"
        )
        #expect(focused != unfocused, "AppKit 焦点链应到达图标按钮并驱动可见焦点环")
        let bounds = try #require(Self.pixelDiffBounds(focused, unfocused), "焦点环应有像素差异")
        #expect(bounds.width >= 20 && bounds.height >= 20, "焦点差异应覆盖整个图标点击区")

        let dir = try #require(Self.archiveDir())
        try unfocused.write(to: dir.appendingPathComponent("icon-button-unfocused.png"))
        try focused.write(to: dir.appendingPathComponent("icon-button-focused.png"))
    }

    @Test("非激活标签关闭按钮可达（AppKit key-view 焦点链）")
    func renderInactiveTabCloseFocus() throws {
        func control() -> some View {
            TermFlowTab(
                title: "未激活会话", detail: "192.0.2.10",
                leading: .dot(TermFlowPalette.textTertiary), isActive: false,
                help: "未激活会话", closeHelp: "关闭未激活会话",
                onSelect: {}, onClose: {}
            ) { EmptyView() }
            .frame(width: 240, alignment: .leading)
            .padding(30)
            .frame(width: 300, height: 120)
            .background(TermFlowPalette.windowBackground)
            .environment(\.colorScheme, .dark)
            .preferredColorScheme(.dark)
        }

        let size = CGSize(width: 300, height: 120)
        let unfocused = try #require(
            renderViewPNG(control(), size: size, scheme: .dark),
            "非激活标签渲染失败"
        )
        let focused = try #require(
            renderViewPNG(control(), size: size, scheme: .dark, active: true, advanceFocus: 2),
            "标签关闭按钮聚焦渲染失败"
        )
        #expect(focused != unfocused, "焦点链第二步应显示非激活标签的关闭按钮")
        let bounds = try #require(
            Self.pixelDiffBounds(focused, unfocused), "关闭按钮与焦点环应有像素差异"
        )
        #expect(bounds.width >= 16 && bounds.height >= 16, "关闭按钮获得焦点后应完整可见")

        let dir = try #require(Self.archiveDir())
        try unfocused.write(to: dir.appendingPathComponent("inactive-tab-close-unfocused.png"))
        try focused.write(to: dir.appendingPathComponent("inactive-tab-close-focused.png"))
    }

    @Test("关键表单高对比度 Appearance（编辑器/RDP 认证与证书/设置）")
    func renderKeySurfacesIncreasedContrast() throws {
        let appState = try makeIsolatedAppState()
        var rdpConfig = SessionConfig()
        rdpConfig.proto = .rdp
        rdpConfig.host = "192.0.2.40"
        rdpConfig.port = 3389
        rdpConfig.username = "Administrator"
        let cert = try #require(
            RDPServerCertificate(pemData: RDPAuthP2Fixtures.fixturePEMData),
            "夹具证书应可解析"
        )

        SettingsView.pendingSection = .general
        defer { SettingsView.pendingSection = nil }
        let surfaces: [(String, AnyView, CGSize, ColorScheme)] = [
            (
                "editor-light-contrast",
                AnyView(SessionEditorView(model: SessionEditorModel(config: SessionConfig(), isNew: true),
                                          initiallyExpandedOptional: true)
                    .environmentObject(appState)),
                CGSize(width: 600, height: 1000), .light
            ),
            (
                "rdp-auth-dark-contrast",
                AnyView(RDPAuthenticationView(
                    model: RDPAuthFormModel(config: rdpConfig, savedCredentialExists: false),
                    onSubmit: {}, onCancel: {}
                )),
                CGSize(width: 460, height: 430), .dark
            ),
            (
                "rdp-cert-light-contrast",
                AnyView(RDPCertificateView(
                    model: RDPCertCardModel(mode: .firstUse, hostDisplay: "192.0.2.40:3389", cert: cert),
                    onTrust: {}, onDeny: {}
                )),
                CGSize(width: 460, height: 540), .light
            ),
            ("settings-dark-contrast", AnyView(SettingsView()), CGSize(width: 900, height: 680), .dark),
        ]

        let dir = try #require(Self.archiveDir())
        for (name, view, size, scheme) in surfaces {
            let png = try #require(
                renderViewPNG(view, size: size, scheme: scheme, contrast: .increased),
                "\(name) 高对比度渲染失败"
            )
            #expect(png.count > 10_000, "\(name) 应有实际内容（当前 \(png.count) 字节）")
            try png.write(to: dir.appendingPathComponent("\(name).png"))
        }
    }

    @Test("RDP/VNC 非连接态 UI 回归（不依赖真实远程服务）")
    func renderRemoteDesktopOfflineStates() throws {
        let appState = try makeIsolatedAppState()
        var rdpConfig = SessionConfig()
        rdpConfig.proto = .rdp
        rdpConfig.host = "192.0.2.50"
        rdpConfig.port = 3389
        let rdp = RDPNativeSession(
            config: rdpConfig, username: "Administrator", domain: nil, password: "",
            fingerprint: nil, initialSize: CGSize(width: 800, height: 500), deferredStart: true
        )
        rdp.close()
        #expect(rdp.phase == .disconnected, "未启动的 RDP 会话关闭后应呈断开态")
        let rdpPNG = try #require(
            renderViewPNG(
                RDPWorkspaceView(session: rdp).environmentObject(appState),
                size: CGSize(width: 800, height: 500), scheme: .dark
            ),
            "RDP 断开态渲染失败"
        )
        #expect(rdpPNG.count > 10_000, "RDP 断开态应有实际内容")

        var vncConfig = SessionConfig()
        vncConfig.proto = .vnc
        vncConfig.name = "本地回环烟测"
        vncConfig.host = "127.0.0.1"
        vncConfig.port = 1
        let vnc = VNCWindowModel(config: vncConfig, password: "")
        let vncPNG = try #require(
            renderViewPNG(
                VNCWorkspaceView(model: vnc),
                size: CGSize(width: 800, height: 500), scheme: .dark
            ),
            "VNC 非连接态渲染失败"
        )
        vnc.stop()
        #expect(vncPNG.count > 10_000, "VNC 连接/失败覆盖层应有实际内容")

        let dir = try #require(Self.archiveDir())
        try rdpPNG.write(to: dir.appendingPathComponent("rdp-workspace-disconnected.png"))
        try vncPNG.write(to: dir.appendingPathComponent("vnc-offline-state.png"))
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
    /// v0.36.0：快捷命令面板离屏渲染（浅/深两版；作为人工验收截图存档）
    @Test("快捷命令面板离屏渲染（浅色 / 深色，v0.36.0）")
    func renderQuickCommandPanel() throws {
        let temp = FileManager.default.temporaryDirectory
            .appendingPathComponent("termflow-quickcmd-snap-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        let db = try #require(try? AppDatabase.openDatabase(
            at: temp.appendingPathComponent("snap.sqlite").path), "测试库打开失败")
        let store = SnippetStore(database: db)
        let appState = AppState(store: SessionStore(database: db))

        let samples: [(String, String, String)] = [
            ("uptime", "uptime", "查看系统运行时间与负载"),
            ("磁盘使用", "df -h", "查看各分区占用"),
            ("端口监听", "ss -lntp", "查看本地监听端口"),
            ("进程列表", "ps aux --sort=-%cpu | head", "按 CPU 排序查看进程"),
        ]
        for (name, content, note) in samples {
            var snippet = Snippet(name: name, content: content, note: note)
            snippet.category = "系统状态"
            store.upsert(snippet)
        }

        let defaults = UserDefaults(suiteName: "QuickCommandPanelSnap.\(UUID().uuidString)")!
        let stateStore = QuickCommandStateStore(defaults: defaults)
        let presetStates = CommandPresetStateStore(database: db)

        func makePanel() -> QuickCommandPanel {
            QuickCommandPanel(store: store, stateStore: stateStore,
                              presetStateStore: presetStates, context: nil,
                              appState: appState,
                              model: QuickCommandPanelModel(),
                              fillCommand: { _, _ in true },
                              canFill: true, focusSessionID: nil,
                              currentInputLine: { "" }, clearInputLine: {},
                              onManage: {}, isPresented: .constant(true))
        }

        let size = CGSize(width: 1000, height: 640)
        let light = try #require(renderViewPNG(makePanel(), size: size, scheme: .light),
                                 "浅色面板渲染失败")
        let dark = try #require(renderViewPNG(makePanel(), size: size, scheme: .dark),
                                "深色面板渲染失败")
        #expect(light.count > 40_000, "浅色面板应有实际内容（当前 \(light.count) 字节）")
        #expect(dark.count > 40_000, "深色面板应有实际内容（当前 \(dark.count) 字节）")
        #expect(light != dark, "深浅两版面板渲染应不同")
        if let archive = Self.archiveDir() {
            try light.write(to: archive.appendingPathComponent("quick-command-panel-light.png"))
            try dark.write(to: archive.appendingPathComponent("quick-command-panel-dark.png"))
        }
    }

    // MARK: - B3 知识界面（快捷命令面板已确认模式条 + 候选弹窗知识详情条）

    /// B3 新增的两处读侧界面，各出浅深两版：
    ///   1. `QuickCommandPanel`：Huawei 已确认「系统视图」→ 模式条 + 网络知识条目 + 厂商徽标；
    ///   2. `CommandKnowledgeHintStrip`：Shell 候选 `docker` 的插入模板与参数摘要。
    /// 两张图同时用于人工目检与「不遮挡 / 不重叠」回归。
    @Test("B3 知识界面离屏渲染（面板模式条 + 候选知识详情条，浅色/深色）")
    func renderB3KnowledgeSurfaces() throws {
        let temp = FileManager.default.temporaryDirectory
            .appendingPathComponent("termflow-b3-snap-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        let db = try #require(try? AppDatabase.openDatabase(
            at: temp.appendingPathComponent("snap.sqlite").path), "测试库打开失败")
        let store = SnippetStore(database: db)
        let appState = AppState(store: SessionStore(database: db))

        for (name, content, note) in [
            ("磁盘使用", "df -h", "查看各分区占用"),
            ("端口监听", "ss -lntp", "查看本地监听端口"),
        ] {
            var snippet = Snippet(name: name, content: content, note: note)
            snippet.category = "系统状态"
            store.upsert(snippet)
        }

        // 已确认模式：Huawei + systemView（`cliModeObserved == true` 是唯一判据，ADR-023）
        let context = CommandCenterContext(
            sessionProtocol: .ssh, environment: .huaweiVRP, vendor: .huawei,
            sessionID: UUID(), isConnected: true, detectionSource: .automatic,
            currentCLIMode: .systemView, cliModeObserved: true)

        let defaults = UserDefaults(suiteName: "B3Snap.\(UUID().uuidString)")!
        func makePanel() -> QuickCommandPanel {
            QuickCommandPanel(store: store, stateStore: QuickCommandStateStore(defaults: defaults),
                              presetStateStore: CommandPresetStateStore(database: db),
                              context: context, appState: appState,
                              model: QuickCommandPanelModel(),
                              fillCommand: { _, _ in true },
                              canFill: true, focusSessionID: nil,
                              currentInputLine: { "" }, clearInputLine: {},
                              onManage: {}, isPresented: .constant(true))
        }

        let panelSize = CGSize(width: 1000, height: 640)
        let panelLight = try #require(renderViewPNG(makePanel(), size: panelSize, scheme: .light),
                                      "浅色面板渲染失败")
        let panelDark = try #require(renderViewPNG(makePanel(), size: panelSize, scheme: .dark),
                                     "深色面板渲染失败")
        #expect(panelLight.count > 40_000, "面板应有实际内容（当前 \(panelLight.count) 字节）")
        #expect(panelDark.count > 40_000, "面板应有实际内容（当前 \(panelDark.count) 字节）")
        #expect(panelLight != panelDark, "深浅两版面板渲染应不同")

        // 知识详情条：真实知识库条目（docker），不构造假数据
        let docker = try #require(ShellKnowledgeHintProvider.shared.hint(named: "docker"),
                                  "Shell 知识库应包含 docker")
        #expect(docker.source == .shellKnowledge)
        let stripSize = CGSize(width: 460, height: 52)
        let stripLight = try #require(
            renderViewPNG(CommandKnowledgeHintStrip(command: docker)
                            .frame(width: stripSize.width, height: stripSize.height)
                            .background(TermFlowPalette.panelBackground),
                          size: stripSize, scheme: .light),
            "浅色详情条渲染失败")
        let stripDark = try #require(
            renderViewPNG(CommandKnowledgeHintStrip(command: docker)
                            .frame(width: stripSize.width, height: stripSize.height)
                            .background(TermFlowPalette.panelBackground),
                          size: stripSize, scheme: .dark),
            "深色详情条渲染失败")
        #expect(stripLight.count > 3_000, "详情条应有实际内容（当前 \(stripLight.count) 字节）")
        #expect(stripLight != stripDark, "深浅两版详情条渲染应不同")

        if let archive = Self.archiveDir() {
            try panelLight.write(to: archive.appendingPathComponent("b3-quick-panel-huawei-light.png"))
            try panelDark.write(to: archive.appendingPathComponent("b3-quick-panel-huawei-dark.png"))
            try stripLight.write(to: archive.appendingPathComponent("b3-knowledge-hint-light.png"))
            try stripDark.write(to: archive.appendingPathComponent("b3-knowledge-hint-dark.png"))
        }
    }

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
