import SwiftUI
import AppKit

/// 主窗口标题栏融合处理：
/// SwiftUI `.hiddenTitleBar` 隐藏标题但标题栏区域仍渲染系统底色（实测 macOS 27.2 SDK）。
/// 这里补齐 AppKit 三件套：titlebarAppearsTransparent + titleVisibility.hidden + fullSizeContentView，
/// 让红绿灯直接浮在应用自身表面（macOS 26/27 融合式布局）。
@MainActor
final class TermFlowAppDelegate: NSObject, NSApplicationDelegate {

    static let mainWindowTitle = "TermFlow"

#if DEBUG
    /// 调试设置窗口（截图核对用，避免被释放）
    private var debugSettingsWindow: NSWindow?
#endif
    /// SFTP 浏览器窗口标题（与 WindowGroup 名保持同步，红绿灯融合识别用）
    static let sftpBrowserWindowTitle = "SFTP 浏览器"
    /// RDP 独立窗口标题（Phase 4；与 WindowGroup 名同步）
    static let rdpStandaloneWindowTitle = "远程桌面"
    /// 设置窗口标题（SwiftUI Settings 场景中文环境实测为「设置」，英文环境为 Settings）。
    /// v0.28.14：不再参与融合式识别——设置窗口回归系统标准标题栏
    static let settingsWindowTitle = "设置"
    /// 设置窗口场景 ID（普通 Window 场景——见 TermFlowApp.body 注释）
    static let settingsWindowID = "settings"

    /// 标题栏双击放大：隐藏标题栏 + fullSizeContentView 后内容视图覆盖了系统标题栏，
    /// 系统不再处理标题栏双击。这里用本地事件监听补回原生行为：
    /// 双击窗口顶部空白带 → window.zoom(nil)（最大化到屏幕可视区域），
    /// 不使用 toggleFullScreen（绿色按钮的独立全屏空间）。
    private var titleBarZoomMonitor: Any?

    /// 顶部可双击放大区域高度（标准标题栏高度）
    private static let titleBarZoomHeight: CGFloat = 28
    /// 红绿灯占位宽度（避免双击系统按钮区域）
    private static let titleBarZoomLeftInset: CGFloat = 88

    /// 设置窗口识别：SwiftUI Settings 场景的窗口标题随环境变化
    ///（「设置」/「Settings」/「TermFlow设置」——移除 navigationTitle 后实测为「<App名>设置」），
    /// 统一按后缀判定，避免只认完整标题时漏掉窗口。
    static func isSettingsWindow(_ window: NSWindow) -> Bool {
        let title = window.title
        return title.hasSuffix(settingsWindowTitle) || title.hasSuffix("Settings")
    }

    /// 移除 Settings 场景注入的英文菜单项（应用菜单内保留自绘中文「设置…」）
    @MainActor
    static func removeLegacySettingsMenuItem() {
        guard let appMenu = NSApp.mainMenu?.items.first?.submenu else { return }
        for item in appMenu.items where item.title == "Settings…" || item.title == "Preferences…" {
            appMenu.removeItem(item)
        }
    }

#if DEBUG
    /// 截取自有窗口全帧（含标题栏与红绿灯）写 PNG；失败打印原因不中断（调试通道）。
    ///
    /// 背景与取径：v0.28.11 用 cacheDisplay 验证设置窗——抓不到 NSThemeFrame 层
    /// （红绿灯/标题栏），形成验证缺口。真实全窗截图只能走 CGWindowListCreateImage：
    /// 该函数在 macOS 15 SDK 起标 obsoleted（编译期封锁，Apple 力推 ScreenCaptureKit），
    /// 但 ScreenCaptureKit 的 SCShareableContent 不含调用进程自身窗口（无法自摄），
    /// 且符号本身因二进制兼容在运行时仍可用——本 DEBUG 专用通道经 dlsym 取符号调用，
    /// 截自有窗口无需录屏权限；Apple 若移除符号则优雅失败、不崩溃。
    static func captureWindowFramePNG(_ window: NSWindow, toPath path: String) {
        let windowNumber = window.windowNumber
        guard windowNumber >= 0 else {
            print("SETTINGS_SNAPSHOT_FAIL invalid-window")
            return
        }
        // 常量值与 CGWindow.h 一致（Swift 侧已 obsoleted 无法引用）：
        // kCGWindowListOptionIncludingWindow = 1<<3
        // kCGWindowImageBoundsIgnoreFraming = 1<<0（CGRectNull 时不含阴影）
        // kCGWindowImageBestResolution = 1<<3（Retina 取 2x 像素）
        let listOption: UInt32 = 1 << 3
        let imageOption: UInt32 = (1 << 0) | (1 << 3)
        typealias CreateImageFn = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?
        guard let coreGraphics = dlopen(
            "/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", RTLD_LAZY
        ), let symbol = dlsym(coreGraphics, "CGWindowListCreateImage") else {
            print("SETTINGS_SNAPSHOT_FAIL dlsym")
            return
        }
        let createImage = unsafeBitCast(symbol, to: CreateImageFn.self)
        guard let image = createImage(.null, listOption, UInt32(windowNumber), imageOption)?
            .takeRetainedValue() else {   // Create Rule：函数名含 Create，调用方持有
            print("SETTINGS_SNAPSHOT_FAIL cg-capture")
            return
        }
        let rep = NSBitmapImageRep(cgImage: image)
        guard let png = rep.representation(using: .png, properties: [:]) else {
            print("SETTINGS_SNAPSHOT_FAIL png-encode")
            return
        }
        do {
            try png.write(to: URL(fileURLWithPath: path))
            print("SETTINGS_SNAPSHOT_OK \(path)")
        } catch {
            print("SETTINGS_SNAPSHOT_FAIL write \(error)")
        }
    }

    /// DEBUG 截图：把应用当前所有可见窗口（主窗口 + Popover）合并为一张 PNG。
    /// 用于原生 Popover 的视觉核对；仅截图自家窗口区域。
    static func captureVisibleWindowsUnionPNG(toPath path: String) {
        for window in NSApp.windows {
            print("MAIN_SNAPSHOT_ALL \(window.className) visible=\(window.isVisible) "
                  + "frame=\(window.frame) sheet=\(window.sheetParent != nil)")
        }
        let windows = NSApp.windows.filter {
            $0.isVisible && $0.frame.width > 40 && $0.frame.height > 30
        }
        guard let screen = NSScreen.screens.first, !windows.isEmpty else {
            print("MAIN_SNAPSHOT_FAIL union-no-window")
            return
        }
        var union = CGRect.null
        for window in windows {
            let frame = window.frame
            let cgFrame = CGRect(x: frame.minX,
                                 y: screen.frame.height - frame.maxY,
                                 width: frame.width,
                                 height: frame.height)
            union = union.union(cgFrame)
            print("MAIN_SNAPSHOT_WINDOW \(window.className) \(window.frame)")
        }
        guard !union.isNull else {
            print("MAIN_SNAPSHOT_FAIL union-empty")
            return
        }
        union = union.insetBy(dx: -12, dy: -12)

        typealias CreateImageFn = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?
        guard let coreGraphics = dlopen(
            "/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", RTLD_LAZY
        ), let symbol = dlsym(coreGraphics, "CGWindowListCreateImage") else {
            print("MAIN_SNAPSHOT_FAIL dlsym")
            return
        }
        let createImage = unsafeBitCast(symbol, to: CreateImageFn.self)
        // kCGWindowListOptionOnScreenOnly = 1<<0；kCGWindowImageBestResolution = 1<<3
        guard let image = createImage(union, 1 << 0, 0, 1 << 3)?
            .takeRetainedValue() else {
            print("MAIN_SNAPSHOT_FAIL union-capture")
            return
        }
        let rep = NSBitmapImageRep(cgImage: image)
        guard let png = rep.representation(using: .png, properties: [:]) else {
            print("MAIN_SNAPSHOT_FAIL png-encode")
            return
        }
        do {
            try png.write(to: URL(fileURLWithPath: path))
            print("MAIN_SNAPSHOT_OK \(path)")
        } catch {
            print("MAIN_SNAPSHOT_FAIL write \(error)")
        }
    }
#endif

#if DEBUG
    /// 设置窗口布局诊断：标题栏高度、内容视图起点、是否挂工具栏与安全区、视图树。
    static func dumpSettingsWindowMetrics(_ window: NSWindow) {
        let content = window.contentView
        print("DIAG_FRAME window=\(window.frame) contentLayoutRect=\(window.contentLayoutRect) "
              + "contentViewFrame=\(String(describing: content?.frame))")
        print("DIAG_SAFE safeArea=\(String(describing: content?.safeAreaInsets)) "
              + "toolbar=\(String(describing: window.toolbar.map { type(of: $0) })) "
              + "toolbarVisible=\(window.toolbar?.isVisible ?? false) "
              + "titlebarHeight=\(window.frame.height - window.contentLayoutRect.height) "
              + "transparent=\(window.titlebarAppearsTransparent) "
              + "titleVisibility=\(String(describing: window.titleVisibility)) "
              + "sep=\(String(describing: window.titlebarSeparatorStyle)) "
              + "flipped=\(content?.isFlipped ?? false)")
        // 主题帧（titlebar 容器）视图树：找出压在内容之上的标题栏视图
        if let frame = content?.superview {
            func walkFrame(_ view: NSView, depth: Int) {
                guard depth <= 3 else { return }
                print("DIAG_THEME \(String(repeating: "  ", count: depth))\(type(of: view)) "
                      + "frame=\(view.frame) hidden=\(view.isHidden) alpha=\(view.alphaValue)")
                view.subviews.forEach { walkFrame($0, depth: depth + 1) }
            }
            walkFrame(frame, depth: 0)
        }
        guard let content else { return }
        func walk(_ view: NSView, depth: Int) {
            guard depth <= 3 else { return }
            print("DIAG_TREE \(String(repeating: "  ", count: depth))\(type(of: view)) "
                  + "frame=\(view.frame) hidden=\(view.isHidden)")
            view.subviews.forEach { walk($0, depth: depth + 1) }
        }
        walk(content, depth: 0)
    }
#endif

#if DEBUG
    /// 截取主窗口（分辨率最高的可见窗口）——补测脚本用
    @discardableResult
    static func captureMainWindow(toPath path: String) -> Bool {
        // 若有 sheet 可见（如 AI 模型设置），优先截取 sheet 本身
        if let sheet = NSApp.windows.first(where: { $0.sheetParent != nil && $0.isVisible }) {
            captureWindowFramePNG(sheet, toPath: path)
            return true
        }
        // TERMFLOW_MAIN_SNAPSHOT_KEY=1：优先截取设置窗口（openSettings 打开后不一定成为 key）
        if ProcessInfo.processInfo.environment["TERMFLOW_MAIN_SNAPSHOT_KEY"] == "1" {
            if let settingsWindow = NSApp.windows.first(where: {
                isSettingsWindow($0) && $0.isVisible
            }) {
                captureWindowFramePNG(settingsWindow, toPath: path)
                return true
            }
            if let key = NSApp.keyWindow, key.isVisible, key.frame.width > 400 {
                captureWindowFramePNG(key, toPath: path)
                return true
            }
        }
        guard let window = NSApp.windows
            .filter({ $0.isVisible && $0.frame.width > 600 })
            .max(by: { $0.frame.width < $1.frame.width }) else {
            print("MAIN_SNAPSHOT_FAIL no-window")
            return false
        }
        window.makeKeyAndOrderFront(nil)
        captureWindowFramePNG(window, toPath: path)
        return true
    }
#endif

    func applicationDidFinishLaunching(_ notification: Notification) {
        applyFusedTitleBar()
        installTitleBarDoubleClickZoom()
        // 可录制快捷键：本地监听先于菜单分发执行（录制中的事件由设置页自行捕获）
        ShortcutStore.shared.installEventMonitor()
        // SwiftUI Settings 场景会额外注入一个英文「Settings…」菜单项，
        // 与 .commands 中替换的中文「设置…」重复；启动后移除英文残留项
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
            Self.removeLegacySettingsMenuItem()
        }
#if DEBUG
        // 调试：TERMFLOW_DUMP_MENU=1 时打印菜单栏结构后退出（菜单汉化回归验证用）
        if ProcessInfo.processInfo.environment["TERMFLOW_DUMP_MENU"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                let lines = (NSApp.mainMenu?.items ?? []).map { item -> String in
                    let subItems = (item.submenu?.items ?? []).map { sub in
                        sub.isSeparatorItem ? "---" : "\(sub.title)[\(sub.keyEquivalent)]{\(sub.action.map(NSStringFromSelector) ?? "nil")}"
                    }
                    return "[\(item.title)] " + subItems.joined(separator: " | ")
                }
                print("MENU_DUMP_BEGIN")
                print(lines.joined(separator: "\n"))
                print("MENU_DUMP_END")
                NSApp.terminate(nil)
            }
        }
#endif
        // v0.23.0：清理 SwiftUI 多场景菜单拼装产生的系统项残留
        //（英文 Toggle Sidebar 误落「帮助」菜单；听写/表情项按场景重复）
        NotificationCenter.default.addObserver(
            forName: NSMenu.didAddItemNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.pruneMenuArtifacts() }
        }
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            self?.pruneMenuArtifacts()
        }
        // 统一覆盖式滚动条：只显示滑块，不绘制轨道（AI 输入框等 TextEditor）
        NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeKeyNotification,
            object: nil,
            queue: .main
        ) { note in
            guard let window = note.object as? NSWindow else { return }
            TermFlowScrollStyle.applyOverlayScrollers(in: window)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                TermFlowScrollStyle.applyOverlayScrollers(in: window)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            for window in NSApp.windows {
                TermFlowScrollStyle.applyOverlayScrollers(in: window)
            }
        }
#if DEBUG
        // 调试：TERMFLOW_SETTINGS_WINDOW=<key> 打开真实 Settings 场景窗口（截图核对用）。
        //      经 AppKit showSettingsWindow: 触发——与 App 菜单「设置…」同一链路，保证
        //      截到的就是 SwiftUI Settings 场景原生窗口（标题栏/侧栏通顶/红绿灯全部系统
        //      真实形态；自建 NSHostingView 窗口无 toolbar 融合结构，首版实测形态失真）。
        //      key ∈ general|appearance|terminal|enhancements|connections|shortcuts|about；
        //      TERMFLOW_SETTINGS_SIZE=900x680 可选窗口尺寸；
        //      TERMFLOW_SETTINGS_APPEARANCE=dark|light 可选外观（写入本进程 defaults 域）；
        //      TERMFLOW_SETTINGS_SNAPSHOT=/path.png 上屏稳定后截全窗 PNG（含标题栏与红绿灯）并自动退出
        if let targetKey = ProcessInfo.processInfo.environment["TERMFLOW_SETTINGS_WINDOW"] {
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(900))
                if let appearance = ProcessInfo.processInfo.environment["TERMFLOW_SETTINGS_APPEARANCE"] {
                    TerminalSettings.shared.appearance = appearance
                }
                if let target = SettingsView.SettingsSection.allCases.first(where: { $0.key == targetKey }) {
                    SettingsView.pendingSection = target
                }
                // ① 触发真实 Settings 场景窗口：App 菜单「设置…」项（⌘,）performActionForItem——
                //    与用户点击同一分发路径（macOS 26/27 中 SwiftUI 菜单项 action 统一包装为
                //    menuAction:，sendAction(showSettingsWindow:) 旧技法已失效，菜单 dump 实证）
                var opened = false
                NSApp.setActivationPolicy(.regular)
                NSApp.activate(ignoringOtherApps: true)
                if let appMenu = NSApp.mainMenu?.items.first?.submenu,
                   let index = appMenu.items.firstIndex(where: { $0.keyEquivalent == "," && !$0.isSeparatorItem }) {
                    appMenu.performActionForItem(at: index)
                    opened = true
                }
                if !opened {
                    _ = NSApp.sendAction(NSSelectorFromString("showSettingsWindow:"), to: nil, from: nil)
                    opened = true   // 旧系统（macOS 15/25）回退路径，成败由下方窗口存在性判定
                }
                // 二次兜底：部分系统需在激活后重新分发一次
                try? await Task.sleep(for: .milliseconds(600))
                if !NSApp.windows.contains(where: { Self.isSettingsWindow($0) }) {
                    _ = NSApp.sendAction(NSSelectorFromString("showSettingsWindow:"), to: nil, from: nil)
                }
                try? await Task.sleep(for: .milliseconds(1800))
                // 场景窗口识别按标题（SwiftUI 场景窗 contentView 经 Optional 包装打印为
                // Optional<NSView>，类型名不含 SettingsView——诊断 WINDOW_DUMP 实证）
                guard let window = NSApp.windows.first(where: { Self.isSettingsWindow($0) }) else {
                    for w in NSApp.windows {
                        print("WINDOW_DUMP title=\(w.title) visible=\(w.isVisible) class=\(String(describing: type(of: w.contentView)))")
                    }
                    print("SETTINGS_SNAPSHOT_FAIL open-settings")
                    if ProcessInfo.processInfo.environment["TERMFLOW_SETTINGS_SNAPSHOT"] != nil {
                        NSApp.terminate(nil)
                    }
                    return
                }
                self?.debugSettingsWindow = window
                // 形态确定性应用（与视图挂接/标题识别三路幂等互备——截图通道必须稳定）
                Self.applySettingsWindowForm(window)
                // ② 主工作台窗口退场（设置窗已建立；避免抢焦点/入镜）
                for workspaceWindow in NSApp.windows
                where String(describing: type(of: workspaceWindow.contentView)).contains("MainWorkspaceView") {
                    workspaceWindow.orderOut(nil)
                }
                if let raw = ProcessInfo.processInfo.environment["TERMFLOW_SETTINGS_SIZE"] {
                    let parts = raw.split(separator: "x").compactMap { Int($0) }
                    if parts.count == 2 {
                        window.setContentSize(NSSize(width: parts[0], height: parts[1]))
                        window.center()
                    }
                }
                // 截图通道：把窗口移到主屏中央。多显示器下新窗口可能落在副屏，
                // 而副屏未合成时 CGWindowListCreateImage 会返回全透明图像。
                if let screen = NSScreen.main {
                    let size = window.frame.size
                    let visible = screen.visibleFrame
                    window.setFrameOrigin(NSPoint(x: visible.midX - size.width / 2,
                                                  y: visible.midY - size.height / 2))
                }
                NSApp.setActivationPolicy(.regular)   // 裸二进制无 bundle：不显式注册则 activate 被忽略，红绿灯呈未激活灰色
                NSApp.activate(ignoringOtherApps: true)
                window.makeKeyAndOrderFront(nil)
                if let pngPath = ProcessInfo.processInfo.environment["TERMFLOW_SETTINGS_SNAPSHOT"] {
                    try? await Task.sleep(for: .milliseconds(1000))
                    // 激活是异步生效且裸进程可能被用户操作反复抢走焦点——轮询至稳定
                    for _ in 0..<12 {
                        if window.isKeyWindow && NSApp.isActive {
                            try? await Task.sleep(for: .milliseconds(250))
                            if window.isKeyWindow && NSApp.isActive { break }
                        }
                        NSApp.activate(ignoringOtherApps: true)
                        window.makeKeyAndOrderFront(nil)
                        try? await Task.sleep(for: .milliseconds(300))
                    }
                    print("WINDOW_STATE key=\(window.isKeyWindow) main=\(window.isMainWindow) appActive=\(NSApp.isActive)")
                    print("WINDOW_MASK \(String(describing: window.styleMask.rawValue)) closable=\(window.styleMask.contains(.closable)) mini=\(window.styleMask.contains(.miniaturizable)) zoom=\(window.styleMask.contains(.resizable)) full=\(window.styleMask.contains(.fullSizeContentView))")
                    // 融合回归：用户报障「切走再点回来就不融合」——截图前先模拟一次失活/重新激活
                    if ProcessInfo.processInfo.environment["TERMFLOW_SETTINGS_REACTIVATE"] == "1" {
                        NSApp.hide(nil)
                        try? await Task.sleep(for: .milliseconds(500))
                        NSApp.unhide(nil)
                        NSApp.activate(ignoringOtherApps: true)
                        window.makeKeyAndOrderFront(nil)
                        try? await Task.sleep(for: .milliseconds(800))
                    }
                    Self.dumpSettingsWindowMetrics(window)
                    // 调试：TERMFLOW_SETTINGS_SNAPSHOT_SHEET=1 时改截当前可见 sheet
                    //（新建技能等弹窗是独立窗口，截父窗看不到）
                    if ProcessInfo.processInfo.environment["TERMFLOW_SETTINGS_SNAPSHOT_SHEET"] == "1" {
                        try? await Task.sleep(for: .milliseconds(900))
                        // sheet 是子窗口，单独 CGWindowListCreateImage 会取空；
                        // 用全可见窗口并集（含 sheet）兜底
                        Self.captureVisibleWindowsUnionPNG(toPath: pngPath)
                    } else {
                        Self.captureWindowFramePNG(window, toPath: pngPath)
                    }
                    NSApp.terminate(nil)
                }
            }
        }
#endif
        // 新窗口（用户再开一个主窗口）出现时同样处理；幂等
        NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeKeyNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let window = note.object as? NSWindow else { return }
            self?.fusedTitleBar(window)
        }
        // v0.8.1 修正：SwiftUI 在窗口首次变 key 之后才赋标题，仅靠标题匹配会错过首个时机
        // → didBecomeKey + 启动时兜底，配 isMainWorkspaceWindow 双条件识别（标题或宿主视图类型）
        NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeKeyNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let window = note.object as? NSWindow else { return }
            self?.fusedTitleBar(window)
        }
    }

    /// v0.28.14：设置「通用 › 窗口行为」——关闭最后一个窗口时退出。
    /// 默认 false：保持既有行为（全部窗口关闭后应用驻留，可从 Dock 重新打开）
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        TerminalSettings.shared.quitOnLastWindowClosed
    }

    /// 移除菜单栏中的系统残留项：主工作台/SFTP 未使用系统侧栏；v0.28.14 设置页改用
    /// NavigationSplitView 后，SwiftUI 注入的英文 Toggle Sidebar 系统项仍按残留清理
    /// （设置侧栏可通过拖动分隔条调整宽度或收起）；
    /// SwiftUI 仍会注入 toggleSidebar:（且落在「帮助」菜单，显示为英文）；
    /// 多场景（主窗口/设置/SFTP）还会让听写、表情与符号重复出现。此处去重。
    private func pruneMenuArtifacts() {
        guard let mainMenu = NSApp.mainMenu else { return }
        for top in mainMenu.items {
            guard let submenu = top.submenu else { continue }
            for item in submenu.items where item.action == Selector(("toggleSidebar:")) {
                submenu.removeItem(item)
            }
            var seenActions = Set<String>()
            for item in submenu.items {
                guard let action = item.action else { continue }
                let name = NSStringFromSelector(action)
                guard name == "startDictation:" || name == "orderFrontCharacterPalette:" else { continue }
                if seenActions.contains(name) {
                    submenu.removeItem(item)
                } else {
                    seenActions.insert(name)
                }
            }
            // 清理因移除产生的连续/尾部多余分隔线
            var previousWasSeparator = false
            for item in submenu.items.reversed() {
                if item.isSeparatorItem {
                    if previousWasSeparator || item == submenu.items.last {
                        submenu.removeItem(item)
                        continue
                    }
                    previousWasSeparator = true
                } else {
                    previousWasSeparator = false
                }
            }
            while let last = submenu.items.last, last.isSeparatorItem {
                submenu.removeItem(last)
            }
        }
    }

    private func applyFusedTitleBar() {
        for window in NSApplication.shared.windows {
            fusedTitleBar(window)
        }
    }

    /// 安装「双击顶部区域 = 最大化」监听（幂等；仅消费双击事件，单击照常下发）
    private func installTitleBarDoubleClickZoom() {
        guard titleBarZoomMonitor == nil else { return }
        titleBarZoomMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
            guard event.clickCount == 2 else { return event }
            // NSEvent 不是 Sendable：只把窗口编号/坐标带进主线程闭包
            let windowNumber = event.windowNumber
            let point = event.locationInWindow
            let handled = MainActor.assumeIsolated { () -> Bool in
                guard let self,
                      let window = NSApp.window(withWindowNumber: windowNumber),
                      self.isFusedWindow(window),
                      !window.styleMask.contains(.fullScreen) else {
                    return false
                }
                let contentHeight = window.contentView?.bounds.height ?? window.frame.height
                // 只响应标题栏空白带，且避开红绿灯
                guard point.y >= contentHeight - Self.titleBarZoomHeight,
                      point.x >= Self.titleBarZoomLeftInset else {
                    return false
                }
                // zoom 会把窗口放大到屏幕可视区域的「最大程度」，与绿色按钮的
                // 独立全屏空间（toggleFullScreen）不同；再次双击恢复原尺寸。
                window.zoom(nil)
                return true
            }
            return handled ? nil : event
        }
    }

    /// 融合式窗口识别：主工作台、SFTP 浏览器或设置窗口（标题或宿主视图类型；SwiftUI
    /// 首次变 key 之后才赋标题，双条件防错过首个时机）。
    /// v0.28.14：设置窗口改为 macOS 27 系统设置形态——侧栏材质通顶（内容铺满标题栏）
    /// 但标题保持可见悬浮（free-floating text，WWDC26 Session 289：侧栏延伸至窗口边缘、
    /// 标题为标题栏 free-floating text、hard-edge 滚动边缘效果）；主工作台/SFTP 维持隐藏标题
    private func isFusedWindow(_ window: NSWindow) -> Bool {
        if window.title == Self.mainWindowTitle
            || window.title == Self.sftpBrowserWindowTitle
            || window.title == Self.rdpStandaloneWindowTitle
            || Self.isSettingsWindow(window) {
            return true
        }
        let contentTypeName = String(describing: type(of: window.contentView))
        return contentTypeName.contains("MainWorkspaceView")
            || contentTypeName.contains("SFTPDualPaneWindow")
            || contentTypeName.contains("RDPStandaloneWindow")
    }

    /// v0.28.14 设置窗口形态（macOS 27 系统设置式）：
    ///  - titlebarAppearsTransparent：去掉标题栏横带，侧栏材质通顶、红绿灯悬浮其上；
    ///  - titleVisibility .visible：标题「设置」悬浮显示（free-floating text）；
    ///  - styleMask 补 .miniaturizable/.resizable：SwiftUI Settings 场景窗口默认禁用
    ///    最小化/缩放（实测 rawValue 32771，对应按钮灰色不可用——用户要求检查项）；
    ///  - 由 SettingsView 挂窗回调（SettingsWindowTreatment）与本类标题识别双路应用，
    ///    不依赖 didBecomeKey 与标题赋值时序（单靠标题识别存在首开不生效的窗口期）。
    static func applySettingsWindowForm(_ window: NSWindow) {
        window.titlebarAppearsTransparent = true
        // v0.28.63：对齐参考设计——侧栏自绘图标/名称，标题栏不再显示系统标题文字
        window.titleVisibility = .hidden
        // 标题栏与内容同底色 + 去掉分隔线：滚动时不再出现独立色带
        window.titlebarSeparatorStyle = .none
        window.backgroundColor = NSColor(TermFlowPalette.windowBackground)
        if !window.styleMask.contains(.fullSizeContentView) {
            window.styleMask.insert(.fullSizeContentView)
        }
        if !window.styleMask.contains(.miniaturizable) {
            window.styleMask.insert(.miniaturizable)
        }
        if !window.styleMask.contains(.resizable) {
            window.styleMask.insert(.resizable)
        }
        // 内容已通过 ignoresSafeArea 通顶；清掉 AppKit 自动追加的滚动内边距，
        // 避免滚动后内容被顶回标题栏下方形成“未融合”观感
        normalizeSettingsScrollViews(in: window)
    }

    private static func normalizeSettingsScrollViews(in window: NSWindow) {
        guard let root = window.contentView else { return }
        func walk(_ view: NSView) {
            if let scroll = view as? NSScrollView {
                if scroll.automaticallyAdjustsContentInsets {
                    scroll.automaticallyAdjustsContentInsets = false
                }
                if scroll.contentInsets.top != 0 || scroll.contentInsets.bottom != 0 {
                    scroll.contentInsets = NSEdgeInsets()
                }
                if scroll.scrollerStyle != .overlay {
                    scroll.scrollerStyle = .overlay
                }
            }
            view.subviews.forEach(walk)
        }
        walk(root)
    }

    /// 主工作台 / SFTP 浏览器融合处理；设置窗口为 macOS 27 系统设置形态
    ///（侧栏通顶 + 标题悬浮 + 原生红绿灯三键可用）
    private func fusedTitleBar(_ window: NSWindow) {
        let isSettings = Self.isSettingsWindow(window)
            || String(describing: type(of: window)).contains("Settings")
        if isSettings {
            Self.applySettingsWindowForm(window)
            // 再次打开设置窗口时，SwiftUI 会在场景上屏后重设标题栏形态；
            // 窗口生命周期内多次幂等应用，避免只有首次点击是融合形态。
            for delay in [0.05, 0.3, 0.8] {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak window] in
                    guard let window else { return }
                    Self.applySettingsWindowForm(window)
                }
            }
            return
        }
        guard isFusedWindow(window) else { return }
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        // 主窗口/独立窗口统一去掉标题栏分隔线与默认底色，与导航栏/面板的无色带设计保持一致
        window.titlebarSeparatorStyle = .none
        window.backgroundColor = NSColor(TermFlowPalette.windowBackground)
        if !window.styleMask.contains(.fullSizeContentView) {
            window.styleMask.insert(.fullSizeContentView)
        }
    }
}

@main
struct TermFlowApp: App {
    @NSApplicationDelegateAdaptor(TermFlowAppDelegate.self) var appDelegate
    /// v0.28.90：XTerm → TermFlow 更名迁移。必须早于任何 UserDefaults 读取；
    /// Swift 按声明顺序求值属性默认值，故置于下方 @StateObject/@ObservedObject 之前。
    private let legacyNamingMigrated = LegacyRenameMigration.migrateUserDefaultsIfNeeded()
    @StateObject private var appState = AppState(aiAssistant: .shared)
    /// B4：改用全局共享实例 —— 命令中心是独立窗口场景，需要与主工作台看到**同一份**命令库
    @StateObject private var snippetStore = SnippetStore.shared
    /// v0.28.14：强调色设置（通用 › 强调色）——非「跟随系统」时给三个场景内容挂
    /// .tint，原生控件（按钮/开关/选中态）与 TermFlow 自绘元素统一取色
    @ObservedObject private var settings = TerminalSettings.shared
    /// v0.28.66：可录制快捷键——菜单栏显示随设置页录制结果更新
    @ObservedObject private var shortcuts = ShortcutStore.shared

    init() {
        // v0.31.0 命令中心：把主工作区的命令库实例注入 AppState，
        // Telnet/串口独立窗口快捷栏与主工作区实时联动（增删改互相同步）
        appState.snippetStore = snippetStore
        // P2（RDP 认证改造）：askpass helper 模式拦截——本进程被 FreeRDP popen 拉起
        //（FREERDP_ASKPASS 契约，argv 含 --askpass）时，完成 UDS 问答后直接退出，
        // 绝不进入 AppKit/SwiftUI 启动路径。必须在任何应用状态构造前执行；
        // 非 helper 形态安静返回，正常启动不受影响。
        RDPAskpassHelper.interceptIfRequested()
        // 图层冲突专项第二轮：TERMFLOW_RDP_DIAG2=1 时 App 内弹 B/C/D 诊断窗口
        // 自动截图落盘（测试进程窗口不被 window server 合成，截图必须在正式 app 跑）
        RDPDiagRound2Runner.scheduleIfNeeded()
        // v0.31.0 命令中心 UI 视觉核对通道（仅 DEBUG；TERMFLOW_COMMAND_UI_SNAPSHOT=/dir）
        #if DEBUG
        CommandUISnapshotRunner.scheduleIfNeeded()
        #endif
        // Phase 9 补测：启动时回灌上个进程未写入的关键审计事件（数据库可用后立即执行）
        AISecurityAuditLog.shared.flushSpool()
    }

    var body: some Scene {
        // V2.0 UI Phase 1/2：TermFlow 三栏工作台（终端/监控 Mock 至 Phase 3）；
        // 左栏连接/片段已接真实 SQLite 库；服务层（Session/SFTP/Monitor/Tunnel）全部保留复用
        WindowGroup("TermFlow") {
            MainWorkspaceView(
                appState: appState,
                sessionStore: appState.store,
                snippetStore: snippetStore,
                onNewSession: { appState.createSession() },
                onEditSession: { appState.editSession($0) }
            )
                .environmentObject(appState)   // 真实会话层（Phase 3 终端接入用）
                .frame(minWidth: 1024, minHeight: 640)
                .tint(settings.accentTintColor)
                // 单一 sheet 入口（编辑器/凭据/主机密钥；多 sheet 修饰符在 macOS 会互卡）
                // v0.10.1：内容经 AppSheetFactory 构造。此前直接内联构造，sheet 继承不到
                // 上面那行 environmentObject（挂载点在其内侧之外），三个 sheet 视图读取
                // @EnvironmentObject 即断言闪退——"新建会话"必崩即此因
                .sheet(item: $appState.activeSheet) { sheet in
                    AppSheetFactory.content(sheet, appState: appState)
                }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
                    appState.saveWorkspaceSnapshot()
                }
#if DEBUG
                .onAppear {
                    // 调试：TERMFLOW_MAIN_SNAPSHOT_DARK=1 / =light 主窗口深浅色截图
                    //      （B4：深浅色一致性核对通道；只改运行时外观，不落盘到设置）
                    if let mode = ProcessInfo.processInfo.environment["TERMFLOW_MAIN_SNAPSHOT_DARK"] {
                        NSApp.appearance = NSAppearance(named: mode == "1" ? .darkAqua : .aqua)
                        TerminalSettings.debugAppearanceOverride = (mode == "1") ? "dark" : "light"
                    }
                    // 调试：TERMFLOW_MAIN_SNAPSHOT=/path.png 上屏稳定后截主窗口 PNG 并退出
                    //      （右侧导航/页面切换的视觉核对通道，与设置窗截图共用 dlsym 取图）
                    if let pngPath = ProcessInfo.processInfo.environment["TERMFLOW_MAIN_SNAPSHOT"] {
                        let delay = ProcessInfo.processInfo.environment["TERMFLOW_MAIN_SNAPSHOT_DELAY"]
                            .flatMap(Double.init) ?? 2.2
                        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                            let sheet = NSApp.windows.first { $0.sheetParent != nil && $0.isVisible }
                            let preferKey = ProcessInfo.processInfo.environment["TERMFLOW_MAIN_SNAPSHOT_KEY"] == "1"
                            let settingsWindow = preferKey ? NSApp.windows.first(where: {
                                TermFlowAppDelegate.isSettingsWindow($0) && $0.isVisible
                            }) : nil
                            let keyWindow = preferKey ? NSApp.keyWindow : nil
                            guard let window = sheet
                                ?? settingsWindow
                                ?? keyWindow.flatMap({ $0.isVisible && $0.frame.width > 400 ? $0 : nil })
                                ?? NSApp.windows
                                .filter({ $0.isVisible && $0.frame.width > 600 })
                                .max(by: { $0.frame.width < $1.frame.width }) else {
                                print("MAIN_SNAPSHOT_FAIL no-window")
                                NSApp.terminate(nil)
                                return
                            }
                            NSApp.setActivationPolicy(.regular)
                            NSApp.activate(ignoringOtherApps: true)
                            if sheet == nil { window.makeKeyAndOrderFront(nil) }
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) {
                                if ProcessInfo.processInfo.environment["TERMFLOW_MAIN_SNAPSHOT_POPOVER"] == "1",
                                   let popover = NSApp.windows.first(where: {
                                       $0.isVisible && $0.className.contains("Popover")
                                   }) {
                                    TermFlowAppDelegate.captureWindowFramePNG(popover, toPath: pngPath)
                                } else if ProcessInfo.processInfo.environment["TERMFLOW_MAIN_SNAPSHOT_UNION"] == "1" {
                                    TermFlowAppDelegate.captureVisibleWindowsUnionPNG(toPath: pngPath)
                                } else {
                                    TermFlowAppDelegate.captureWindowFramePNG(window, toPath: pngPath)
                                }
                                if ProcessInfo.processInfo.environment["TERMFLOW_SNAPSHOT_HARD_EXIT"] == "1" {
                                    exit(0)
                                }
                                NSApp.terminate(nil)
                            }
                        }
                    }
                    // 调试：XTERM_AUTOCONNECT="host|port|user|password[|proto]" 启动后自动连接
                    //      （真机全链路排查通道——RDP 走探针/证书/askpass 完整编排）
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                        appState.autoConnectForDebugIfRequested()
                    }
                    // 调试：TERMFLOW_OPEN_EDITOR=1 启动后打开「新建会话」sheet（真实窗口截图核对用）
                    //      TERMFLOW_EDITOR_PROTO=vnc 可指定初始协议页
                    guard ProcessInfo.processInfo.environment["TERMFLOW_OPEN_EDITOR"] == "1" else { return }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                        appState.createSession()
                        if let raw = ProcessInfo.processInfo.environment["TERMFLOW_EDITOR_PROTO"],
                           let proto = SessionProtocol(rawValue: raw),
                           case .editor(let model)? = appState.activeSheet {
                            model.config.proto = proto
                            if let port = proto.defaultPort {
                                model.portText = String(port)
                            }
                        }
                    }
                }
#endif
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1440, height: 900)
        // v0.11.2：面板折叠/展开从工具栏常驻按钮迁到菜单栏“视图”菜单（用户反馈：易误点）
        // v0.23.0：菜单栏整体汉化——显式替换 App 菜单系统项（关于/设置/隐藏/退出），
        //          避免无本地化资源时回退英文；Info.plist 同时声明中文开发区域（见打包脚本）
        .commands {
            CommandGroup(replacing: .appInfo) {
                AboutTermFlowCommand()
            }
            // v0.28.66：快捷键可在 设置 › 快捷键 中录制，菜单栏同步显示当前组合
            CommandGroup(replacing: .appSettings) {
                SettingsMenuCommand()
            }
            CommandGroup(replacing: .appVisibility) {
                Button("隐藏 TermFlow") {
                    NSApp.hide(nil)
                }
                .keyboardShortcut(shortcuts.combo(for: .hideApp).keyEquivalent,
                                  modifiers: shortcuts.combo(for: .hideApp).eventModifiers)

                Button("隐藏其他") {
                    NSApp.hideOtherApplications(nil)
                }
                .keyboardShortcut(shortcuts.combo(for: .hideOthers).keyEquivalent,
                                  modifiers: shortcuts.combo(for: .hideOthers).eventModifiers)

                Button("全部显示") {
                    NSApp.unhideAllApplications(nil)
                }
            }
            CommandGroup(replacing: .appTermination) {
                Button("退出 TermFlow") {
                    NSApp.terminate(nil)
                }
                .keyboardShortcut(shortcuts.combo(for: .quit).keyEquivalent,
                                  modifiers: shortcuts.combo(for: .quit).eventModifiers)
            }
            // 移除落入「帮助」的英文默认项 Toggle Sidebar（本项目无系统侧栏）
            CommandGroup(replacing: .sidebar) {
                EmptyView()
            }
            // 面板开关并入系统「显示」菜单（避免与默认空「显示」菜单重复）
            CommandGroup(after: .toolbar) {
                PanelMenuCommands()
            }
        }

        // v0.28.79：设置改用普通 Window 场景（hiddenTitleBar），与主工作台同一套融合形态。
        // 系统 Settings 场景会把窗口形态重置回「不透明标题栏 + 分隔线」
        // （实测激活时 titlebarAppearsTransparent=false / separator=.line），
        // 且其 SettingsStyleContext 会给根视图叠加 28pt 顶部安全区，
        // 导致侧栏/分隔线无法通顶——这是反复出现横向断层的根因。
        Window(TermFlowAppDelegate.settingsWindowTitle, id: TermFlowAppDelegate.settingsWindowID) {
            SettingsView()
                .frame(minWidth: 780, minHeight: 560)
                .tint(settings.accentTintColor)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 900, height: 680)

        // v0.28.67：命令补全管理（命令补全的置顶/频次/加锁/删除 + 自定义命令）
        // B4：窗口标题由「命令管理」改为「命令补全管理」——旧「命令管理」弹窗已删除，
        //     再用同名会让用户把两个不同语义的东西当成同一个入口。
        Window("命令补全管理", id: CommandCompletionManagerView.windowID) {
            CommandCompletionManagerView()
                .tint(settings.accentTintColor)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 780, height: 600)

        // B4：命令中心 —— 主页面唯一的命令入口。
        // 内含两个明确的功能：快捷命令（查找 / 管理 / 使用）与命令补全（输入时的智能辅助）。
        // 旧的「命令管理」弹窗已被它吸收并删除；命令补全的内容管理从设置页迁移到
        // 命令中心的「命令补全」区（设置页只保留行为配置）。
        Window(CommandCenterWindow.title, id: CommandCenterWindow.windowID) {
            CommandCenterView()
                .environmentObject(appState)
                .frame(minWidth: 900, minHeight: 560)
                .tint(settings.accentTintColor)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1120, height: 720)

        // v0.13.0：SFTP 浏览器窗口（本地 ↔ 远程；双向拖拽 / 智能上传 / 断点续传 / 预览 / Chmod）
        // v0.19.2：改名「SFTP 浏览器」；红绿灯融合（同主窗口）；外观跟随设置的字体/颜色外观项
        WindowGroup(TermFlowAppDelegate.sftpBrowserWindowTitle, id: "sftp-dual", for: UUID.self) { $configID in
            SFTPDualPaneWindow(configID: configID)
                .environmentObject(appState)
                .tint(settings.accentTintColor)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1120, height: 680)

        // Phase 4：RDP 拖出独立窗口（移动语义——从 Tab 移除、引擎不中断，
        // 本窗口接管渲染；关闭窗口即断开）。窗口标题常量与 sftp 同步维护。
        WindowGroup(TermFlowAppDelegate.rdpStandaloneWindowTitle, id: "rdp-window", for: UUID.self) { $sessionID in
            RDPStandaloneWindow(sessionID: sessionID)
                .environmentObject(appState)
                .tint(settings.accentTintColor)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1280, height: 820)
    }
}

// MARK: - 应用菜单控制（v0.23.0 汉化）

/// 应用菜单「设置…」（⌘, 可在设置中录制）
/// 设置窗口已改为普通 Window 场景，必须经由 openWindow 打开。
struct SettingsMenuCommand: View {
    @Environment(\.openWindow) private var openWindow
    @ObservedObject private var shortcuts = ShortcutStore.shared

    var body: some View {
        Button("设置…") {
            openWindow(id: TermFlowAppDelegate.settingsWindowID)
        }
        .keyboardShortcut(shortcuts.combo(for: .openSettings).keyEquivalent,
                          modifiers: shortcuts.combo(for: .openSettings).eventModifiers)
    }
}

/// 「关于 TermFlow」：打开设置窗口并定位到「关于」分类
/// （SettingsView 尚未创建时通过 pendingSection 记录目标分类，窗口出现后生效）
struct AboutTermFlowCommand: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("关于 TermFlow") {
            SettingsView.pendingSection = .about
            NotificationCenter.default.post(name: .termFlowShowAbout, object: nil)
            openWindow(id: TermFlowAppDelegate.settingsWindowID)
        }
    }
}

// MARK: - 视图菜单控制桥（FocusedValue：菜单栏 ↔ 主窗口工作台上下文）
// v0.11.2：设置改独立窗口（可关闭）；工具栏不再常驻折叠面板按钮；
// 面板开关由菜单栏承载，仅主工作台窗口激活时可用。
struct WorkspacePanelController {
    let leftVisible: Bool
    let rightVisible: Bool
    /// 右侧功能面板展开权限（无标签时展开项置灰；收起不受限）
    let rightExpandAllowed: Bool
    let toggleLeft: () -> Void
    let toggleRight: () -> Void
    let resetLayout: () -> Void
}

struct WorkspacePanelControllerKey: FocusedValueKey {
    typealias Value = WorkspacePanelController
}

extension FocusedValues {
    var workspacePanels: WorkspacePanelController? {
        get { self[WorkspacePanelControllerKey.self] }
        set { self[WorkspacePanelControllerKey.self] = newValue }
    }
}

/// 菜单栏「视图」菜单：面板折叠/展开/重置（主窗口未激活时置灰）
struct PanelMenuCommands: View {
    @FocusedValue(\.workspacePanels) private var panels

    var body: some View {
        Button(panels?.leftVisible == true ? "折叠左侧文件面板" : "展开左侧文件面板") {
            panels?.toggleLeft()
        }
        .disabled(panels == nil)

        Button(panels?.rightVisible == true ? "折叠右侧功能面板" : "展开右侧功能面板") {
            panels?.toggleRight()
        }
        .disabled(panels == nil || (!(panels?.rightVisible ?? false) && !(panels?.rightExpandAllowed ?? false)))
        .help(panels?.rightExpandAllowed == false && panels?.rightVisible == false
              ? "打开会话标签后可查看实时监控与 AI 助手" : "")

        Divider()

        Button("重置布局（默认面板与宽度）") {
            panels?.resetLayout()
        }
        .disabled(panels == nil)
    }
}
