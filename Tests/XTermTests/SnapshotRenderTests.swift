import Testing
import SwiftUI
import AppKit
import Citadel
import Crypto
import NIO
import NIOSSH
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

    // MARK: - Sheet 工厂回归护栏（v0.10.1「新建连接」闪退修复）

    /// v0.10.1 前置：XTermApp 的 sheet 内容未注入 AppState，SessionEditorView 读取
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
    private func renderViewPNG<V: View>(_ view: V, size: CGSize) -> Data? {
        _ = NSApplication.shared

        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false

        let hosting = NSHostingView(rootView: view.frame(width: size.width, height: size.height))
        window.contentView = hosting
        window.setFrame(NSRect(origin: .zero, size: size), display: true)

        window.display()
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))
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
                config.host = "10.20.30.40"
                config.port = 23
                config.username = "admin"
            case .serial:
                config.name = "机房串口 Console"
                config.protoSettings.serialPath = "/dev/cu.usbserial-1420"
            case .rdp:
                config.name = "办公 Windows"
                config.host = "10.20.30.50"
                config.port = 3389
                config.username = "administrator"
                config.protoSettings.domain = "CORP"
            case .vnc:
                config.name = "测试机桌面"
                config.host = "10.20.30.60"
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
                size: CGSize(width: 460, height: 360)
            ),
            "传输中心空态渲染失败"
        )
        #expect(png.count > 15_000, "传输中心渲染应有实际内容（当前 \(png.count)）")
        if let dir = Self.archiveDir() {
            try? png.write(to: dir.appendingPathComponent("transfer-center-empty.png"))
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
        for section in SettingsView.SettingsSection.allCases {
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
            config.host = "192.0.2.10"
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
                config.host = "192.0.2.10"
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
                RDPCertCardModel(mode: .firstUse, hostDisplay: "192.0.2.10:3389", cert: cert),
                scheme: .dark), size: CGSize(width: 500, height: 560)),
            "证书卡（首连·深色）渲染失败"
        )
        #expect(firstUseDark.count > 15_000, "首连深色渲染应有实际内容（当前 \(firstUseDark.count)）")

        // 首连信任 · 浅色
        let firstUseLight = try #require(
            renderViewPNG(certCard(
                RDPCertCardModel(mode: .firstUse, hostDisplay: "192.0.2.10:3389", cert: cert),
                scheme: .light), size: CGSize(width: 500, height: 560)),
            "证书卡（首连·浅色）渲染失败"
        )
        #expect(firstUseLight != firstUseDark, "深浅色应产出不同渲染")

        // 变更警告（含旧/新指纹对比块 + 中止语义）
        let changedPNG = try #require(
            renderViewPNG(certCard(
                RDPCertCardModel(mode: .changed(oldFingerprint: "aabbccddeeff00112233"),
                                  hostDisplay: "192.0.2.10:3389", cert: cert),
                scheme: .dark), size: CGSize(width: 500, height: 620)),
            "证书卡（变更警告）渲染失败"
        )
        #expect(changedPNG != firstUseDark, "变更态应与首连态不同")

        // askpass 重认证卡（§7.3：来源标注 + 不保存凭据说明）
        var config = SessionConfig()
        config.host = "192.0.2.10"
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
            config.host = "192.0.2.10"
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
                model: RDPCertCardModel(mode: .firstUse, hostDisplay: "192.0.2.10:3389", cert: cert),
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
