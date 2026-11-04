import SwiftUI
import AppKit

/// 主窗口标题栏融合处理：
/// SwiftUI `.hiddenTitleBar` 隐藏标题但标题栏区域仍渲染系统底色（实测 macOS 27.2 SDK）。
/// 这里补齐 AppKit 三件套：titlebarAppearsTransparent + titleVisibility.hidden + fullSizeContentView，
/// 让红绿灯直接浮在应用自身表面（macOS 26/27 融合式布局）。
final class XTermAppDelegate: NSObject, NSApplicationDelegate {

    static let mainWindowTitle = "TermFlow"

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

    /// 主工作台窗口识别：标题为 TermFlow，或宿主视图树含 MainWorkspaceView（标题未赋值时的兜底）
    private func isMainWorkspaceWindow(_ window: NSWindow) -> Bool {
        if window.title == Self.mainWindowTitle { return true }
        let contentTypeName = String(describing: type(of: window.contentView))
        return contentTypeName.contains("MainWorkspaceView")
    }

    /// 仅处理主工作台窗口（Settings 等场景窗口保持系统原生样式）
    private func fusedTitleBar(_ window: NSWindow) {
        guard isMainWorkspaceWindow(window) else { return }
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
                .sheet(item: $appState.activeSheet) { sheet in
                    switch sheet {
                    case .editor(let model):
                        SessionEditorView(model: model)
                            .frame(minWidth: 460, minHeight: 420)
                    case .credentials(let model):
                        CredentialPromptView(model: model)
                    case .hostKey(let model):
                        HostKeyPromptView(model: model)
                    }
                }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
                    appState.saveWorkspaceSnapshot()
                }
        }
        .windowStyle(.hiddenTitleBar)

        Settings {
            SettingsView()
        }
    }
}
