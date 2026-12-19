import SwiftUI
import AppKit
import CoreImage

// MARK: - 设置页（参考 ArcZip 式分组卡片布局重做）
// 视觉结构（对齐用户提供的参考截图）：
//  - 左侧窄侧栏：顶部应用图标 + 名称；导航项「图标 + 文字」，选中态为白色圆角胶囊；
//  - 右侧内容：大标题 → 分组小标签 → 白色圆角卡片；卡片内每行「标题 + 简短说明 + 右侧控件」，
//    行间为内缩细分隔线；
//  - 关于页：居中应用图标 + 名称 + 版本卡片 + 居中「查看开源许可」按钮，不显示大标题；
//  - 全部文字说明压缩为行内副标题，不再使用 Form 的 Section footer 长段落；
//  - 设置项与 UserDefaults 键完全保持不变，仅重排视觉层。

// MARK: - 设置窗口位置固定
//
// 原生做法：为设置窗口设置 frame autosave name。
//  - 首次打开（无已保存 frame）居中到主屏；
//  - 之后由 AppKit 自动恢复上次位置/尺寸；
//  - 关闭时显式保存一次，保证关闭再打开不跳位；
//  - 仅处理窗口 frame，不参与内容布局，切换分区不会触发任何移动。

private enum SettingsWindowFrame {
    static let autosaveName = "TermFlowSettingsWindow"

    private static var defaultsKey: String {
        "NSWindow Frame \(autosaveName)"
    }

    static func apply(to window: NSWindow) {
        let hasSavedFrame = UserDefaults.standard.string(forKey: defaultsKey) != nil
        if window.frameAutosaveName == autosaveName {
            // 同一个 NSWindow 再次上屏（关闭后再打开）时主动恢复一次，
            // 防止 SwiftUI 场景刷新把窗口放回随机位置。
            if hasSavedFrame {
                _ = window.setFrameUsingName(autosaveName)
            } else {
                centerOnMainScreen(window)
            }
            return
        }
        let registered = window.setFrameAutosaveName(autosaveName)
        if !hasSavedFrame || !registered {
            centerOnMainScreen(window)
        }
    }

    /// 首次打开时 SwiftUI 可能在视图挂接后再次设置 frame；
    /// 仅在仍无保存记录时补一次居中，已有记录则绝不移动。
    static func reinforceInitialCenter(for window: NSWindow) {
        guard window.frameAutosaveName == autosaveName else { return }
        guard UserDefaults.standard.string(forKey: defaultsKey) == nil else { return }
        centerOnMainScreen(window)
    }

    static func save(_ window: NSWindow) {
        guard window.frameAutosaveName == autosaveName else { return }
        window.saveFrame(usingName: autosaveName)
    }

    private static func centerOnMainScreen(_ window: NSWindow) {
        guard let visible = (NSScreen.main ?? window.screen)?.visibleFrame else { return }
        let size = window.frame.size
        window.setFrameOrigin(NSPoint(x: visible.midX - size.width / 2,
                                      y: visible.midY - size.height / 2))
    }
}

// MARK: - 居中弹层呈现

@MainActor
private final class SettingsPresentationModel: ObservableObject {
    @Published var isOverlay = false
    @Published var backgroundImage: NSImage?
    weak var window: NSWindow?
    var onBeforeClose: (() -> Void)?

    func close() {
        guard let window else { return }
        onBeforeClose?()
        if window.styleMask.contains(.closable) {
            window.performClose(nil)
        } else {
            window.orderOut(nil)
        }
    }
}

/// 抓取主窗口画面并做高斯模糊，仅作为设置弹层背景；主窗口内容本身不做改动，关闭即恢复。
private enum SettingsBackdropCapture {
    static func blurredImage(of window: NSWindow, blurRadius: CGFloat = 8) -> NSImage? {
        guard let cgImage = captureWindowImage(window) else { return nil }
        let input = CIImage(cgImage: cgImage)
        let scale = CGFloat(cgImage.width) / max(1, window.frame.width)
        let output = input
            .clampedToExtent()
            .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: blurRadius * scale])
            .cropped(to: input.extent)
        let context = CIContext(options: [.useSoftwareRenderer: false])
        guard let blurred = context.createCGImage(output, from: input.extent) else { return nil }
        return NSImage(cgImage: blurred, size: window.frame.size)
    }

    private static func captureWindowImage(_ window: NSWindow) -> CGImage? {
        let windowNumber = window.windowNumber
        guard windowNumber >= 0 else { return nil }
        // CGWindowListCreateImage 在 macOS 15 SDK 起被标为 obsoleted，运行时符号仍可用。
        typealias CreateImageFn = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?
        guard let coreGraphics = dlopen(
            "/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", RTLD_LAZY
        ), let symbol = dlsym(coreGraphics, "CGWindowListCreateImage") else { return nil }
        let createImage = unsafeBitCast(symbol, to: CreateImageFn.self)
        // IncludingWindow = 1<<3；BoundsIgnoreFraming | BestResolution = (1<<0) | (1<<3)
        return createImage(.null, 1 << 3, UInt32(windowNumber), (1 << 0) | (1 << 3))?
            .takeRetainedValue()
    }
}

struct SettingsView: View {
    @ObservedObject private var settings = TerminalSettings.shared
    @State private var monoFamilies: [String] = []
    /// 本机可用 shell（设置 → 终端 → 本地终端）
    @State private var localShells: [LocalShell] = []
    @State private var section: SettingsSection = .general
    /// 一级分区内的分段页（合并后不再用侧栏二级项）
    @State private var terminalTab: TerminalHubTab = .appearance
    @State private var connectionsTab: ConnectionsHubTab = .remote
    @State private var efficiencyTab: EfficiencyHubTab = .quickCommands
    @State private var aiTab: AIHubTab = .service
    /// 设置项搜索：只过滤一级分区（含关键词），结果仍落在同一个页面
    @State private var settingsQuery = ""
    /// 关于页「查看开源许可」弹窗
    @State private var showLicenses = false
    @State private var logCleanupNotice: String?
    /// 关于页应用内更新状态（Sparkle 2，TF-AUTO-UPDATE-01）
    @ObservedObject private var updates = UpdateManager.shared
    /// 挂窗后切换为“主窗口居中弹层”呈现（离屏渲染/无主窗口时保持原整页布局）
    @StateObject private var presentation = SettingsPresentationModel()

    /// App 菜单「关于 TermFlow」打开设置窗口时的目标分类（窗口尚未创建时先记录）
    static var pendingSection: SettingsSection?

#if DEBUG
    /// B4 视觉核对：离屏截图通道直接指定初始分区
    ///
    /// `.onAppear` 里的环境变量分支在**离屏渲染**时不保证触发（视图未真正入窗），
    /// 因此离屏通道改用这个显式注入口，保证截到的就是目标分区。
    static var debugInitialSection: SettingsSection?
    /// 同理：指定一级分区内的分段页（终端 → 排版与光标等）
    static var debugInitialTerminalTab: TerminalHubTab?

    init() {
        if let target = SettingsView.debugInitialSection {
            _section = State(initialValue: target)
        }
        if let tab = SettingsView.debugInitialTerminalTab {
            _terminalTab = State(initialValue: tab)
        }
    }
#endif

    /// AI 助手分组下的设置页（折叠/展开用）
    static func isAISection(_ section: SettingsSection) -> Bool {
        switch section {
        case .aiService, .aiSkills, .aiPolicy, .aiAudit: return true
        default: return false
        }
    }

    enum SettingsSection: String, CaseIterable, Identifiable {
        case general = "通用"
        /// 应用外观（仅 TermFlow 窗口/侧栏/设置页/工具栏/弹窗）
        case appearance = "外观"
        /// 终端：外观（字体/光标/主题/滚动/内边距）+ 本地终端 + 行为
        case terminal = "终端"
        case enhancements = "终端增强"
        /// 快捷命令管理（查看/搜索/增删改/分类/参数/描述/收藏）—— 从命令中心迁回设置
        case quickCommands = "快捷命令"
        /// 命令补全行为配置（字段沿用原有实现，不新增配置项）
        case commandCompletion = "命令补全"
        /// 终端文本识别与着色规则
        case highlight = "高亮规则"
        case connections = "连接"
        case shortcuts = "快捷键"
        case sftp = "SFTP"
        /// 会话日志、截图/录屏、诊断日志
        case logs = "日志与录屏"
        case aiService = "AI 服务"
        case aiSkills = "技能管理"
        case aiPolicy = "安全策略"
        case aiAudit = "安全审计"
        case monitor = "监控"
        case about = "关于"

        var id: String { rawValue }

        /// 侧栏分组（顺序即展示顺序）
        /// 简化原则：一级只保留 7 个「目的地」，同类项合并进页内分段页。
        static let navGroups: [(title: String, items: [SettingsSection])] = [
            ("应用", [.general]),
            ("终端", [.terminal]),
            ("连接与远程", [.connections]),
            ("日志与录屏", [.logs]),
            ("命令与效率", [.quickCommands]),
            ("AI 助手", [.aiService]),
            ("其他", [.about]),
        ]

        /// 侧栏与页标题（一级分区使用合并后的名字；二级枚举仍保留用于导航兼容）
        var navTitle: String {
            switch self {
            case .general: return "应用"
            case .terminal: return "终端"
            case .connections: return "连接与远程"
            case .quickCommands: return "命令与效率"
            case .aiService: return "AI 助手"
            default: return rawValue
            }
        }

        /// 搜索关键词：让「字体 / 配色 / 代理 / 审计」等词能直接落到对应一级分区
        var searchKeywords: String {
            switch self {
            case .general:
                return "应用 通用 外观 窗口 语言 强调色 深浅色 退出"
            case .terminal:
                return "终端 字体 字号 行距 光标 滚动 回滚 内边距 主题 配色 ANSI 前景 背景 选区 本地 Shell 高亮 语义"
            case .connections:
                return "连接 SSH RDP 远程桌面 VNC SFTP 监控 代理 超时 分辨率 音频 剪贴板 只读 证书"
            case .logs:
                return "日志 录屏 截图 诊断 保留 容量 清理 会话记录"
            case .quickCommands:
                return "命令 快捷命令 补全 快捷键 录制 参数 收藏 分类"
            case .aiService:
                return "AI 服务 模型 技能 安全策略 审计 工具调用 权限"
            case .about:
                return "关于 版本 更新 许可 开源 版权"
            default:
                return rawValue
            }
        }

        /// 二级分区 → 一级目的地的归一化（外部通知/调试入口仍可能带旧 key）
        var canonical: SettingsSection {
            switch self {
            case .appearance: return .general
            case .enhancements, .highlight: return .terminal
            case .sftp, .monitor: return .connections
            case .commandCompletion, .shortcuts: return .quickCommands
            case .aiSkills, .aiPolicy, .aiAudit: return .aiService
            default: return self
            }
        }

        func matches(_ query: String) -> Bool {
            let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !q.isEmpty else { return true }
            return navTitle.lowercased().contains(q) || searchKeywords.lowercased().contains(q)
        }

        /// 侧栏图标（SF Symbols）
        var icon: String {
            switch self {
            case .general: return "gearshape"
            case .appearance: return "macwindow"
            case .terminal: return "terminal"
            case .enhancements: return "wand.and.stars"
            case .quickCommands: return "bolt"
            case .commandCompletion: return "chevron.left.forwardslash.chevron.right"
            case .highlight: return "highlighter"
            case .connections: return "server.rack"
            case .shortcuts: return "command"
            case .sftp: return "folder.badge.gearshape"
            case .logs: return "record.circle"
            case .aiService: return "sparkles"
            case .aiSkills: return "square.stack.3d.up"
            case .aiPolicy: return "shield.lefthalf.filled"
            case .aiAudit: return "list.bullet.rectangle.portrait"
            case .monitor: return "waveform.path.ecg"
            case .about: return "info.circle"
            }
        }

        /// ASCII 标识（调试环境变量通道与测试存档命名；rawValue 为中文展示名）
        var key: String {
            switch self {
            case .general: return "general"
            case .appearance: return "appearance"
            case .terminal: return "terminal"
            case .enhancements: return "enhancements"
            case .quickCommands: return "quick-commands"
            case .commandCompletion: return "command-completion"
            case .highlight: return "highlight"
            case .connections: return "connections"
            case .shortcuts: return "shortcuts"
            case .sftp: return "sftp"
            case .logs: return "logs"
            case .aiService: return "ai"
            case .aiSkills: return "ai-skills"
            case .aiPolicy: return "ai-policy"
            case .aiAudit: return "ai-audit"
            case .monitor: return "monitor"
            case .about: return "about"
            }
        }
    }

    // MARK: - 一级分区内的分段页

    enum TerminalHubTab: String, CaseIterable {
        case appearance = "外观与配色"
        case typography = "排版与光标"
        case local = "本地终端"
        case highlight = "高亮"

        var icon: String {
            switch self {
            case .appearance: return "paintpalette"
            // textformat 在中文环境会解析成本地化字形「格式」，看起来像残留文字；
            // 改用不随语言变化的对齐图标，保持与其他页签一致的图标形态。
            case .typography: return "text.alignleft"
            case .local: return "terminal"
            case .highlight: return "highlighter"
            }
        }
    }

    enum ConnectionsHubTab: String, CaseIterable {
        case remote = "远程连接"
        case sftp = "SFTP"
        case monitor = "监控"

        var icon: String {
            switch self {
            case .remote: return "server.rack"
            case .sftp: return "folder.badge.gearshape"
            case .monitor: return "waveform.path.ecg"
            }
        }
    }

    enum EfficiencyHubTab: String, CaseIterable {
        case quickCommands = "快捷命令"
        case completion = "命令补全"
        case shortcuts = "快捷键"

        var icon: String {
            switch self {
            case .quickCommands: return "bolt"
            case .completion: return "chevron.left.forwardslash.chevron.right"
            case .shortcuts: return "command"
            }
        }
    }

    enum AIHubTab: String, CaseIterable {
        case service = "服务"
        case skills = "技能"
        case policy = "安全策略"
        case audit = "安全审计"

        var icon: String {
            switch self {
            case .service: return "sparkles"
            case .skills: return "square.stack.3d.up"
            case .policy: return "shield.lefthalf.filled"
            case .audit: return "list.bullet.rectangle.portrait"
            }
        }
    }

    var body: some View {
        Group {
            if presentation.isOverlay {
                overlayPresentation
            } else {
                windowPresentation
            }
        }
        .preferredColorScheme(settings.colorScheme)
        .onAppear {
            loadFonts()
            loadLocalShells()
#if DEBUG
            // 截图核对：直接定位到指定分区（B4：命令补全设置迁移后的核对用）
            // 放在 AI 分区之前 —— 两者都可能给出，分区定位优先
            if let raw = ProcessInfo.processInfo.environment["TERMFLOW_SETTINGS_SECTION"],
               let target = SettingsSection(rawValue: raw) {
                applyNavigation(to: target)
                return
            }
            if ProcessInfo.processInfo.environment["TERMFLOW_SETTINGS_AI"] == "1" {
                applyNavigation(to: .aiService)
                return
            }
            // 截图核对：直接打开「开源许可」弹窗
            if ProcessInfo.processInfo.environment["TERMFLOW_VERIFY_LICENSES"] == "1" {
                section = .about
                showLicenses = true
            }
#endif
            if let pending = Self.pendingSection {
                // 离屏截图 / 调试通道直接指定二级分区时保持原样，便于逐页回归；
                // 用户侧导航统一走 applyNavigation 合并到一级页面。
                section = pending
                Self.pendingSection = nil
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .termFlowNavigateSettings)) { note in
            // 已打开的设置窗直接切到目标分区（命令管理 / 配置入口从工作区跳转过来）
            guard let key = note.object as? String,
                  let target = SettingsSection.allCases.first(where: { $0.key == key }) else { return }
            applyNavigation(to: target)
        }
        .onReceive(NotificationCenter.default.publisher(for: .termFlowShowAbout)) { _ in
            section = .about
        }
        // AI 面板的配置入口：设置窗口已开时直接切页；
        // 未开时 pendingSection 会在 SettingsView 创建时生效。
        .onReceive(NotificationCenter.default.publisher(for: .termFlowShowAIService)) { _ in
            applyNavigation(to: .aiService)
        }
        .background(SettingsWindowTreatment(presentation: presentation))
    }

    private var windowPresentation: some View {
        settingsContent
            .ignoresSafeArea()
            .background(TermFlowPalette.windowBackground)
    }

    /// 主窗口居中弹层：背景虚化 + 压暗，设置卡片保持原双栏内容。
    private var overlayPresentation: some View {
        GeometryReader { geo in
            let cardWidth = min(900, max(560, geo.size.width - 112))
            let cardHeight = min(680, max(460, geo.size.height - 80))
            ZStack {
                if let backdrop = presentation.backgroundImage {
                    Image(nsImage: backdrop)
                        .resizable()
                        .scaledToFill()
                        .frame(width: geo.size.width, height: geo.size.height)
                        .clipped()
                }

                Color.black
                    .opacity(settings.colorScheme == .dark ? 0.12 : 0.08)
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture { presentation.close() }

                settingsContent
                    .frame(width: cardWidth, height: cardHeight)
                    .background(TermFlowPalette.windowBackground)
                    .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .strokeBorder(
                                settings.colorScheme == .dark
                                    ? Color.white.opacity(0.14)
                                    : Color.black.opacity(0.08),
                                lineWidth: 1
                            )
                    }
                    .shadow(color: Color.black.opacity(0.38), radius: 38, y: 20)
                    .overlay(alignment: .topTrailing) {
                        closeButton
                            .padding(12)
                    }
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .ignoresSafeArea()
    }

    private var settingsContent: some View {
        HStack(spacing: 0) {
            sidebar
            Rectangle()
                .fill(TermFlowPalette.divider)
                .frame(width: 1)
            detail
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var closeButton: some View {
        Button(action: { presentation.close() }) {
            Image(systemName: "xmark")
                .font(.system(size: 11, weight: .semibold))
                .frame(width: 28, height: 28)
                .termFlowIconHover(tint: TermFlowPalette.textSecondary, cornerRadius: 7)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .clickableCursor()
        .help("关闭设置（Esc）")
        .accessibilityLabel("关闭设置")
        .keyboardShortcut(.cancelAction)
    }

    /// 设置窗口形态挂接：视图挂到宿主窗口时直接回调应用，见
    /// TermFlowAppDelegate.applySettingsWindowForm。
    private struct SettingsTopScrollEdgeHidden: ViewModifier {
        func body(content: Content) -> some View {
            if #available(macOS 26.0, *) {
                content.scrollEdgeEffectHidden(true, for: .top)
            } else {
                content
            }
        }
    }

    private struct SettingsWindowTreatment: NSViewRepresentable {
        let presentation: SettingsPresentationModel

        func makeNSView(context: Context) -> NSView {
            let view = TreatmentView()
            view.presentation = presentation
            return view
        }

        func updateNSView(_ view: NSView, context: Context) {
            (view as? TreatmentView)?.presentation = presentation
        }

        final class TreatmentView: NSView {
            weak var presentation: SettingsPresentationModel?
            nonisolated(unsafe) private var observers: [NSObjectProtocol] = []
            nonisolated(unsafe) private var retryWork: DispatchWorkItem?
            weak var activeSettingsWindow: NSWindow?
            weak var activeMainWindow: NSWindow?
            private var isOverlayActive = false
            private var isApplyingOverlay = false
            private static let overlayMask: NSWindow.StyleMask = [.titled, .fullSizeContentView, .closable]

            override func viewDidMoveToWindow() {
                super.viewDidMoveToWindow()
                removeObservers()
                retryWork?.cancel()
                retryWork = nil
                endOverlay(clearPresentation: true)
                presentation?.onBeforeClose = nil
                guard let window else {
                    presentation?.window = nil
                    presentation?.isOverlay = false
                    presentation?.backgroundImage = nil
                    return
                }
                presentation?.window = window
                if usesLegacySnapshotPresentation {
                    configureLegacy(window)
                } else if let main = findMainWorkspaceWindow(excluding: window) {
                    configureOverlay(window, main: main)
                } else {
                    configureLegacy(window)
                    scheduleOverlayRetry(for: window, attempt: 0)
                }
            }

            private var usesLegacySnapshotPresentation: Bool {
                let env = ProcessInfo.processInfo.environment
                return env["TERMFLOW_SETTINGS_WINDOW"] != nil || env["TERMFLOW_SETTINGS_SNAPSHOT"] != nil
            }

            private func findMainWorkspaceWindow(excluding settingsWindow: NSWindow) -> NSWindow? {
                let candidates = NSApp.windows.filter { candidate in
                    guard candidate !== settingsWindow,
                          candidate.isVisible,
                          candidate.sheetParent == nil else { return false }
                    if candidate.title == TermFlowAppDelegate.settingsWindowTitle
                        || candidate.title == "Settings"
                        || candidate.title.hasSuffix("设置")
                        || candidate.title.hasSuffix("Settings") {
                        return false
                    }
                    return true
                }
                if let main = candidates.first(where: {
                    $0.title == "TermFlow"
                        || String(describing: type(of: $0.contentView)).contains("MainWorkspaceView")
                }) {
                    return main
                }
                return candidates
                    .filter { $0.frame.width > 600 }
                    .max { $0.frame.width < $1.frame.width }
            }

            private func scheduleOverlayRetry(for window: NSWindow, attempt: Int) {
                guard attempt < 4 else { return }
                let work = DispatchWorkItem { [weak self, weak window] in
                    guard let self, let window else { return }
                    if let main = self.findMainWorkspaceWindow(excluding: window) {
                        self.removeObservers()
                        self.configureOverlay(window, main: main)
                    } else {
                        self.scheduleOverlayRetry(for: window, attempt: attempt + 1)
                    }
                }
                retryWork?.cancel()
                retryWork = work
                DispatchQueue.main.asyncAfter(deadline: .now() + (attempt == 0 ? 0.15 : 0.3),
                                              execute: work)
            }

            private func configureOverlay(_ window: NSWindow, main: NSWindow) {
                removeObservers()
                isOverlayActive = true
                activeSettingsWindow = window
                activeMainWindow = main
                presentation?.window = window
                presentation?.onBeforeClose = { [weak self, weak window] in
                    guard let self, let window, self.activeSettingsWindow === window else { return }
                    self.endOverlay(clearPresentation: true, matching: window)
                }
                if presentation?.isOverlay != true {
                    DispatchQueue.main.async { [weak self] in
                        self?.presentation?.isOverlay = true
                    }
                }
                presentation?.backgroundImage = SettingsBackdropCapture.blurredImage(of: main)
                window.parent?.removeChildWindow(window)
                main.addChildWindow(window, ordered: .above)
                applyOverlayStyle(to: window)
                syncFrame(window, to: main)
                scheduleOverlayReinforcement(window, main: main)

                let center = NotificationCenter.default
                for name in [NSWindow.didResizeNotification,
                             NSWindow.didMoveNotification,
                             NSWindow.didChangeScreenNotification,
                             NSWindow.didUpdateNotification] {
                    observers.append(center.addObserver(forName: name, object: main, queue: .main) {
                        [weak self, weak main] _ in
                        guard let self, let main, self.isOverlayActive,
                              let window = self.activeSettingsWindow, window.isVisible else { return }
                        if window.parent !== main {
                            main.addChildWindow(window, ordered: .above)
                        }
                        self.applyOverlayStyle(to: window)
                        self.syncFrame(window, to: main)
                    })
                }
                // 宿主窗口关闭时，设置弹层一并收起
                observers.append(center.addObserver(forName: NSWindow.willCloseNotification,
                                                    object: main, queue: .main) {
                    [weak self] _ in
                    guard let self, let window = self.activeSettingsWindow, window.isVisible else { return }
                    window.performClose(nil)
                })
                // SwiftUI 场景/AppDelegate 会异步重设背景色与标题栏形态，漂移时立即拉回
                observers.append(center.addObserver(forName: NSWindow.didUpdateNotification,
                                                    object: window, queue: .main) {
                    [weak self, weak window, weak main] _ in
                    guard let self, let window, let main,
                          self.isOverlayActive, self.activeSettingsWindow === window,
                          window.isVisible else { return }
                    if self.overlayStyleNeedsReset(window) {
                        self.applyOverlayStyle(to: window)
                    }
                    self.syncFrame(window, to: main)
                })
                observers.append(center.addObserver(forName: NSWindow.didBecomeKeyNotification,
                                                    object: window, queue: .main) {
                    [weak self, weak window, weak main] _ in
                    guard let self, let window, let main else { return }
                    if !self.isOverlayActive || self.activeSettingsWindow !== window {
                        self.reactivateOverlay(window, main: main)
                        return
                    }
                    for delay in [0.0, 0.06, 0.32, 0.82, 1.0] {
                        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                            [weak self, weak window, weak main] in
                            guard let self, let window, let main, self.isOverlayActive,
                                  self.activeSettingsWindow === window, window.isVisible else { return }
                            if window.parent !== main {
                                main.addChildWindow(window, ordered: .above)
                            }
                            self.applyOverlayStyle(to: window)
                            self.syncFrame(window, to: main)
                        }
                    }
                })
                observers.append(center.addObserver(forName: NSWindow.willCloseNotification,
                                                    object: window, queue: .main) {
                    [weak self, weak window] _ in
                    guard let self, let window else { return }
                    self.endOverlay(clearPresentation: true, matching: window)
                })
                observers.append(center.addObserver(forName: NSWindow.didChangeOcclusionStateNotification,
                                                    object: window, queue: .main) {
                    [weak self, weak window] _ in
                    guard let self, let window, !window.isVisible else { return }
                    self.endOverlay(clearPresentation: true, matching: window)
                })
            }

            private func reactivateOverlay(_ window: NSWindow, main: NSWindow) {
                isOverlayActive = true
                activeSettingsWindow = window
                activeMainWindow = main
                presentation?.window = window
                presentation?.onBeforeClose = { [weak self, weak window] in
                    guard let self, let window, self.activeSettingsWindow === window else { return }
                    self.endOverlay(clearPresentation: true, matching: window)
                }
                if presentation?.isOverlay != true {
                    presentation?.isOverlay = true
                }
                presentation?.backgroundImage = SettingsBackdropCapture.blurredImage(of: main)
                window.parent?.removeChildWindow(window)
                main.addChildWindow(window, ordered: .above)
                applyOverlayStyle(to: window)
                syncFrame(window, to: main)
                scheduleOverlayReinforcement(window, main: main)
            }

            private func scheduleOverlayReinforcement(_ window: NSWindow, main: NSWindow) {
                for delay in [0.05, 0.2, 0.5] {
                    DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                        [weak self, weak window, weak main] in
                        guard let self, let window, let main, self.isOverlayActive,
                              self.activeSettingsWindow === window, window.isVisible else { return }
                        self.applyOverlayStyle(to: window)
                        self.syncFrame(window, to: main)
                    }
                }
            }

            private func endOverlay(clearPresentation: Bool, matching window: NSWindow? = nil) {
                if let window, activeSettingsWindow !== window { return }
                isOverlayActive = false
                if let main = activeMainWindow, let settings = activeSettingsWindow {
                    main.removeChildWindow(settings)
                }
                activeMainWindow = nil
                activeSettingsWindow = nil
                if clearPresentation {
                    presentation?.backgroundImage = nil
                    presentation?.onBeforeClose = nil
                }
            }

            private func applyOverlayStyle(to window: NSWindow) {
                guard !isApplyingOverlay else { return }
                isApplyingOverlay = true
                defer { isApplyingOverlay = false }
                if window.styleMask != Self.overlayMask {
                    window.styleMask = Self.overlayMask
                }
                window.titlebarAppearsTransparent = true
                window.titleVisibility = .hidden
                window.titlebarSeparatorStyle = .none
                window.isOpaque = false
                window.backgroundColor = .clear
                window.hasShadow = false
                window.isMovable = false
                window.isMovableByWindowBackground = false
                for button in [NSWindow.ButtonType.closeButton,
                               .miniaturizeButton,
                               .zoomButton] {
                    window.standardWindowButton(button)?.isHidden = true
                }
            }

            private func overlayStyleNeedsReset(_ window: NSWindow) -> Bool {
                window.isOpaque
                    || (window.backgroundColor ?? .clear).alphaComponent > 0.001
                    || window.styleMask != Self.overlayMask
                    || window.hasShadow
                    || window.isMovable
                    || !window.titlebarAppearsTransparent
                    || window.titleVisibility != .hidden
                    || window.titlebarSeparatorStyle != .none
                    || window.standardWindowButton(.closeButton)?.isHidden != true
                    || window.standardWindowButton(.miniaturizeButton)?.isHidden != true
                    || window.standardWindowButton(.zoomButton)?.isHidden != true
            }

            private func syncFrame(_ window: NSWindow, to main: NSWindow) {
                guard !isApplyingOverlay else { return }
                let frame = main.frame
                if !window.frame.equalTo(frame) {
                    window.setFrame(frame, display: true)
                }
            }

            /// 调试快照通道与测试环境保留原独立整页窗口形态。
            private func configureLegacy(_ window: NSWindow) {
                removeObservers()
                isOverlayActive = false
                activeSettingsWindow = nil
                activeMainWindow = nil
                presentation?.onBeforeClose = nil
                presentation?.backgroundImage = nil
                TermFlowAppDelegate.applySettingsWindowForm(window)
                SettingsWindowFrame.apply(to: window)
                for delay in [0.05, 0.35, 0.9] {
                    DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak window] in
                        guard let window else { return }
                        TermFlowAppDelegate.applySettingsWindowForm(window)
                        SettingsWindowFrame.reinforceInitialCenter(for: window)
                    }
                }
                observers.append(NotificationCenter.default.addObserver(
                    forName: NSWindow.didUpdateNotification,
                    object: window,
                    queue: .main
                ) { [weak window] _ in
                    guard let window else { return }
                    if !window.titlebarAppearsTransparent
                        || window.titleVisibility != .hidden
                        || window.titlebarSeparatorStyle != .none {
                        TermFlowAppDelegate.applySettingsWindowForm(window)
                    }
                })
                observers.append(NotificationCenter.default.addObserver(
                    forName: NSWindow.didBecomeKeyNotification,
                    object: window,
                    queue: .main
                ) { [weak window] _ in
                    guard let window else { return }
                    for delay in [0.0, 0.05, 0.2] {
                        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                            TermFlowAppDelegate.applySettingsWindowForm(window)
                        }
                    }
                })
                observers.append(NotificationCenter.default.addObserver(
                    forName: NSWindow.willCloseNotification,
                    object: window,
                    queue: .main
                ) { [weak window] _ in
                    guard let window else { return }
                    SettingsWindowFrame.save(window)
                })
            }

            private func removeObservers() {
                for token in observers {
                    NotificationCenter.default.removeObserver(token)
                }
                observers.removeAll()
            }

            deinit {
                for token in observers {
                    NotificationCenter.default.removeObserver(token)
                }
            }
        }
    }

    // MARK: - 左侧栏

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 9) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 26, height: 26)
                Text("TermFlow")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(TermFlowPalette.textPrimary)
            }
            .padding(.leading, 20)
            .padding(.top, presentation.isOverlay ? 24 : 38)
            .padding(.bottom, 10)

            TermFlowSearchField("搜索设置项…", text: $settingsQuery, height: 28)
                .padding(.horizontal, 14)
                .padding(.bottom, 8)

            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(filteredNavGroups.enumerated()), id: \.offset) { _, group in
                        sidebarGroupHeader(group.title)
                        ForEach(group.items) { item in
                            sidebarItem(item)
                        }
                    }
                    if filteredNavGroups.isEmpty {
                        Text("没有匹配的设置项")
                            .font(.system(size: 11))
                            .foregroundStyle(TermFlowPalette.textTertiary)
                            .padding(.horizontal, 10)
                            .padding(.top, 12)
                    }
                }
            }
            .scrollIndicators(.hidden)
            .padding(.horizontal, 10)

            Spacer(minLength: 4)

            Text("版本 \(appVersion)")
                .font(.system(size: 10))
                .foregroundStyle(TermFlowPalette.textTertiary)
                .padding(.horizontal, 20)
                .padding(.bottom, 12)
        }
        .frame(width: 216)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(TermFlowPalette.windowBackground)
    }

    /// 搜索只过滤一级目的地；关键词覆盖页内主要设置项（如「字体」→ 终端）
    private var filteredNavGroups: [(title: String, items: [SettingsSection])] {
        guard !settingsQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return SettingsSection.navGroups
        }
        return SettingsSection.navGroups.compactMap { group in
            let items = group.items.filter { $0.matches(settingsQuery) }
            return items.isEmpty ? nil : (group.title, items)
        }
    }

    /// 二级分区 / 旧入口统一落到合并后的一级页面，并选中对应分段页
    private func applyNavigation(to target: SettingsSection) {
        switch target {
        case .general, .appearance:
            section = .general
        case .terminal:
            section = .terminal
        case .enhancements, .highlight:
            section = .terminal
            terminalTab = .highlight
        case .connections:
            section = .connections
            connectionsTab = .remote
        case .sftp:
            section = .connections
            connectionsTab = .sftp
        case .monitor:
            section = .connections
            connectionsTab = .monitor
        case .quickCommands:
            section = .quickCommands
            efficiencyTab = .quickCommands
        case .commandCompletion:
            section = .quickCommands
            efficiencyTab = .completion
        case .shortcuts:
            section = .quickCommands
            efficiencyTab = .shortcuts
        case .aiService:
            section = .aiService
            aiTab = .service
        case .aiSkills:
            section = .aiService
            aiTab = .skills
        case .aiPolicy:
            section = .aiService
            aiTab = .policy
        case .aiAudit:
            section = .aiService
            aiTab = .audit
        default:
            section = target
        }
    }

    /// 一级分组标题
    private func sidebarGroupHeader(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(TermFlowPalette.textTertiary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10)
            .padding(.top, 10)
            .padding(.bottom, 2)
    }

    private func sidebarItem(_ item: SettingsSection) -> some View {
        let selected = section == item
        return Button {
            applyNavigation(to: item)
        } label: {
            HStack(spacing: 10) {
                Image(systemName: item.icon)
                    .font(.system(size: 15, weight: .medium))
                    .frame(width: 20)
                    .foregroundStyle(selected ? TermFlowPalette.textPrimary : TermFlowPalette.textSecondary)
                Text(item.navTitle)
                    .font(.system(size: 13, weight: selected ? .semibold : .regular))
                    .foregroundStyle(selected ? TermFlowPalette.textPrimary : TermFlowPalette.textSecondary)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .frame(height: 30)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(selected ? TermFlowPalette.panelBackground : Color.clear)
                    .shadow(color: Color.black.opacity(selected ? 0.06 : 0), radius: 2, y: 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .clickableCursor()
    }

    // MARK: - 右侧内容

    private var detail: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                if section != .about {
                    Text(section.navTitle)
                        .font(.system(size: 28, weight: .bold))
                        .foregroundStyle(TermFlowPalette.textPrimary)
                        .padding(.top, presentation.isOverlay ? 30 : 42)
                        .padding(.bottom, 2)
                }
                pane
            }
            .padding(.horizontal, presentation.isOverlay ? 32 : 36)
            .padding(.bottom, 40)
            .frame(maxWidth: 780, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, section == .about ? (presentation.isOverlay ? 32 : 44) : 0)
        }
        .background(TermFlowPalette.windowBackground)
        // v0.28.79：内容通顶后，滚动边缘在窗口激活时会画一条横向分隔线/
        // 顶边材质；隐藏该效果，保持标题栏与页面连续（macOS 26 起可用）
        .modifier(SettingsTopScrollEdgeHidden())
    }

    @ViewBuilder
    private var pane: some View {
        switch section {
        case .general: applicationHubPane
        case .appearance: applicationAppearancePane
        case .terminal: terminalHubPane
        case .enhancements: enhancementsPane
        case .quickCommands: efficiencyHubPane
        case .commandCompletion: CommandCompletionSettingsPane()
        case .highlight: HighlightRulesSettingsPane()
        case .connections: connectionsHubPane
        case .shortcuts: shortcutsPane
        case .sftp: sftpPane
        case .logs: logsPane
        case .aiService: aiHubPane
        case .aiSkills: AISkillsSettingsPane()
        case .aiPolicy: AISecurityPolicySettingsPane()
        case .aiAudit: AISecurityAuditSettingsPane()
        case .monitor: monitorPane
        case .about: aboutPane
        }
    }

    // MARK: - 合并后的一级页面

    /// 应用：窗口 + 外观 + 语言（原来「通用」与「外观」两页合并）
    private var applicationHubPane: some View {
        applicationAppearancePane
    }

    /// 终端：外观与配色 / 排版与光标 / 本地终端 / 高亮（原来 3 个侧栏分区合并）
    private var terminalHubPane: some View {
        VStack(alignment: .leading, spacing: 18) {
            hubSegmentedPicker(items: TerminalHubTab.allCases,
                               selection: $terminalTab,
                               title: { $0.rawValue },
                               icon: { $0.icon })
            Group {
                switch terminalTab {
                case .appearance:
                    TerminalAppearancePane()
                case .typography:
                    terminalTypographyPane
                case .local:
                    terminalLocalPane
                case .highlight:
                    VStack(alignment: .leading, spacing: 22) {
                        enhancementsPane
                        HighlightRulesSettingsPane()
                    }
                }
            }
        }
    }

    /// 连接与远程：远程连接（SSH/RDP/VNC）/ SFTP / 监控
    private var connectionsHubPane: some View {
        VStack(alignment: .leading, spacing: 18) {
            hubSegmentedPicker(items: ConnectionsHubTab.allCases,
                               selection: $connectionsTab,
                               title: { $0.rawValue },
                               icon: { $0.icon })
            switch connectionsTab {
            case .remote: connectionsPane
            case .sftp: sftpPane
            case .monitor: monitorPane
            }
        }
    }

    /// 命令与效率：快捷命令 / 命令补全 / 快捷键
    private var efficiencyHubPane: some View {
        VStack(alignment: .leading, spacing: 18) {
            hubSegmentedPicker(items: EfficiencyHubTab.allCases,
                               selection: $efficiencyTab,
                               title: { $0.rawValue },
                               icon: { $0.icon })
            switch efficiencyTab {
            case .quickCommands: QuickCommandsSettingsPane()
            case .completion: CommandCompletionSettingsPane()
            case .shortcuts: shortcutsPane
            }
        }
    }

    /// AI 助手：服务 / 技能 / 安全策略 / 审计（原来 4 个侧栏二级项合并）
    private var aiHubPane: some View {
        VStack(alignment: .leading, spacing: 18) {
            hubSegmentedPicker(items: AIHubTab.allCases,
                               selection: $aiTab,
                               title: { $0.rawValue },
                               icon: { $0.icon })
            switch aiTab {
            case .service: AIServiceSettingsPane(store: AIProviderStore.shared)
            case .skills: AISkillsSettingsPane()
            case .policy: AISecurityPolicySettingsPane()
            case .audit: AISecurityAuditSettingsPane()
            }
        }
    }

    private func hubSegmentedPicker<Item: Hashable>(items: [Item],
                                                    selection: Binding<Item>,
                                                    title: @escaping (Item) -> String,
                                                    icon: @escaping (Item) -> String) -> some View {
        TermFlowSegmentedPicker(items: items,
                                selection: selection,
                                title: title,
                                icon: icon)
    }

    // MARK: 应用（窗口 / 外观 / 语言）
    //
    // 只控制 TermFlow 应用本身；终端内容区域的外观在「终端 → 外观与配色」。

    private var applicationAppearancePane: some View {
        VStack(alignment: .leading, spacing: 22) {
            SettingsGroup("窗口") {
                SettingsRow("关闭最后一个窗口时退出",
                            subtitle: "关闭全部窗口后退出 TermFlow；不开启则驻留 Dock",
                            showsDivider: false) {
                    toggle($settings.quitOnLastWindowClosed)
                }
            }

            SettingsGroup("应用外观") {
                SettingsRow("外观模式", subtitle: "控制主窗口、侧栏、设置页与弹窗") {
                    SettingsPopup(items: ["system", "light", "dark"],
                                  selection: $settings.appearance) { value in
                        switch value {
                        case "dark": return "深色"
                        case "light": return "浅色"
                        default: return "跟随系统"
                        }
                    }
                }
                SettingsRow("强调色") {
                    SettingsPopup(items: ["system", "blue", "purple", "pink", "orange", "green", "graphite"],
                                  selection: $settings.accent) { value in
                        switch value {
                        case "blue": return "蓝"
                        case "purple": return "紫"
                        case "pink": return "粉"
                        case "orange": return "橙"
                        case "green": return "绿"
                        case "graphite": return "石墨"
                        default: return "跟随系统"
                        }
                    }
                }
                SettingsRow("语言", showsDivider: false) {
                    SettingsPopup(items: ["system", "zh-Hans"], selection: $settings.language) { value in
                        value == "zh-Hans" ? "简体中文" : "跟随系统"
                    }
                }
            }

            Text("终端内容区域的背景、文字与 ANSI 调色板属于「终端 → 外观与配色」，与应用外观相互独立。")
                .font(.system(size: 11))
                .foregroundStyle(TermFlowPalette.textTertiary)
                .padding(.horizontal, 4)
        }
    }

    // MARK: 终端（排版 / 光标 / 滚动 / 本地终端）

    /// 排版与光标：原来「终端」页里的字体、光标、滚动同屏展示
    private var terminalTypographyPane: some View {
        VStack(alignment: .leading, spacing: 22) {
            SettingsGroup("排版") {
                SettingsRow("字体") {
                    SettingsPopup(items: fontOptions, selection: $settings.fontName) { $0 }
                }
                SettingsRow("字号") {
                    SettingsPopup(items: [10.0, 11, 12, 13, 14, 15, 16, 18, 20, 24],
                                  selection: $settings.fontSize) { "\(Int($0)) pt" }
                }
                SettingsRow("行距") {
                    TermFlowSlider(value: $settings.lineHeight,
                                   in: 0.9...1.8,
                                   step: 0.05,
                                   label: "行距",
                                   valueText: { String(format: "%.2f×", Double($0)) })
                }
                SettingsRow("内边距", subtitle: "终端内容左右留白，立即作用于所有终端",
                            showsDivider: false) {
                    TermFlowSlider(value: $settings.terminalPadding,
                                   in: 0...40,
                                   step: 1,
                                   label: "内边距",
                                   valueText: { "\(Int(Double($0).rounded())) pt" })
                }
            }

            SettingsGroup("光标") {
                SettingsRow("形状") {
                    SettingsPopup(items: ["block", "bar", "underline"], selection: $settings.cursorStyle) { value in
                        switch value {
                        case "bar": return "竖线"
                        case "underline": return "下划线"
                        default: return "块状"
                        }
                    }
                }
                SettingsRow("闪烁", showsDivider: false) {
                    toggle($settings.cursorBlink)
                }
            }

            SettingsGroup("滚动") {
                SettingsRow("回滚行数", subtitle: "对新打开的终端生效，已有终端保持原值",
                            showsDivider: false) {
                    HStack(spacing: 10) {
                        Text("\(settings.scrollbackLines) 行")
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(TermFlowPalette.textSecondary)
                        Stepper("", value: $settings.scrollbackLines, in: 100...10000, step: 100)
                            .labelsHidden()
                    }
                }
            }

            SettingsGroup("行为") {
                SettingsRow("方向键浏览历史、远程路径补全",
                            subtitle: "统一在「命令与效率 → 命令补全」中设置",
                            showsDivider: false) {
                    Button {
                        efficiencyTab = .completion
                        section = .quickCommands
                    } label: {
                        HStack(spacing: 4) {
                            Text("前往设置")
                            Image(systemName: "arrow.right")
                                .font(.system(size: 10, weight: .semibold))
                        }
                    }
                    .buttonStyle(TermFlowPageButtonStyle(kind: .standard))
                    .controlSize(.small)
                    .clickableCursor()
                    .help("跳转到「命令与效率 → 命令补全」")
                }
            }
        }
    }

    private var terminalLocalPane: some View {
        VStack(alignment: .leading, spacing: 22) {
            SettingsGroup("本地终端") {
                SettingsRow("默认 Shell", subtitle: "右侧本机终端新建标签时使用") {
                    SettingsPopup(items: localShellOptions,
                                  selection: $settings.localTerminalShellPath,
                                  width: 220) { path in
                        localShellTitle(path)
                    }
                }
                SettingsRow("起始目录", subtitle: settings.localTerminalStartDirectory.isEmpty
                                ? "默认：用户主目录" : shortPath(settings.localTerminalStartDirectory),
                            showsDivider: false) {
                    HStack(spacing: 8) {
                        Button("选择…") { chooseLocalTerminalDirectory() }
                            .buttonStyle(TermFlowPageButtonStyle(kind: .standard))
                            .controlSize(.small)
                            .clickableCursor()
                        if !settings.localTerminalStartDirectory.isEmpty {
                            Button("恢复默认") { settings.localTerminalStartDirectory = "" }
                                .buttonStyle(TermFlowPageButtonStyle(kind: .standard))
                                .controlSize(.small)
                                .clickableCursor()
                        }
                    }
                }
            }
        }
    }

    // MARK: 终端增强

    private var enhancementsPane: some View {
        VStack(alignment: .leading, spacing: 22) {
            SettingsGroup("语义高亮") {
                SettingsRow("启用语义高亮", subtitle: "仅识别未被 ANSI 着色的普通文本") {
                    toggle($settings.semanticHighlightEnabled)
                }
                ForEach(Array(HighlightCategory.allCases.enumerated()), id: \.element) { index, category in
                    SettingsRow(category.label,
                                showsDivider: index != HighlightCategory.allCases.count - 1) {
                        Toggle("", isOn: binding(for: category))
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .tint(TermFlowPalette.accent)
                            .disabled(!settings.semanticHighlightEnabled)
                    }
                }
                Text("内建语义类别优先于「高亮规则」中的自定义规则：关闭自定义规则不会关闭对应的内建类别。需要调整自定义匹配规则时，请前往「高亮规则」。")
                    .font(.system(size: 11))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
            }

            // 命令补全配置已迁至独立分区「终端与命令 → 命令补全」（见 CommandCompletionSettingsPane）。
            // 命令内容管理已迁至独立分区「终端与命令 → 快捷命令」（见 QuickCommandsSettingsPane）。
            // SSH 终端不依赖远端 Shell Integration，因此不提供集成片段/安装入口。
        }
    }

    // MARK: 连接

    private var connectionsPane: some View {
        VStack(alignment: .leading, spacing: 22) {
            SettingsGroup("SSH 与 SFTP") {
                SettingsRow("建连超时", subtitle: "新建 SSH / SFTP 会话的初始值") {
                    HStack(spacing: 10) {
                        Text("\(settings.sshConnectTimeoutSeconds) 秒")
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(TermFlowPalette.textSecondary)
                        Stepper("", value: $settings.sshConnectTimeoutSeconds, in: 3...300, step: 1)
                            .labelsHidden()
                    }
                }
                // TF-CODE-QUALITY Phase 2：SSH 连接生命周期
                SettingsRow("空闲自动断开",
                            subtitle: "无键盘/粘贴输入达到时长后自动断开；服务器输出与监控轮询不重置计时；AI 运维任务进行中暂缓断开",
                            showsDivider: false) {
                    SettingsPopup(items: [0, 5, 15, 30, 60],
                                  selection: $settings.sshIdleDisconnectMinutes) { value in
                        value == 0 ? "关闭（默认）" : "\(value) 分钟"
                    }
                }
                SettingsRow("最大自动重连次数",
                            subtitle: "网络中断后自动重试的上限；达到后进入失败态，可手动重连") {
                    SettingsPopup(items: [0, 3, 5, 10, 20],
                                  selection: $settings.sshMaxReconnectAttempts) { value in
                        value == 0 ? "不限（默认）" : "\(value) 次"
                    }
                }
            }

            SettingsGroup("RDP") {
                SettingsRow("默认分辨率") {
                    SettingsPopup(items: ["auto", "1280x720", "1920x1080", "2560x1440", "3840x2160"],
                                  selection: $settings.rdpDefaultResolution) { value in
                        switch value {
                        case "1280x720": return "1280 × 720"
                        case "1920x1080": return "1920 × 1080"
                        case "2560x1440": return "2560 × 1440"
                        case "3840x2160": return "3840 × 2160"
                        default: return "自动"
                        }
                    }
                }
                SettingsRow("文件剪贴板", subtitle: "允许 Mac 与 Windows 之间复制文件") {
                    toggle($settings.rdpFileClipboardEnabled)
                }
                SettingsRow("音频输出", subtitle: "远程声音播放到 Mac 扬声器；下次连接生效") {
                    toggle($settings.rdpAudioOutputEnabled)
                }
                SettingsRow("只读模式", subtitle: "本机键鼠、滚轮与输入法不再发往远端；画面与接收不受影响") {
                    toggle($settings.rdpReadOnly)
                }
                SettingsRow("剪贴板同步", subtitle: "关闭后不再推送本机文本到远端，也不接收远端文本") {
                    toggle($settings.rdpClipboardSync)
                }
                SettingsRow("键盘映射", subtitle: "默认 ⌘→Win、⌃→Ctrl；Mac 习惯为可选兼容模式") {
                    SettingsPopup(items: ["windows", "mac"], selection: $settings.rdpKeyboardMode) { value in
                        value == "windows" ? "Windows 物理键位（⌘→Win）" : "Mac 习惯（⌘→Ctrl）"
                    }
                }
                SettingsRow("打开方式", subtitle: "双击 RDP 会话时使用；Windows App 未安装会自动回落到内置远程桌面") {
                    SettingsPopup(items: ["builtin", "windowsApp"], selection: $settings.rdpOpenMode) { value in
                        value == "windowsApp" ? "Windows App" : "内置远程桌面"
                    }
                }
                SettingsRow("共享目录默认只读",
                            subtitle: "新增共享文件夹时默认勾选只读；已有目录保持各自配置") {
                    toggle($settings.rdpSharesReadOnlyByDefault)
                }
                SettingsRow("远端分辨率随窗口自适应",
                            subtitle: "窗口/显示器变化时请求远端匹配分辨率；关闭后固定为会话配置") {
                    toggle($settings.rdpAutoResolution)
                }
                SettingsRow("清晰度上限",
                            subtitle: "仅在自适应时限制远端长边；越低越省带宽，原生不限制") {
                    SettingsPopup(items: [0, 1920, 1280],
                                  selection: $settings.rdpDynamicMaxDimension) { value in
                        switch value {
                        case 1920: return "1920（平衡）"
                        case 1280: return "1280（流畅）"
                        default: return "原生"
                        }
                    }
                    .disabled(!settings.rdpAutoResolution)
                }
                SettingsRow("Windows UI 缩放", subtitle: "经 Display Control 通知远端桌面缩放比例") {
                    SettingsPopup(items: [0, 125, 150, 175, 200],
                                  selection: $settings.rdpUIScalePercent) { value in
                        value == 0 ? "自动" : "\(value)%"
                    }
                }
                SettingsRow("画面模式", subtitle: "仅影响本地呈现，不改变远端分辨率", showsDivider: false) {
                    SettingsPopup(items: ["fit", "fill", "original"],
                                  selection: $settings.rdpZoomMode) { value in
                        switch value {
                        case "fill": return "拉伸填充"
                        case "original": return "1:1 原始尺寸"
                        default: return "适应窗口"
                        }
                    }
                }
            }

            SettingsGroup("VNC") {
                SettingsRow("默认画质", subtitle: "可在会话编辑器中单独调整",
                            showsDivider: false) {
                    SettingsPopup(items: ["high", "balanced", "low"],
                                  selection: $settings.vncDefaultQuality) { value in
                        switch value {
                        case "high": return "高"
                        case "low": return "低"
                        default: return "均衡"
                        }
                    }
                }
            }
        }
    }

    // MARK: 日志与录屏

    private var logsPane: some View {
        VStack(alignment: .leading, spacing: 22) {
            SettingsGroup("会话日志") {
                SettingsRow("默认记录 SSH 会话日志",
                            subtitle: "SSH 会话自动记录输出，会话内无需手动开启；关闭后新会话不再自动记录") {
                    toggle($settings.sessionLogsEnabled)
                }
                SettingsRow("默认记录本机终端日志",
                            subtitle: "本机终端自动记录输出；与上方 SSH 开关相互独立") {
                    toggle($settings.localTerminalLoggingEnabled)
                }
                SettingsRow("存储位置",
                            subtitle: settings.connectionLogsDirectory.isEmpty
                                ? "默认：~/Library/Application Support/TermFlow/ConnectionLogs"
                                : (settings.connectionLogsDirectory as NSString).abbreviatingWithTildeInPath) {
                    HStack(spacing: 8) {
                        Button("选择…") { chooseConnectionLogsDirectory() }
                            .buttonStyle(TermFlowPageButtonStyle(kind: .standard))
                            .controlSize(.small)
                            .clickableCursor()
                        Button("打开") { ConnectionLogStore.shared.openBaseDirectory() }
                            .buttonStyle(TermFlowPageButtonStyle(kind: .standard))
                            .controlSize(.small)
                            .clickableCursor()
                    }
                }
                SettingsRow("保留天数", subtitle: "超期文件在写入结束或应用启动时清理；0 = 永久保留") {
                    SettingsPopup(items: [0, 7, 30, 90, 180],
                                  selection: $settings.connectionLogsRetentionDays) {
                        $0 == 0 ? "永久" : "\($0) 天"
                    }
                }
                SettingsRow("容量上限", subtitle: "超出后按修改时间删除最旧文件；不删除正在写入的日志/录像") {
                    SettingsPopup(items: [0, 512, 1024, 2048, 5120],
                                  selection: $settings.connectionLogsMaxMB) {
                        $0 == 0 ? "不限制" : "\($0) MB"
                    }
                }
                SettingsRow("清理", subtitle: logCleanupNotice ?? "立即按保留天数与容量上限清理历史文件",
                            subtitleColor: logCleanupNotice == nil
                                ? TermFlowPalette.textSecondary
                                : TermFlowPalette.statusOK,
                            showsDivider: false) {
                    Button("立即清理") {
                        let deleted = ConnectionLogStore.shared.pruneNow()
                        logCleanupNotice = deleted > 0 ? "已删除 \(deleted) 个文件" : "没有需要清理的文件"
                    }
                    .buttonStyle(TermFlowPageButtonStyle(kind: .standard))
                    .controlSize(.small)
                    .clickableCursor()
                }
            }

            SettingsGroup("截图") {
                SettingsRow("保存位置",
                            subtitle: settings.screenshotDirectory.isEmpty
                                ? "默认：~/Pictures/TermFlow Screenshots"
                                : (settings.screenshotDirectory as NSString).abbreviatingWithTildeInPath) {
                    HStack(spacing: 8) {
                        Button("选择…") { chooseScreenshotDirectory() }
                            .buttonStyle(TermFlowPageButtonStyle(kind: .standard))
                            .controlSize(.small)
                            .clickableCursor()
                        Button("打开") { openScreenshotDirectory() }
                            .buttonStyle(TermFlowPageButtonStyle(kind: .standard))
                            .controlSize(.small)
                            .clickableCursor()
                    }
                }
                SettingsRow("格式", showsDivider: settings.screenshotFormat == "jpeg") {
                    SettingsPopup(items: ["png", "jpeg"], selection: $settings.screenshotFormat) { value in
                        value == "jpeg" ? "JPEG" : "PNG（无损）"
                    }
                }
                if settings.screenshotFormat == "jpeg" {
                    SettingsRow("画质", subtitle: "仅 JPEG 生效；越高越清晰、文件越大", showsDivider: false) {
                        TermFlowSlider(value: $settings.screenshotQuality,
                                       in: 0.5...1.0,
                                       step: 0.05,
                                       label: "画质",
                                       valueText: { "\(Int((Double($0) * 100).rounded()))%" })
                    }
                }
            }

            SettingsGroup("录屏") {
                SettingsRow("RDP 连接后自动录制",
                            subtitle: "默认关闭；每个 RDP 会话仍可在工具栏临时开启或停止") {
                    toggle($settings.rdpAutoRecord)
                }
                SettingsRow("画质", subtitle: "只调整 H.264 目标码率，不降帧、不改分辨率") {
                    SettingsPopup(items: ["high", "balanced", "small"],
                                  selection: $settings.rdpRecordingQuality) { value in
                        switch value {
                        case "high": return "高（更清晰）"
                        case "small": return "小（更省空间）"
                        default: return "均衡"
                        }
                    }
                }
                SettingsRow("文件与编码",
                            subtitle: "H.264（不含音频），保存在上面的会话日志目录；保留天数与容量上限同样生效",
                            showsDivider: false) {
                    EmptyView()
                }
            }

            DiagnosticLogPane()
        }
    }

    // MARK: 快捷键

    @ObservedObject private var shortcuts = ShortcutStore.shared

    private var shortcutsPane: some View {
        VStack(alignment: .leading, spacing: 22) {
            SettingsGroup("应用快捷键（可录制）") {
                ForEach(Array(ShortcutAction.allCases.enumerated()), id: \.element) { index, action in
                    ShortcutRecorderRow(action: action,
                                        showsDivider: index != ShortcutAction.allCases.count - 1)
                }
            }

            SettingsGroup("固定快捷键") {
                let rows = ShortcutAction.fixedRows
                ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                    shortcutRow(row.0, row.1, showsDivider: index != rows.count - 1)
                }
            }

            HStack {
                Text("点击键帽后按下新的组合键；⌫ 恢复单项默认，Esc 取消录制。")
                    .font(.system(size: 11))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                Spacer()
                Button("恢复全部默认") {
                    shortcuts.resetAll()
                }
                .buttonStyle(TermFlowPageButtonStyle(kind: .standard))
                .controlSize(.regular)
                .clickableCursor()
            }
            .padding(.horizontal, 4)
        }
    }

    private func shortcutRow(_ label: String, _ keys: String, showsDivider: Bool = true) -> some View {
        SettingsRow(label, showsDivider: showsDivider) {
            HStack(spacing: 5) {
                Text("默认")
                    .font(.system(size: 9, weight: .medium))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                    .padding(.horizontal, 5)
                    .frame(height: 16)
                    .background(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(TermFlowPalette.panelSubBackground)
                    )
                Text(keys)
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundStyle(TermFlowPalette.textPrimary)
                    .padding(.horizontal, 7)
                    .frame(height: 22)
                    .background(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(TermFlowPalette.panelBackground)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .strokeBorder(TermFlowPalette.divider)
                    )
            }
        }
    }

    // MARK: SFTP

    private var sftpPane: some View {
        VStack(alignment: .leading, spacing: 22) {
            SettingsGroup("下载") {
                SettingsRow("下载目录", subtitle: "拖出/下载文件的默认位置") {
                    HStack(spacing: 8) {
                        Text(settings.sftpDownloadDirectory)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(TermFlowPalette.textSecondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .frame(maxWidth: 240, alignment: .trailing)
                        Button("修改") { chooseDownloadDirectory() }
                            .buttonStyle(TermFlowPageButtonStyle(kind: .standard))
                            .controlSize(.regular)
                            .clickableCursor()
                    }
                }
                SettingsRow("最大并发上传数", subtitle: "批量上传文件夹时的并行路数",
                            showsDivider: false) {
                    SettingsPopup(items: [1, 2, 4, 6, 8],
                                  selection: Binding(
                                    get: { settings.sftpMaxConcurrentUploads },
                                    set: {
                                        settings.sftpMaxConcurrentUploads = $0
                                        TransferManager.shared.applyMaxConcurrentUploads($0)
                                    }
                                  )) { "\($0) 路" }
                }
            }

            SettingsGroup("传输") {
                SettingsRow("覆盖前确认", subtitle: "同名文件覆盖时先询问") {
                    toggle($settings.sftpConfirmOverwrite)
                }
                SettingsRow("文件夹展开", subtitle: "进入子目录的交互方式") {
                    SettingsPopup(items: ["single", "double"],
                                  selection: $settings.sftpFolderExpandMode) {
                        $0 == "single" ? "单击展开" : "双击展开"
                    }
                }
                SettingsRow("双击文件夹同步 cd 终端",
                            subtitle: "在 SSH 终端执行 cd 到当前远端目录") {
                    toggle($settings.sftpDoubleClickSyncCD)
                }
                SettingsRow("传输历史保留", subtitle: "0 表示不记录", showsDivider: false) {
                    SettingsPopup(items: [0, 50, 100, 200, 500],
                                  selection: $settings.sftpHistoryLimit) {
                        $0 == 0 ? "不记录" : "\($0) 条"
                    }
                }
            }
        }
    }

    private func chooseDownloadDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = URL(fileURLWithPath: settings.sftpDownloadDirectory)
        panel.prompt = "选择"
        if panel.runModal() == .OK, let url = panel.url {
            settings.sftpDownloadDirectory = url.path
        }
    }

    private func chooseConnectionLogsDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.directoryURL = ConnectionLogStore.shared.baseDirectory()
        panel.prompt = "选择"
        if panel.runModal() == .OK, let url = panel.url {
            settings.connectionLogsDirectory = url.path
        }
    }

    // MARK: 监控

    private var monitorPane: some View {
        VStack(alignment: .leading, spacing: 22) {
            SettingsGroup("采集") {
                SettingsRow("采集间隔", subtitle: "影响 CPU / 内存 / 网络 / 磁盘曲线刷新频率，立即生效") {
                    SettingsPopup(items: [1, 2, 5, 10],
                                  selection: $settings.monitorIntervalSeconds) { "\($0) 秒" }
                }
                SettingsRow("图表时间范围", subtitle: "曲线保留并展示的时长；后台按此窗口裁剪",
                            showsDivider: false) {
                    SettingsPopup(items: [1, 5, 30],
                                  selection: $settings.monitorChartWindowMinutes) { "\($0) 分钟" }
                }
            }

            Text("监控默认持续采集；切换标签、折叠面板或关闭窗口都不会中断已连接的采集。")
                .font(.system(size: 11))
                .foregroundStyle(TermFlowPalette.textTertiary)
                .padding(.horizontal, 4)
        }
    }

    // MARK: 关于

    private var aboutPane: some View {
        VStack(alignment: .leading, spacing: 24) {
            VStack(spacing: 12) {
                appBadge
                Text("TermFlow")
                    .font(.system(size: 28, weight: .bold))
                    .foregroundStyle(TermFlowPalette.textPrimary)
                Text("原生 macOS SSH 工作台")
                    .font(.system(size: 12))
                    .foregroundStyle(TermFlowPalette.textSecondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.bottom, 4)

            SettingsGroup("") {
                SettingsRow("当前版本", subtitle: "\(appVersion)（build \(appBuild)）") {
                    Button {
                        copyVersion()
                    } label: {
                        Label("复制版本号", systemImage: "doc.on.doc")
                    }
                    .buttonStyle(TermFlowPageButtonStyle(kind: .standard))
                    .controlSize(.regular)
                    .clickableCursor()
                }
                SettingsRow("自动检查更新", subtitle: "启动后在后台定期检查，不阻塞主界面") {
                    toggle(autoCheckBinding)
                }
                SettingsRow("自动下载更新",
                            subtitle: updates.allowsAutomaticUpdates
                                ? "经你允许后后台下载；安装前仍会提示重启"
                                : "需先开启自动检查更新") {
                    toggle(autoDownloadBinding)
                        .disabled(!updates.allowsAutomaticUpdates)
                }
                SettingsRow("应用内更新",
                            subtitle: updateStatusText,
                            subtitleColor: updateStatusColor) {
                    HStack(spacing: 8) {
                        Button {
                            updates.checkForUpdates()
                        } label: {
                            if isCheckingUpdate {
                                HStack(spacing: 6) {
                                    ProgressView().controlSize(.small)
                                    Text("检查更新")
                                }
                            } else {
                                Label("检查更新", systemImage: "arrow.triangle.2.circlepath")
                            }
                        }
                        .buttonStyle(TermFlowPageButtonStyle(kind: .standard))
                        .controlSize(.regular)
                        .clickableCursor()
                        .disabled(isCheckingUpdate || updates.isSessionInProgress)

                        Button {
                            NSWorkspace.shared.open(UpdateManager.repositoryURL)
                        } label: {
                            Label("项目仓库", systemImage: "link")
                        }
                        .buttonStyle(TermFlowPageButtonStyle(kind: .standard))
                        .controlSize(.regular)
                        .clickableCursor()
                    }
                }
                SettingsRow("版权", showsDivider: false) {
                    Text("© 2026 TermFlow")
                        .font(.system(size: 12))
                        .foregroundStyle(TermFlowPalette.textSecondary)
                }
            }

            DiagnosticLogPane()

            HStack {
                Spacer()
                Button {
                    showLicenses = true
                } label: {
                    Label("查看开源许可", systemImage: "doc.text")
                }
                .buttonStyle(TermFlowPageButtonStyle(kind: .standard))
                .controlSize(.large)
                .clickableCursor()
                Spacer()
            }
            .padding(.top, 2)
        }
        .sheet(isPresented: $showLicenses) {
            OpenSourceLicensesView()
        }
    }

    /// 应用徽章：真实应用图标（与 Dock / 安装包同源）
    private var appBadge: some View {
        Image(nsImage: NSApp.applicationIconImage)
            .resizable()
            .scaledToFit()
            .frame(width: 88, height: 88)
    }

    private var isCheckingUpdate: Bool {
        updates.status.isChecking
    }

    private var autoCheckBinding: Binding<Bool> {
        Binding(get: { updates.automaticallyChecksForUpdates },
                set: { updates.setAutomaticallyChecksForUpdates($0) })
    }

    private var autoDownloadBinding: Binding<Bool> {
        Binding(get: { updates.automaticallyDownloadsUpdates },
                set: { updates.setAutomaticallyDownloadsUpdates($0) })
    }

    private var updateStatusText: String {
        var text = updates.status.summary
        if updates.status.availableVersion != nil {
            text += "；安装会重启 TermFlow，SSH / SFTP / RDP / VNC 会话将断开"
        }
        if let lastCheckDate = updates.lastCheckDate {
            text += "（上次检查：\(lastCheckDate.formatted(date: .abbreviated, time: .shortened))）"
        }
        return text
    }

    private var updateStatusColor: Color {
        switch updates.status {
        case .updateAvailable, .readyToInstall:
            return TermFlowPalette.statusOK
        case .failed:
            return TermFlowPalette.statusWarn
        case .checking, .downloading:
            return TermFlowPalette.statusInfo
        case .idle, .upToDate:
            return TermFlowPalette.textSecondary
        }
    }

    private func copyVersion() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString("TermFlow \(appVersion) (\(appBuild))", forType: .string)
    }

    private var appVersion: String {
        updates.currentVersion
    }

    private var appBuild: String {
        updates.currentBuild
    }

    // MARK: 绑定与辅助

    private func toggle(_ isOn: Binding<Bool>) -> some View {
        Toggle("", isOn: isOn)
            .labelsHidden()
            .toggleStyle(.switch)
            .tint(TermFlowPalette.accent)
    }

    private func binding(for category: HighlightCategory) -> Binding<Bool> {
        switch category {
        case .ip: return $settings.highlightIP
        case .url: return $settings.highlightURL
        case .path: return $settings.highlightPath
        case .error: return $settings.highlightError
        case .warning: return $settings.highlightWarning
        case .success: return $settings.highlightSuccess
        case .timestamp: return $settings.highlightTimestamp
        case .hash: return $settings.highlightHash
        }
    }

    private func loadFonts() {
        guard monoFamilies.isEmpty else { return }
        monoFamilies = TerminalSettings.monospacedFontFamilies()
        if !monoFamilies.contains(settings.fontName) {
            monoFamilies.insert(settings.fontName, at: 0)
        }
    }

    private func loadLocalShells() {
        guard localShells.isEmpty else { return }
        localShells = LocalShell.discover()
    }

    /// 空字符串 = 跟随系统 `$SHELL`。
    private var localShellOptions: [String] {
        [""] + localShells.map(\.path)
    }

    private func localShellTitle(_ path: String) -> String {
        guard !path.isEmpty else { return "系统默认（$SHELL）" }
        if let shell = localShells.first(where: { $0.path == path }) {
            return "\(shell.name) · \(path)"
        }
        return path
    }

    private func shortPath(_ path: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if path == home { return "~" }
        if path.hasPrefix(home + "/") { return "~" + path.dropFirst(home.count) }
        return path
    }

    private func chooseLocalTerminalDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.directoryURL = URL(fileURLWithPath: settings.localTerminalStartDirectory.isEmpty
                                 ? FileManager.default.homeDirectoryForCurrentUser.path
                                 : settings.localTerminalStartDirectory)
        panel.prompt = "选择"
        if panel.runModal() == .OK, let url = panel.url {
            settings.localTerminalStartDirectory = url.path
        }
    }

    private func chooseScreenshotDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.directoryURL = ConnectionLogStore.shared.screenshotsDirectory()
        panel.prompt = "选择"
        if panel.runModal() == .OK, let url = panel.url {
            settings.screenshotDirectory = url.path
        }
    }

    private func openScreenshotDirectory() {
        let directory = ConnectionLogStore.shared.screenshotsDirectory()
        try? ConnectionLogStore.shared.ensureDirectory(directory)
        NSWorkspace.shared.open(directory)
    }

    private var fontOptions: [String] {
        monoFamilies.isEmpty ? [settings.fontName] : monoFamilies
    }
}

// MARK: - 分组卡片基础组件

/// 分组：小标签 + 白色圆角卡片（卡片内行间用内缩分隔线）
struct SettingsGroup<Content: View, HeaderTrailing: View>: View {
    let title: String
    let content: Content
    let headerTrailing: HeaderTrailing

    init(_ title: String, @ViewBuilder content: () -> Content) where HeaderTrailing == EmptyView {
        self.title = title
        self.content = content()
        self.headerTrailing = EmptyView()
    }

    /// v0.28.103：分组标题行可带右侧操作（如「服务提供方」的添加按钮）
    init(_ title: String,
         @ViewBuilder content: () -> Content,
         @ViewBuilder headerTrailing: () -> HeaderTrailing) {
        self.title = title
        self.content = content()
        self.headerTrailing = headerTrailing()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !title.isEmpty {
                HStack(spacing: 8) {
                    Text(title)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(TermFlowPalette.textSecondary)
                        .padding(.leading, 2)
                    Spacer(minLength: 0)
                    headerTrailing
                }
            }
            VStack(alignment: .leading, spacing: 0) {
                content
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(TermFlowPalette.panelBackground)
            )
        }
    }
}

/// 设置行：标题 + 可选说明 + 右侧控件；底部分隔线内缩 16pt
struct SettingsRow<Trailing: View>: View {
    let title: String
    let subtitle: String?
    /// 副标题颜色（默认次级文字色；状态类副标题可传成功/错误色）
    let subtitleColor: Color
    let showsDivider: Bool
    let trailing: Trailing

    init(_ title: String, subtitle: String? = nil,
         subtitleColor: Color = TermFlowPalette.textSecondary,
         showsDivider: Bool = true,
         @ViewBuilder trailing: () -> Trailing) {
        self.title = title
        self.subtitle = subtitle
        self.subtitleColor = subtitleColor
        self.showsDivider = showsDivider
        self.trailing = trailing()
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .center, spacing: 16) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(TermFlowPalette.textPrimary)
                    if let subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.system(size: 11))
                            .foregroundStyle(subtitleColor)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 12)
                trailing
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 11)
            .frame(minHeight: 46)

            if showsDivider {
                SettingsDivider()
            }
        }
    }
}

/// 行间分隔线（左侧内缩，右侧到卡片边缘）
struct SettingsDivider: View {
    var body: some View {
        Rectangle()
            .fill(TermFlowPalette.divider)
            .frame(height: 1)
            .padding(.leading, 16)
    }
}

/// 设置页下拉：浅灰胶囊 + 文字 + 箭头（与参考截图一致，不使用编辑器里的描边字段）
struct SettingsPopup<Item: Hashable>: View {
    let items: [Item]
    @Binding var selection: Item
    let width: CGFloat
    let title: (Item) -> String

    init(items: [Item], selection: Binding<Item>, width: CGFloat = 190,
         title: @escaping (Item) -> String) {
        self.items = items
        self._selection = selection
        self.width = width
        self.title = title
    }

    var body: some View {
        Menu {
            Picker("", selection: $selection) {
                ForEach(items, id: \.self) { item in
                    Text(title(item)).tag(item)
                }
            }
            .labelsHidden()
            .pickerStyle(.inline)
        } label: {
            HStack(spacing: 6) {
                Text(title(selection))
                    .font(.system(size: 12))
                    .lineLimit(1)
                Spacer(minLength: 6)
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(TermFlowPalette.textSecondary)
            }
            .foregroundStyle(TermFlowPalette.textPrimary)
            .padding(.horizontal, 10)
            .frame(width: width, height: 30, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(TermFlowPalette.segmentTrack)
            )
            .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .buttonStyle(.plain)
        .clickableCursor()
    }
}

// MARK: - 快捷键录制行（v0.28.66）

/// 键帽点击 → 进入录制；记录到 ShortcutStore 后由全局监听与菜单栏同时生效。
private struct ShortcutRecorderRow: View {
    let action: ShortcutAction
    let showsDivider: Bool

    @ObservedObject private var store = ShortcutStore.shared
    @StateObject private var recorder = ShortcutRecorder()

    private var recording: Bool { recorder.recording }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            SettingsRow(action.title, showsDivider: showsDivider) {
                HStack(spacing: 6) {
                    if store.isDefault(action) {
                        Text("默认")
                            .font(.system(size: 9, weight: .medium))
                            .foregroundStyle(TermFlowPalette.textTertiary)
                            .padding(.horizontal, 5)
                            .frame(height: 16)
                            .background(
                                RoundedRectangle(cornerRadius: 4, style: .continuous)
                                    .fill(TermFlowPalette.panelSubBackground)
                            )
                    }

                    Button {
                        if recording { recorder.stop() } else { recorder.start(action) }
                    } label: {
                        Text(recording ? "按下快捷键…" : store.combo(for: action).display)
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                            .foregroundStyle(recording ? TermFlowPalette.accent : TermFlowPalette.textPrimary)
                            .padding(.horizontal, 9)
                            .frame(minWidth: 54, minHeight: 22)
                            .background(
                                RoundedRectangle(cornerRadius: 5, style: .continuous)
                                    .fill(TermFlowPalette.panelBackground)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 5, style: .continuous)
                                    .strokeBorder(recording ? TermFlowPalette.accent : TermFlowPalette.divider)
                            )
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .clickableCursor()
                    .help(recording ? "按 Esc 取消，⌫ 恢复默认" : "点击后按下新的组合键")

                    Button {
                        store.reset(action)
                    } label: {
                        Image(systemName: "arrow.counterclockwise")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(store.isDefault(action)
                                             ? TermFlowPalette.textTertiary
                                             : TermFlowPalette.textSecondary)
                    }
                    .buttonStyle(.plain)
                    .disabled(store.isDefault(action))
                    .help("恢复默认快捷键")
                    .clickableCursor()
                }
            }
            // v0.37.0 验收修复：冲突拒绝必须有可见文字（此前只有提示音）
            if let message = recorder.conflictMessage {
                Text(message)
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.statusWarn)
                    .padding(.leading, 2)
            }
        }
        .onDisappear { recorder.stop() }
    }
}

/// 录制状态机：独立于 View 持有本地监听，避免 @Sendable 闭包捕获 View。
@MainActor
private final class ShortcutRecorder: ObservableObject {
    @Published private(set) var recording = false
    /// v0.37.0：冲突拒绝的可见说明（此前只有提示音，用户无从判断为何没生效）
    @Published private(set) var conflictMessage: String?

    private var monitor: Any?
    private var action: ShortcutAction = .quickCommandPanel

    func start(_ action: ShortcutAction) {
        guard !recording else { return }
        self.action = action
        recording = true
        conflictMessage = nil
        ShortcutStore.isCapturing = true
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let stroke = KeyStroke(event: event)
            Task { @MainActor in self?.handle(stroke) }
            return nil   // 录制期间吞掉所有按键
        }
    }

    func stop() {
        if let monitor {
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
        recording = false
        ShortcutStore.isCapturing = false
    }

    private func handle(_ stroke: KeyStroke) {
        switch stroke.keyCode {
        case 53:                                   // Esc：取消
            stop()
            return
        case 51, 117:                              // Delete：恢复默认
            ShortcutStore.shared.reset(action)
            stop()
            return
        default:
            break
        }
        guard let combo = KeyCombo.from(stroke: stroke), combo.isUsable else {
            NSSound.beep()
            return
        }
        // 统一由 ShortcutStore.set 做唯一性校验：重复组合直接拒绝并提示，不再抢走别人的默认键
        guard ShortcutStore.shared.combo(for: action) != combo else { stop(); return }
        let blocker = ShortcutRegistry.conflict(for: combo, excluding: action)
        ShortcutStore.shared.set(combo, for: action)
        if ShortcutStore.shared.combo(for: action) != combo {
            // 冲突：明确拒绝并显示原因，不覆盖、不抢占他人快捷键
            conflictMessage = blocker.map {
                "\(combo.display) 已被「\($0.title)」占用，本次未应用"
            } ?? "\(combo.display) 与其他应用级快捷键冲突，本次未应用"
            NSSound.beep()
        }
        stop()
    }
}

// MARK: - 关于菜单通知（App 菜单"关于 TermFlow" → 设置页切到关于分类）

extension Notification.Name {
    static let termFlowShowAbout = Notification.Name("termflow.showAbout")
    static let termFlowShowAIService = Notification.Name("termflow.showAIService")
}

// MARK: - 颜色转换

extension TerminalTheme.RGB {
    var color: Color {
        Color(red: Double(r) / 255, green: Double(g) / 255, blue: Double(b) / 255)
    }

    init(nsColor: NSColor) {
        let c = nsColor.usingColorSpace(.sRGB) ?? nsColor
        self.init(
            UInt8(max(0, min(255, Int((c.redComponent * 255).rounded())))),
            UInt8(max(0, min(255, Int((c.greenComponent * 255).rounded())))),
            UInt8(max(0, min(255, Int((c.blueComponent * 255).rounded()))))
        )
    }
}
