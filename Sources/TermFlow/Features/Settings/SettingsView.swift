import SwiftUI
import AppKit

// MARK: - 设置页（参考 ArcZip 式分组卡片布局重做）
// 视觉结构（对齐用户提供的参考截图）：
//  - 左侧窄侧栏：顶部应用图标 + 名称；导航项「图标 + 文字」，选中态为白色圆角胶囊；
//  - 右侧内容：大标题 → 分组小标签 → 白色圆角卡片；卡片内每行「标题 + 简短说明 + 右侧控件」，
//    行间为内缩细分隔线；
//  - 关于页：居中应用图标 + 名称 + 版本卡片 + 居中「查看开源许可」按钮，不显示大标题；
//  - 全部文字说明压缩为行内副标题，不再使用 Form 的 Section footer 长段落；
//  - 设置项与 UserDefaults 键完全保持不变，仅重排视觉层。

struct SettingsView: View {
    @ObservedObject private var settings = TerminalSettings.shared
    @Environment(\.openWindow) private var openWindow
    @State private var monoFamilies: [String] = []
    @State private var section: SettingsSection = .general
    /// 侧栏「AI 助手」分组展开状态（v0.28.98：默认收起，点击标题展开）
    @State private var aiGroupExpanded = false
    /// 关于页「查看开源许可」弹窗
    @State private var showLicenses = false

    /// App 菜单「关于 TermFlow」打开设置窗口时的目标分类（窗口尚未创建时先记录）
    static var pendingSection: SettingsSection?

#if DEBUG
    /// B4 视觉核对：离屏截图通道直接指定初始分区
    ///
    /// `.onAppear` 里的环境变量分支在**离屏渲染**时不保证触发（视图未真正入窗），
    /// 因此离屏通道改用这个显式注入口，保证截到的就是目标分区。
    static var debugInitialSection: SettingsSection?

    init() {
        if let target = SettingsView.debugInitialSection {
            _section = State(initialValue: target)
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
        /// 终端行为（字体、光标、输入、滚动）
        case terminal = "终端行为"
        /// 终端内容区域外观（主题、ANSI、光标、选区）
        case appearanceTheme = "外观与主题"
        case enhancements = "终端增强"
        /// 终端文本识别与着色规则
        case highlight = "高亮规则"
        case connections = "连接"
        case shortcuts = "快捷键"
        case sftp = "SFTP"
        case aiService = "AI 服务"
        case aiSkills = "技能管理"
        case aiPolicy = "安全策略"
        case aiAudit = "安全审计"
        case monitor = "监控"
        case about = "关于"

        var id: String { rawValue }

        /// 侧栏分组（顺序即展示顺序）
        static let navGroups: [(title: String, items: [SettingsSection])] = [
            ("通用", [.general, .appearance]),
            ("终端", [.terminal, .appearanceTheme, .highlight, .enhancements]),
            ("连接", [.connections, .sftp, .monitor]),
            ("效率", [.shortcuts]),
            ("其他", [.about]),
        ]

        /// 侧栏图标（SF Symbols）
        var icon: String {
            switch self {
            case .general: return "gearshape"
            case .appearance: return "macwindow"
            case .terminal: return "terminal"
            case .appearanceTheme: return "paintpalette"
            case .enhancements: return "wand.and.stars"
            case .highlight: return "highlighter"
            case .connections: return "server.rack"
            case .shortcuts: return "command"
            case .sftp: return "folder.badge.gearshape"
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
            case .appearanceTheme: return "appearance-theme"
            case .enhancements: return "enhancements"
            case .highlight: return "highlight"
            case .connections: return "connections"
            case .shortcuts: return "shortcuts"
            case .sftp: return "sftp"
            case .aiService: return "ai"
            case .aiSkills: return "ai-skills"
            case .aiPolicy: return "ai-policy"
            case .aiAudit: return "ai-audit"
            case .monitor: return "monitor"
            case .about: return "about"
            }
        }
    }

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Rectangle()
                .fill(TermFlowPalette.divider)
                .frame(width: 1)
            detail
        }
        // 与主工作台完全相同的组合顺序（MainWorkspaceView）：
        // 先 ignoresSafeArea 通顶，再由外层 background 铺满整个窗口。
        // 最小尺寸不在本视图内设置——见 TermFlowApp 的场景根（与主窗口一致），
        // 放在这里会让根视图先按标题栏安全区收敛，背景与分隔线被裁到 y=28 以下。
        .ignoresSafeArea()
        .background(TermFlowPalette.windowBackground)
        .preferredColorScheme(settings.colorScheme)
        .onAppear {
            loadFonts()
#if DEBUG
            // 截图核对：直接定位到指定分区（B4：命令补全设置迁移后的核对用）
            // 放在 AI 分区之前 —— 两者都可能给出，分区定位优先
            if let raw = ProcessInfo.processInfo.environment["TERMFLOW_SETTINGS_SECTION"],
               let target = SettingsSection(rawValue: raw) {
                section = target
                return
            }
            if ProcessInfo.processInfo.environment["TERMFLOW_SETTINGS_AI"] == "1" {
                section = .aiService
                return
            }
            // 截图核对：直接打开「开源许可」弹窗
            if ProcessInfo.processInfo.environment["TERMFLOW_VERIFY_LICENSES"] == "1" {
                section = .about
                showLicenses = true
            }
#endif
            if let pending = Self.pendingSection {
                section = pending
                Self.pendingSection = nil
            }
            if Self.isAISection(section) {
                aiGroupExpanded = true
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .termFlowShowAbout)) { _ in
            section = .about
        }
        // AI 面板的配置入口：设置窗口已开时直接切页；
        // 未开时 pendingSection 会在 SettingsView 创建时生效。
        .onReceive(NotificationCenter.default.publisher(for: .termFlowShowAIService)) { _ in
            aiGroupExpanded = true
            section = .aiService
        }
        .background(SettingsWindowTreatment())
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
        func makeNSView(context: Context) -> NSView { TreatmentView() }
        func updateNSView(_ view: NSView, context: Context) {}

        final class TreatmentView: NSView {
            nonisolated(unsafe) private var keeper: NSObjectProtocol?
            nonisolated(unsafe) private var keyObserver: NSObjectProtocol?

            override func viewDidMoveToWindow() {
                super.viewDidMoveToWindow()
                installKeeper()
                guard let window else { return }
                TermFlowAppDelegate.applySettingsWindowForm(window)
                // SwiftUI 在场景再次上屏后会重设窗口形态（标题栏/安全区），
                // 一次应用只在首开有效；这里按窗口生命周期补两次幂等重设。
                for delay in [0.05, 0.35, 0.9] {
                    DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak window] in
                        guard let window else { return }
                        TermFlowAppDelegate.applySettingsWindowForm(window)
                    }
                }
            }

            /// 持续守护：滚动、焦点变化、场景刷新都可能让 AppKit 重新加上标题栏底色/分隔线，
            /// 每次窗口更新时只在形态发生漂移时才重设，避免滚动卡顿。
            private func installKeeper() {
                if let keeper {
                    NotificationCenter.default.removeObserver(keeper)
                    self.keeper = nil
                }
                if let keyObserver {
                    NotificationCenter.default.removeObserver(keyObserver)
                    self.keyObserver = nil
                }
                guard let window else { return }
                keeper = NotificationCenter.default.addObserver(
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
                }
                // 点击窗口顶部激活窗口时，AppKit 会重新加上标题栏分隔线；
                // 激活后再补两次重设，确保浅色/深色下都不出现横线。
                keyObserver = NotificationCenter.default.addObserver(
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
                }
            }

            deinit {
                if let keeper {
                    NotificationCenter.default.removeObserver(keeper)
                }
                if let keyObserver {
                    NotificationCenter.default.removeObserver(keyObserver)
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
            .padding(.top, 46)
            .padding(.bottom, 20)

            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(SettingsSection.navGroups.enumerated()), id: \.offset) { _, group in
                        sidebarGroupHeader(group.title)
                        ForEach(group.items) { item in
                            sidebarItem(item)
                        }
                        // AI 助手分组插在「效率」之后
                        if group.title == "效率" {
                            aiGroupHeader
                            if aiGroupExpanded {
                                ForEach(SettingsSection.allCases.filter { Self.isAISection($0) }) { item in
                                    sidebarItem(item, indented: true)
                                }
                            }
                        }
                    }
                }
            }
            .scrollIndicators(.hidden)
            .padding(.horizontal, 10)

            Spacer(minLength: 16)

            Text("版本 \(appVersion)")
                .font(.system(size: 10))
                .foregroundStyle(TermFlowPalette.textTertiary)
                .padding(.horizontal, 20)
                .padding(.bottom, 18)
        }
        .frame(width: 216)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(TermFlowPalette.windowBackground)
    }

    /// 一级分组标题（通用 / 终端 / 连接 / 效率 / 其他）
    private func sidebarGroupHeader(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(TermFlowPalette.textTertiary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10)
            .padding(.top, 14)
            .padding(.bottom, 4)
    }

    /// AI 助手分组标题：点击折叠/展开两个子项（v0.28.80：此前只能展开、无法收起）
    private var aiGroupHeader: some View {
        Button {
            withAnimation(.easeInOut(duration: 0.16)) {
                aiGroupExpanded.toggle()
            }
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "sparkles")
                    .font(.system(size: 15, weight: .medium))
                    .frame(width: 20)
                Text("AI 助手")
                    .font(.system(size: 13, weight: .semibold))
                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
                    .rotationEffect(.degrees(aiGroupExpanded ? 90 : 0))
            }
            .foregroundStyle(TermFlowPalette.textSecondary)
            .padding(.horizontal, 10)
            .frame(height: 33)
            .padding(.top, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .clickableCursor()
        .accessibilityLabel(aiGroupExpanded ? "收起 AI 助手设置" : "展开 AI 助手设置")
        .help(aiGroupExpanded ? "收起 AI 助手设置" : "展开 AI 助手设置")
    }

    private func sidebarItem(_ item: SettingsSection, indented: Bool = false) -> some View {
        let selected = section == item
        return Button {
            section = item
        } label: {
            HStack(spacing: 10) {
                Image(systemName: item.icon)
                    .font(.system(size: indented ? 13 : 15, weight: .medium))
                    .frame(width: 20)
                    .foregroundStyle(selected ? TermFlowPalette.textPrimary : TermFlowPalette.textSecondary)
                Text(item.rawValue)
                    .font(.system(size: 13, weight: selected ? .semibold : .regular))
                    .foregroundStyle(selected ? TermFlowPalette.textPrimary : TermFlowPalette.textSecondary)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.leading, indented ? 18 : 0)
            .frame(height: 33)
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
                    Text(section.rawValue)
                        .font(.system(size: 28, weight: .bold))
                        .foregroundStyle(TermFlowPalette.textPrimary)
                        .padding(.top, 42)
                        .padding(.bottom, 2)
                }
                pane
            }
            .padding(.horizontal, 36)
            .padding(.bottom, 40)
            .frame(maxWidth: 780, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, section == .about ? 44 : 0)
        }
        .background(TermFlowPalette.windowBackground)
        // v0.28.79：内容通顶后，滚动边缘在窗口激活时会画一条横向分隔线/
        // 顶边材质；隐藏该效果，保持标题栏与页面连续（macOS 26 起可用）
        .modifier(SettingsTopScrollEdgeHidden())
    }

    @ViewBuilder
    private var pane: some View {
        switch section {
        case .general: generalPane
        case .appearance: applicationAppearancePane
        case .terminal: terminalPane
        case .appearanceTheme: TerminalAppearancePane()
        case .enhancements: enhancementsPane
        case .highlight: HighlightRulesSettingsPane()
        case .connections: connectionsPane
        case .shortcuts: shortcutsPane
        case .sftp: sftpPane
        case .aiService: AIServiceSettingsPane(store: AIProviderStore.shared)
        case .aiSkills: AISkillsSettingsPane()
        case .aiPolicy: AISecurityPolicySettingsPane()
        case .aiAudit: AISecurityAuditSettingsPane()
        case .monitor: monitorPane
        case .about: aboutPane
        }
    }

    // MARK: 通用

    private var generalPane: some View {
        VStack(alignment: .leading, spacing: 22) {
            SettingsGroup("窗口") {
                SettingsRow("关闭最后一个窗口时退出",
                            subtitle: "关闭全部窗口后退出 TermFlow；不开启则驻留 Dock",
                            showsDivider: false) {
                    toggle($settings.quitOnLastWindowClosed)
                }
            }
        }
    }

    // MARK: 应用外观（通用 → 外观）
    //
    // 只控制 TermFlow 应用本身；终端内容区域的外观在「终端 → 外观与主题」。

    private var applicationAppearancePane: some View {
        VStack(alignment: .leading, spacing: 22) {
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

            Text("终端内容区域的背景、文字与 ANSI 调色板属于「终端 → 外观与主题」，与应用外观相互独立。")
                .font(.system(size: 11))
                .foregroundStyle(TermFlowPalette.textTertiary)
                .padding(.horizontal, 4)
        }
    }

    // MARK: 终端

    private var terminalPane: some View {
        VStack(alignment: .leading, spacing: 22) {
            SettingsGroup("排版") {
                SettingsRow("字体") {
                    SettingsPopup(items: fontOptions, selection: $settings.fontName) { $0 }
                }
                SettingsRow("字号") {
                    SettingsPopup(items: [10.0, 11, 12, 13, 14, 15, 16, 18, 20, 24],
                                  selection: $settings.fontSize) { "\(Int($0)) pt" }
                }
                SettingsRow("行距", showsDivider: false) {
                    HStack(spacing: 10) {
                        Slider(value: $settings.lineHeight, in: 0.9...1.8, step: 0.05)
                            .frame(width: 150)
                        Text(String(format: "%.2f×", settings.lineHeight))
                            .font(.system(size: 12, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(TermFlowPalette.textSecondary)
                            .frame(width: 44, alignment: .leading)
                    }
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

            SettingsGroup("输入") {
                SettingsRow("方向键浏览历史、远程路径补全",
                            subtitle: "这两项已统一到「终端增强 → 命令补全」，此处不再重复提供开关",
                            showsDivider: false) {
                    Button {
                        section = .enhancements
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
                    .help("跳转到「终端增强 → 命令补全」")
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
        }
    }

    // MARK: 终端增强

    /// Shell 集成安装片段的目标 shell（bash / zsh）
    @State private var integrationShell: String = "bash"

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

            SettingsGroup("命令补全") {
                // B4：设置页只保留**行为配置**。
                // 「命令管理」（补全提示的置顶 / 频次 / 加锁 / 删除 / 自定义补全命令）
                // 属于**命令内容管理**，已迁移到命令中心的「命令补全」区 ——
                // 设置页不再承担命令内容管理职责，也不与命令中心形成两套入口。
                SettingsRow("命令提示", subtitle: "输入时弹出历史和常见命令建议",
                            showsDivider: true) {
                    toggle($settings.suggestionEnabled)
                }
                if settings.suggestionEnabled {
                    SettingsRow("候选数量上限") {
                        HStack(spacing: 10) {
                            Text("\(settings.maxSuggestions) 条")
                                .font(.system(size: 12, design: .monospaced))
                                .foregroundStyle(TermFlowPalette.textSecondary)
                            Stepper("", value: $settings.maxSuggestions, in: 3...15)
                                .labelsHidden()
                        }
                    }
                    SettingsRow("最少触发字符") {
                        HStack(spacing: 10) {
                            Text("\(settings.suggestionMinChars) 字符")
                                .font(.system(size: 12, design: .monospaced))
                                .foregroundStyle(TermFlowPalette.textSecondary)
                            Stepper("", value: $settings.suggestionMinChars, in: 1...3)
                                .labelsHidden()
                        }
                    }
                    SettingsRow("候选显示中文说明") { toggle($settings.suggestionChineseDescriptions) }
                    SettingsRow("候选显示分类图标") {
                        toggle($settings.suggestionShowIcons)
                    }
                    SettingsRow("显示命令知识详情", subtitle: "候选下方展示参数、别名与插入模板（仅展示，不影响按键）", showsDivider: true) {
                        toggle($settings.suggestionShowsKnowledgeDetail)
                    }
                }
                // 这两项由「终端行为」迁入：无论命令提示是否开启都保留唯一入口
                SettingsRow("↑↓ 键优先切换历史命令", subtitle: "↑ / ↓ 在命令历史中切换") {
                    toggle($settings.arrowKeysNavigateHistory)
                }
                SettingsRow("远程路径补全", subtitle: "补全远端文件与目录路径", showsDivider: true) {
                    toggle($settings.remotePathCompletionEnabled)
                }
                // B4：设置页 → 命令中心的入口（了解与管理命令内容）
                SettingsRow("命令中心",
                            subtitle: "查看与管理系统预置、Shell 与网络设备知识库命令，管理补全提示",
                            showsDivider: false) {
                    Button {
                        openWindow(id: CommandCenterWindow.windowID)
                    } label: {
                        HStack(spacing: 4) {
                            Text("前往命令中心")
                            Image(systemName: "arrow.right")
                                .font(.system(size: 10, weight: .semibold))
                        }
                    }
                    .buttonStyle(TermFlowPageButtonStyle(kind: .standard))
                    .controlSize(.small)
                    .clickableCursor()
                    .help("打开命令中心：快捷命令与命令补全")
                }
            }

            SettingsGroup("Shell 集成") {
                SettingsRow("目标 Shell",
                            subtitle: ShellIntegrationScript.installHint(forShell: integrationShell)) {
                    SettingsPopup(items: ["bash", "zsh"], selection: $integrationShell) { value in
                        value == "zsh" ? "Zsh" : "Bash"
                    }
                }
                SettingsRow("集成片段", subtitle: "仅在 TermFlow 会话内生效",
                            showsDivider: false) {
                    Button {
                        let script = ShellIntegrationScript.script(forShell: integrationShell)
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(script, forType: .string)
                    } label: {
                        Label("复制片段", systemImage: "doc.on.doc")
                    }
                    .buttonStyle(TermFlowPageButtonStyle(kind: .standard))
                    .controlSize(.regular)
                }
            }
        }
    }

    // MARK: 连接

    private var connectionsPane: some View {
        VStack(alignment: .leading, spacing: 22) {
            SettingsGroup("SSH 与 SFTP") {
                SettingsRow("建连超时", subtitle: "新建 SSH / SFTP 会话的初始值",
                            showsDivider: false) {
                    HStack(spacing: 10) {
                        Text("\(settings.sshConnectTimeoutSeconds) 秒")
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(TermFlowPalette.textSecondary)
                        Stepper("", value: $settings.sshConnectTimeoutSeconds, in: 3...300, step: 1)
                            .labelsHidden()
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
                SettingsRow("键盘映射", showsDivider: false) {
                    SettingsPopup(items: ["mac", "windows"], selection: $settings.rdpKeyboardMode) { value in
                        value == "windows" ? "Windows 物理键位" : "Mac 习惯"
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
                                  selection: $settings.sftpMaxConcurrentUploads) { "\($0) 路" }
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
                SettingsRow("版权", showsDivider: false) {
                    Text("© 2026 TermFlow")
                        .font(.system(size: 12))
                        .foregroundStyle(TermFlowPalette.textSecondary)
                }
            }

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

    private func copyVersion() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString("TermFlow \(appVersion) (\(appBuild))", forType: .string)
    }

    private var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"
    }

    private var appBuild: String {
        Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "dev"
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
