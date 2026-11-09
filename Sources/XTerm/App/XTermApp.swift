import SwiftUI
import AppKit

/// 主窗口标题栏融合处理：
/// SwiftUI `.hiddenTitleBar` 隐藏标题但标题栏区域仍渲染系统底色（实测 macOS 27.2 SDK）。
/// 这里补齐 AppKit 三件套：titlebarAppearsTransparent + titleVisibility.hidden + fullSizeContentView，
/// 让红绿灯直接浮在应用自身表面（macOS 26/27 融合式布局）。
@MainActor
final class XTermAppDelegate: NSObject, NSApplicationDelegate {

    static let mainWindowTitle = "TermFlow"

#if DEBUG
    /// 调试设置窗口（截图核对用，避免被释放）
    private var debugSettingsWindow: NSWindow?
#endif
    /// SFTP 浏览器窗口标题（与 WindowGroup 名保持同步，红绿灯融合识别用）
    static let sftpBrowserWindowTitle = "SFTP 浏览器"
    /// v0.28.11：设置窗口标题（SwiftUI Settings 场景按系统区域给出；中文环境实测为「设置」，
    /// 英文环境为 Settings——isFusedWindow 双标题匹配）
    static let settingsWindowTitle = "设置"

    func applicationDidFinishLaunching(_ notification: Notification) {
        applyFusedTitleBar()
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
#if DEBUG
        // 调试：TERMFLOW_SETTINGS_WINDOW=general|about 启动后以真实窗口渲染设置页（截图核对 Liquid Glass 用）
        if let target = ProcessInfo.processInfo.environment["TERMFLOW_SETTINGS_WINDOW"] {
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(900))
                let sections: [String: SettingsView.SettingsSection] = [
                    "general": .general, "theme": .theme, "color": .color,
                    "typography": .typography, "cursor": .cursor,
                    "highlighting": .highlighting, "about": .about,
                ]
                if let target = sections[target] { SettingsView.pendingSection = target }
                let window = NSWindow(
                    contentRect: NSRect(x: 0, y: 0, width: 980, height: 760),
                    styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
                    backing: .buffered,
                    defer: false
                )
                window.title = "设置"
                window.titlebarAppearsTransparent = true
                window.contentView = NSHostingView(rootView: SettingsView())
                window.isReleasedWhenClosed = false
                window.center()
                NSApp.activate(ignoringOtherApps: true)
                window.makeKeyAndOrderFront(nil)
                self?.debugSettingsWindow = window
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

    /// 移除菜单栏中的系统残留项：本项目未使用 NavigationSplitView，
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

    /// 融合式窗口识别：主工作台、SFTP 浏览器或设置窗口（标题或宿主视图类型；SwiftUI
    /// 首次变 key 之后才赋标题，双条件防错过首个时机）。v0.28.11：设置窗口纳入
    /// 融合式——用户要求对齐 macOS 26/27 设计（侧栏通顶、红绿灯悬浮其上，
    /// 系统设置 App 形态；SwiftUI Settings 场景默认带旧式标题栏条）
    private func isFusedWindow(_ window: NSWindow) -> Bool {
        if window.title == Self.mainWindowTitle
            || window.title == Self.sftpBrowserWindowTitle
            || window.title == Self.settingsWindowTitle
            || window.title == "Settings" {   // 英文系统环境回退标题
            return true
        }
        let contentTypeName = String(describing: type(of: window.contentView))
        return contentTypeName.contains("MainWorkspaceView")
            || contentTypeName.contains("SFTPDualPaneWindow")
            || contentTypeName.contains("SettingsView")
    }

    /// 主工作台 / SFTP 浏览器 / 设置窗口融合处理（其余场景窗口保持系统原生样式）
    private func fusedTitleBar(_ window: NSWindow) {
        guard isFusedWindow(window) else { return }
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        if !window.styleMask.contains(.fullSizeContentView) {
            window.styleMask.insert(.fullSizeContentView)
        }
    }
}

@main
struct XTermApp: App {
    @NSApplicationDelegateAdaptor(XTermAppDelegate.self) var appDelegate
    @StateObject private var appState = AppState()
    @StateObject private var snippetStore = SnippetStore()

    init() {
        // P2（RDP 认证改造）：askpass helper 模式拦截——本进程被 FreeRDP popen 拉起
        //（FREERDP_ASKPASS 契约，argv 含 --askpass）时，完成 UDS 问答后直接退出，
        // 绝不进入 AppKit/SwiftUI 启动路径。必须在任何应用状态构造前执行；
        // 非 helper 形态安静返回，正常启动不受影响。
        RDPAskpassHelper.interceptIfRequested()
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
                .frame(minWidth: 1080, minHeight: 640)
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
            CommandGroup(replacing: .appVisibility) {
                Button("隐藏 TermFlow") {
                    NSApp.hide(nil)
                }
                .keyboardShortcut("h", modifiers: .command)

                Button("隐藏其他") {
                    NSApp.hideOtherApplications(nil)
                }
                .keyboardShortcut("h", modifiers: [.command, .option])

                Button("全部显示") {
                    NSApp.unhideAllApplications(nil)
                }
            }
            CommandGroup(replacing: .appTermination) {
                Button("退出 TermFlow") {
                    NSApp.terminate(nil)
                }
                .keyboardShortcut("q", modifiers: .command)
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

        Settings {
            SettingsView()
        }
        .defaultSize(width: 980, height: 760)

        // v0.13.0：SFTP 浏览器窗口（本地 ↔ 远程；双向拖拽 / 智能上传 / 断点续传 / 预览 / Chmod）
        // v0.19.2：改名「SFTP 浏览器」；红绿灯融合（同主窗口）；外观跟随设置的字体/颜色外观项
        WindowGroup(XTermAppDelegate.sftpBrowserWindowTitle, id: "sftp-dual", for: UUID.self) { $configID in
            SFTPDualPaneWindow(configID: configID)
                .environmentObject(appState)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1120, height: 680)
    }
}

// MARK: - 应用菜单控制（v0.23.0 汉化）

/// 「关于 TermFlow」：打开设置窗口并定位到「关于」分类
/// （SettingsView 尚未创建时通过 pendingSection 记录目标分类，窗口出现后生效）
struct AboutTermFlowCommand: View {
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        Button("关于 TermFlow") {
            SettingsView.pendingSection = .about
            NotificationCenter.default.post(name: .termFlowShowAbout, object: nil)
            openSettings()
        }
    }
}

// MARK: - 视图菜单控制桥（FocusedValue：菜单栏 ↔ 主窗口工作台上下文）
// v0.11.2：设置改独立窗口（可关闭）；工具栏不再常驻折叠面板按钮；
// 面板开关由菜单栏承载，仅主工作台窗口激活时可用。
struct WorkspacePanelController {
    let leftVisible: Bool
    let rightVisible: Bool
    /// v0.28.4：右栏监控展开权限（无连接时展开项置灰；收起不受限）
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

        Button(panels?.rightVisible == true ? "折叠右侧监控面板" : "展开右侧监控面板") {
            panels?.toggleRight()
        }
        .disabled(panels == nil || (!(panels?.rightVisible ?? false) && !(panels?.rightExpandAllowed ?? false)))
        .help(panels?.rightExpandAllowed == false && panels?.rightVisible == false
              ? "连接服务器后可查看实时监控" : "")

        Divider()

        Button("重置布局（默认面板与宽度）") {
            panels?.resetLayout()
        }
        .disabled(panels == nil)
    }
}
