import SwiftUI
import AppKit

/// 主窗口标题栏融合处理：
/// SwiftUI `.hiddenTitleBar` 隐藏标题但标题栏区域仍渲染系统底色（实测 macOS 27.2 SDK）。
/// 这里补齐 AppKit 三件套：titlebarAppearsTransparent + titleVisibility.hidden + fullSizeContentView，
/// 让红绿灯直接浮在应用自身表面（macOS 26/27 融合式布局）。
final class XTermAppDelegate: NSObject, NSApplicationDelegate {

    static let mainWindowTitle = "TermFlow"
    /// SFTP 浏览器窗口标题（与 WindowGroup 名保持同步，红绿灯融合识别用）
    static let sftpBrowserWindowTitle = "SFTP 浏览器"

    func applicationDidFinishLaunching(_ notification: Notification) {
        applyFusedTitleBar()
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

    private func applyFusedTitleBar() {
        for window in NSApplication.shared.windows {
            fusedTitleBar(window)
        }
    }

    /// 融合式窗口识别：主工作台或 SFTP 浏览器（标题或宿主视图类型；SwiftUI
    /// 首次变 key 之后才赋标题，双条件防错过首个时机）
    private func isFusedWindow(_ window: NSWindow) -> Bool {
        if window.title == Self.mainWindowTitle || window.title == Self.sftpBrowserWindowTitle {
            return true
        }
        let contentTypeName = String(describing: type(of: window.contentView))
        return contentTypeName.contains("MainWorkspaceView") || contentTypeName.contains("SFTPDualPaneWindow")
    }

    /// 主工作台与 SFTP 浏览器窗口融合处理（Settings 等场景窗口保持系统原生样式）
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
                // @EnvironmentObject 即断言闪退——"新建连接"必崩即此因
                .sheet(item: $appState.activeSheet) { sheet in
                    AppSheetFactory.content(sheet, appState: appState)
                }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
                    appState.saveWorkspaceSnapshot()
                }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1440, height: 900)
        // v0.11.2：面板折叠/展开从工具栏常驻按钮迁到菜单栏“视图”菜单（用户反馈：易误点）
        .commands {
            CommandMenu("视图") {
                PanelMenuCommands()
            }
        }

        Settings {
            SettingsView()
        }
        .defaultSize(width: 860, height: 700)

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

// MARK: - 视图菜单控制桥（FocusedValue：菜单栏 ↔ 主窗口工作台上下文）
// v0.11.2：设置改独立窗口（可关闭）；工具栏不再常驻折叠面板按钮；
// 面板开关由菜单栏承载，仅主工作台窗口激活时可用。
struct WorkspacePanelController {
    let leftVisible: Bool
    let rightVisible: Bool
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
        .disabled(panels == nil)

        Divider()

        Button("重置布局（默认面板与宽度）") {
            panels?.resetLayout()
        }
        .disabled(panels == nil)
    }
}
