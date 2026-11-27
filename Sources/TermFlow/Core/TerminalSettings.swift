import Foundation
import AppKit
import SwiftUI

/// 终端外观设置（字体/字号/主题/光标），UserDefaults 持久化
@MainActor
final class TerminalSettings: ObservableObject {
    static let shared = TerminalSettings()

#if DEBUG
    /// B4 视觉核对：强制应用外观（"dark" / "light"）——**不落盘**，仅快照通道使用
    ///
    /// 设置页带 `.preferredColorScheme(settings.colorScheme)`，跟随系统时无法用
    /// 窗口外观覆盖；快照通道需要深/浅两版对比，故提供这个进程内覆盖点。
    nonisolated(unsafe) static var debugAppearanceOverride: String?
#endif

    private let defaults: UserDefaults
    /// 系统外观观察 token（跟随系统模式下刷新 systemColorScheme）。
    /// nonisolated(unsafe)：仅在初始化/deinit 中读写，deinit 需要跨隔离清理。
    nonisolated(unsafe) private var appearanceObservers: [NSObjectProtocol] = []

    @Published var fontName: String {
        didSet { defaults.set(fontName, forKey: "terminal.fontName") }
    }
    @Published var fontSize: CGFloat {
        didSet { defaults.set(Double(fontSize), forKey: "terminal.fontSize") }
    }
    /// 旧全局主题键（v0.15–v0.30）：保留读写，兼容旧配置与会话菜单
    @Published var themeID: String {
        didSet { defaults.set(themeID, forKey: "terminal.themeID") }
    }

    deinit {
        for token in appearanceObservers {
            DistributedNotificationCenter.default().removeObserver(token)
            NotificationCenter.default.removeObserver(token)
        }
    }

    // MARK: - 终端外观模式（Phase 13）
    //
    // 应用外观（app.appearance）与终端内容区域外观完全解耦：
    // 应用切换深浅色不会覆盖这里用户明确选择的终端主题。

    /// TerminalThemeMode.rawValue（"followApp" / "followSystem" / "alwaysDark" / "alwaysLight" / "custom"）
    @Published var themeModeRaw: String {
        didSet { defaults.set(themeModeRaw, forKey: "terminal.theme.mode.v1") }
    }
    /// 「始终深色 / 跟随外观的深色」使用的主题
    @Published var darkThemeID: String {
        didSet { defaults.set(darkThemeID, forKey: "terminal.theme.darkID") }
    }
    /// 「始终浅色 / 跟随外观的浅色」使用的主题
    @Published var lightThemeID: String {
        didSet { defaults.set(lightThemeID, forKey: "terminal.theme.lightID") }
    }
    /// 「自定义」模式下用户明确选择的主题
    @Published var customThemeID: String {
        didSet { defaults.set(customThemeID, forKey: "terminal.theme.customID") }
    }
    @Published var cursorStyle: String {
        didSet { defaults.set(cursorStyle, forKey: "terminal.cursorStyle") }
    }
    /// 行距倍率（1.0 = SwiftTerm 默认）
    @Published var lineHeight: CGFloat {
        didSet { defaults.set(Double(lineHeight), forKey: "terminal.lineHeight") }
    }
    /// 光标是否闪烁（与 cursorStyle 组合成 SwiftTerm CursorStyle）
    @Published var cursorBlink: Bool {
        didSet { defaults.set(cursorBlink, forKey: "terminal.cursorBlink") }
    }
    /// 全局主题的色板覆盖（ANSI 16 色 / 前景 / 背景 / 光标 / 选区）
    @Published var customPalette: TerminalPaletteOverride? {
        didSet {
            if let customPalette, let data = try? JSONEncoder().encode(customPalette) {
                defaults.set(data, forKey: "terminal.customPalette")
            } else {
                defaults.removeObject(forKey: "terminal.customPalette")
            }
        }
    }

    // MARK: 语义高亮（v0.15.0 Phase 3）

    @Published var semanticHighlightEnabled: Bool {
        didSet { defaults.set(semanticHighlightEnabled, forKey: "terminal.semantic.enabled") }
    }
    @Published var highlightIP: Bool {
        didSet { defaults.set(highlightIP, forKey: "terminal.semantic.ip") }
    }
    @Published var highlightURL: Bool {
        didSet { defaults.set(highlightURL, forKey: "terminal.semantic.url") }
    }
    @Published var highlightPath: Bool {
        didSet { defaults.set(highlightPath, forKey: "terminal.semantic.path") }
    }
    @Published var highlightError: Bool {
        didSet { defaults.set(highlightError, forKey: "terminal.semantic.error") }
    }
    @Published var highlightWarning: Bool {
        didSet { defaults.set(highlightWarning, forKey: "terminal.semantic.warning") }
    }
    @Published var highlightSuccess: Bool {
        didSet { defaults.set(highlightSuccess, forKey: "terminal.semantic.success") }
    }
    @Published var highlightTimestamp: Bool {
        didSet { defaults.set(highlightTimestamp, forKey: "terminal.semantic.timestamp") }
    }
    @Published var highlightHash: Bool {
        didSet { defaults.set(highlightHash, forKey: "terminal.semantic.hash") }
    }

    /// 当前启用的语义类别
    var enabledHighlightCategories: Set<HighlightCategory> {
        guard semanticHighlightEnabled else { return [] }
        var result: Set<HighlightCategory> = []
        if highlightIP { result.insert(.ip) }
        if highlightURL { result.insert(.url) }
        if highlightPath { result.insert(.path) }
        if highlightError { result.insert(.error) }
        if highlightWarning { result.insert(.warning) }
        if highlightSuccess { result.insert(.success) }
        if highlightTimestamp { result.insert(.timestamp) }
        if highlightHash { result.insert(.hash) }
        return result
    }
    /// App 外观："system" 跟随系统 / "dark" / "light"
    @Published var appearance: String {
        didSet { defaults.set(appearance, forKey: "app.appearance") }
    }

    /// 系统当前深浅（"跟随系统"时用于给出**显式**颜色方案）。
    ///
    /// 为什么不让 SwiftUI 用 `preferredColorScheme(nil)` 跟随系统：
    /// nil 依赖 AppKit 自行刷新窗口 appearance，实测从「强制深色」切回「跟随系统」
    /// 时各页面需要等下一次重绘才变色（尤其多标签/多窗口）；而切到显式的
    /// dark/light 是一次性环境刷新，几乎瞬时。因此这里把系统外观解析成具体值，
    /// 让「深色 → 跟随系统」走与「深色 → 浅色」相同的快速路径。
    @Published private(set) var systemColorScheme: ColorScheme =
        TerminalSettings.currentSystemColorScheme()

    // MARK: - 通用与连接（v0.28.14 macOS 27 原生设置页新增；旧键全部不动，零迁移成本）

    /// 强调色："system" 跟随系统，其余为 TermFlow 预设（取色见 TermFlowPalette.accent）
    @Published var accent: String {
        didSet { defaults.set(accent, forKey: "app.accent") }
    }
    /// 界面语言："system" 跟随系统（当前界面为简体中文，选项先行保留）
    @Published var language: String {
        didSet { defaults.set(language, forKey: "app.language") }
    }
    /// 关闭最后一个窗口时退出应用（默认 false：保持驻留 Dock 的既有行为）
    @Published var quitOnLastWindowClosed: Bool {
        didSet { defaults.set(quitOnLastWindowClosed, forKey: "app.quitOnLastWindow") }
    }
    /// 终端回滚缓冲行数（SwiftTerm 默认 500；对新打开的终端生效）
    @Published var scrollbackLines: Int {
        didSet { defaults.set(scrollbackLines, forKey: "terminal.scrollback") }
    }
    /// 新建 SSH/SFTP 会话初始建连超时（秒；会话编辑器内仍可单独调整）
    @Published var sshConnectTimeoutSeconds: Int {
        didSet { defaults.set(sshConnectTimeoutSeconds, forKey: "app.connections.sshTimeout") }
    }
    /// 新建 RDP 会话默认分辨率（值域同 ProtocolSettings.resolution）
    @Published var rdpDefaultResolution: String {
        didSet { defaults.set(rdpDefaultResolution, forKey: "app.connections.rdpResolution") }
    }
    /// RDP 文件剪贴板（v0.28.40）：Mac ↔ Windows 复制文件/文件夹。默认开启。
    /// 关闭时仅同步文本（v0.28.39 行为），连接期生效。
    @Published var rdpFileClipboardEnabled: Bool {
        didSet { defaults.set(rdpFileClipboardEnabled, forKey: "app.connections.rdpFileClipboard") }
    }
    /// 新建 VNC 会话默认画质（值域同 ProtocolSettings.quality）
    @Published var vncDefaultQuality: String {
        didSet { defaults.set(vncDefaultQuality, forKey: "app.connections.vncQuality") }
    }
    // MARK: - RDP 显示（v0.28.38 分辨率与 UI 缩放适配）
    /// Windows UI 缩放档（0 = 自动 backingScale×100；125/150/175/200）——
    /// 经 Display Control Monitor Layout.DesktopScaleFactor 生效
    @Published var rdpUIScalePercent: Int {
        didSet { defaults.set(rdpUIScalePercent, forKey: "app.rdp.uiScale") }
    }
    /// RDP 画面缩放模式（fit=等比完整 / fill=填满裁切 / original=100% 原始像素）
    /// ——纯本地呈现，不触碰远程分辨率
    @Published var rdpZoomMode: String {
        didSet { defaults.set(rdpZoomMode, forKey: "app.rdp.zoom") }
    }
    /// RDP 键位映射模式（mac=Mac 习惯：⌘→Ctrl、⌥→Alt、⌃→Ctrl；
    /// windows=Windows 物理位：⌃→Ctrl、⌥→Alt、⌘→Win）。默认 mac。
    @Published var rdpKeyboardMode: String {
        didSet { defaults.set(rdpKeyboardMode, forKey: "app.rdp.keyboardMode") }
    }

    // MARK: 智能命令补全（v0.27 任务书 §8.4）

    // MARK: - SFTP（v0.28.65）

    /// 本地下载目录（拖出/下载文件的默认位置）
    @Published var sftpDownloadDirectory: String {
        didSet { defaults.set(sftpDownloadDirectory, forKey: "sftp.downloadDirectory") }
    }
    /// 文件夹并发直传路数（1–8）
    @Published var sftpMaxConcurrentUploads: Int {
        didSet { defaults.set(sftpMaxConcurrentUploads, forKey: "sftp.maxConcurrentUploads") }
    }
    /// 上传/下载覆盖同名文件前确认
    @Published var sftpConfirmOverwrite: Bool {
        didSet { defaults.set(sftpConfirmOverwrite, forKey: "sftp.confirmOverwrite") }
    }
    /// 文件夹展开方式："single" 单击 / "double" 双击
    @Published var sftpFolderExpandMode: String {
        didSet { defaults.set(sftpFolderExpandMode, forKey: "sftp.folderExpandMode") }
    }
    /// 双击远端文件夹时在终端执行 cd
    @Published var sftpDoubleClickSyncCD: Bool {
        didSet { defaults.set(sftpDoubleClickSyncCD, forKey: "sftp.doubleClickSyncCD") }
    }
    /// 传输历史保留条数（0 = 不记录）
    @Published var sftpHistoryLimit: Int {
        didSet { defaults.set(sftpHistoryLimit, forKey: "sftp.historyLimit") }
    }

    // MARK: - 监控（v0.28.65）

    /// 监控采集间隔（秒；与 MonitorManager 共用同一键）
    @Published var monitorIntervalSeconds: Int {
        didSet {
            defaults.set(monitorIntervalSeconds, forKey: "termflow.monitor.interval.v1")
            MonitorManager.shared?.setInterval(TimeInterval(monitorIntervalSeconds))
        }
    }
    /// 图表时间范围（分钟；1/5/30/自定义）
    @Published var monitorChartWindowMinutes: Int {
        didSet { defaults.set(monitorChartWindowMinutes, forKey: "termflow.monitor.chartWindowMinutes") }
    }

    // MARK: - AI 助手（v0.28.72）

    /// AI 助手总开关：关闭后右侧导航不再显示 AI 面板
    @Published var aiAssistantEnabled: Bool {
        didSet { defaults.set(aiAssistantEnabled, forKey: "ai.assistantEnabled") }
    }
    /// 上下文窗口（tokens）：对话历史超过该预算时按最早消息截断
    @Published var aiContextWindowTokens: Int {
        didSet { defaults.set(aiContextWindowTokens, forKey: "ai.contextWindowTokens") }
    }

    // MARK: SSH 连接生命周期（TF-CODE-QUALITY Phase 2）

    /// SSH 空闲自动断开（分钟；0 = 关闭，默认关闭——不改变既有用户行为）。
    /// 用户活动 = 键盘输入 / 粘贴（经 TerminalSession.send）；
    /// 服务器输出、监控轮询、传输进度不重置空闲计时。
    @Published var sshIdleDisconnectMinutes: Int {
        didSet { defaults.set(sshIdleDisconnectMinutes, forKey: "terminal.ssh.idleDisconnectMinutes") }
    }
    /// SSH 最大自动重连次数（0 = 不限，默认不限，保持既有行为）。
    /// 达到上限后进入失败态（可手动重连），不再无限循环重试。
    @Published var sshMaxReconnectAttempts: Int {
        didSet { defaults.set(sshMaxReconnectAttempts, forKey: "terminal.ssh.maxReconnectAttempts") }
    }

    /// 启用命令提示总开关
    @Published var suggestionEnabled: Bool {
        didSet { defaults.set(suggestionEnabled, forKey: "terminal.suggest.enabled") }
    }
    /// 弹窗最大候选数
    @Published var maxSuggestions: Int {
        didSet { defaults.set(maxSuggestions, forKey: "terminal.suggest.maxCount") }
    }
    /// 触发补全的最少输入字符数
    @Published var suggestionMinChars: Int {
        didSet { defaults.set(suggestionMinChars, forKey: "terminal.suggest.minChars") }
    }
    /// ↑↓ 键归 shell（历史导航）；false = 弹窗激活时接管候选导航（Fig 风格）
    @Published var arrowKeysNavigateHistory: Bool {
        didSet { defaults.set(arrowKeysNavigateHistory, forKey: "terminal.suggest.arrowHistory") }
    }
    /// 远程路径补全（P5）
    @Published var remotePathCompletionEnabled: Bool {
        didSet { defaults.set(remotePathCompletionEnabled, forKey: "terminal.suggest.remotePath") }
    }
    /// 候选里显示中文说明（false 时显示英文）
    @Published var suggestionChineseDescriptions: Bool {
        didSet { defaults.set(suggestionChineseDescriptions, forKey: "terminal.suggest.chineseDesc") }
    }
    /// 候选里显示分类图标
    @Published var suggestionShowIcons: Bool {
        didSet { defaults.set(suggestionShowIcons, forKey: "terminal.suggest.showIcons") }
    }
    /// 候选下方显示命令知识详情条（B3-B：说明 / 参数 / 别名 / 插入模板）
    ///
    /// 纯展示开关：关闭后弹窗高度与 B3 之前**逐像素一致**（不占位、不留白）。
    @Published var suggestionShowsKnowledgeDetail: Bool {
        didSet { defaults.set(suggestionShowsKnowledgeDetail, forKey: "terminal.suggest.knowledgeDetail") }
    }
    var colorScheme: ColorScheme? {
        // B4：DEBUG 构建下允许进程内覆盖外观（视觉核对通道）；
        // Release 无覆盖点，必须直接走用户设置，否则编译期找不到成员。
        #if DEBUG
        let raw = Self.debugAppearanceOverride ?? appearance
        #else
        let raw = appearance
        #endif
        // 始终返回具体深浅：跟随系统也解析为当前系统值，
        // 避免 `preferredColorScheme(nil)` 在 macOS 上延迟刷新（见 systemColorScheme 注释）。
        return Self.resolvedColorScheme(appearance: raw, system: systemColorScheme)
    }

    /// 把外观设置解析为具体颜色方案（纯函数，可单测）
    nonisolated static func resolvedColorScheme(appearance raw: String,
                                                system: ColorScheme) -> ColorScheme {
        switch raw {
        case "dark": return .dark
        case "light": return .light
        default: return system
        }
    }

    /// 读取 macOS 当前系统深浅（不依赖窗口 appearance 覆盖）
    @MainActor
    static func currentSystemColorScheme() -> ColorScheme {
        NSApplication.shared.effectiveAppearance
            .bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? .dark : .light
    }

    /// SwiftUI 场景 tint：「跟随系统」时不覆盖（nil 保持系统强调色），
    /// 预设时返回 TermFlowPalette.accent 让原生控件统一取色
    var accentTintColor: Color? {
        accent == "system" ? nil : TermFlowPalette.accent
    }

    // MARK: - 终端主题解析（Phase 13）

    var themeMode: TerminalThemeMode {
        get { TerminalThemeMode(rawValue: themeModeRaw) ?? .alwaysDark }
        set { themeModeRaw = newValue.rawValue }
    }

    /// macOS 系统外观（跟随系统模式使用，与应用外观设置无关）
    static var systemAppearance: TerminalTheme.Appearance {
        let match = NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua])
        return match == .aqua ? .light : .dark
    }

    /// 应用外观设置对应的深浅（系统模式时回落到 macOS 实际外观）
    var appResolvedAppearance: TerminalTheme.Appearance {
        switch appearance {
        case "dark": return .dark
        case "light": return .light
        default: return Self.systemAppearance
        }
    }

    /// 当前终端内容区域应使用的深浅外观
    var resolvedTerminalAppearance: TerminalTheme.Appearance {
        switch themeMode {
        case .followApp: return appResolvedAppearance
        case .followSystem: return Self.systemAppearance
        case .alwaysDark: return .dark
        case .alwaysLight: return .light
        case .custom: return resolvedTheme(id: customThemeID).appearance
        }
    }

    /// 当前生效的主题 id（不叠加色板）
    var activeThemeID: String {
        switch themeMode {
        case .followApp, .followSystem:
            return resolvedTerminalAppearance == .dark ? darkThemeID : lightThemeID
        case .alwaysDark: return darkThemeID
        case .alwaysLight: return lightThemeID
        case .custom: return customThemeID
        }
    }

    func resolvedTheme(id: String) -> TerminalTheme {
        TerminalThemeStore.shared.theme(id: id)
    }

    /// 全局主题：模式选中的主题 + 旧版自定义色板叠加（迁移期保持旧行为）
    var theme: TerminalTheme {
        resolvedTheme(id: activeThemeID).applying(customPalette)
    }

    /// 生效主题：会话临时 > 服务器 > 全局（服务器/会话主题不叠加全局自定义色板）
    func effectiveTheme(serverThemeID: String, sessionOverrideID: String?) -> TerminalTheme {
        if let sessionOverrideID, !sessionOverrideID.isEmpty {
            return resolvedTheme(id: sessionOverrideID)
        }
        if !serverThemeID.isEmpty {
            return resolvedTheme(id: serverThemeID)
        }
        return theme
    }

    /// 切换深浅模式时把当前自定义色板并入主题选择：
    /// 旧版「全局色板」语义在新版由自定义主题承载，切换时清除避免误遮挡。
    func selectActiveTheme(id: String) {
        switch themeMode {
        case .followApp, .followSystem, .alwaysDark:
            darkThemeID = id
        case .alwaysLight:
            lightThemeID = id
        case .custom:
            customThemeID = id
        }
        customPalette = nil
    }

    /// SwiftTerm CursorStyle tagName（blinkBlock / steadyBlock / blinkUnderline / ...）
    func swiftTermCursorStyle() -> String {
        let prefix = cursorBlink ? "blink" : "steady"
        let shape: String
        switch cursorStyle {
        case "bar": shape = "Bar"
        case "underline": shape = "Underline"
        default: shape = "Block"
        }
        return prefix + shape
    }

    var font: NSFont {
        NSFont(name: fontName, size: fontSize)
            ?? NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        fontName = defaults.string(forKey: "terminal.fontName") ?? "SF Mono"
        let size = defaults.double(forKey: "terminal.fontSize")
        fontSize = size > 0 ? size : 13
        // Phase 13 迁移：旧用户保持原有暗色终端（alwaysDark + 原 themeID），
        // 绝不因为升级把暗色终端变成浅色；旧键 terminal.themeID 保留不删除。
        let legacyThemeID = defaults.string(forKey: "terminal.themeID") ?? TerminalTheme.termFlowDark.id
        let initialMode = defaults.string(forKey: "terminal.theme.mode.v1")
            ?? TerminalThemeMode.alwaysDark.rawValue
        let initialDark = defaults.string(forKey: "terminal.theme.darkID") ?? legacyThemeID
        let initialLight = defaults.string(forKey: "terminal.theme.lightID") ?? TerminalTheme.termFlowLight.id
        let initialCustom = defaults.string(forKey: "terminal.theme.customID") ?? legacyThemeID
        themeID = legacyThemeID
        themeModeRaw = initialMode
        darkThemeID = initialDark
        lightThemeID = initialLight
        customThemeID = initialCustom
        // 首次迁移时写回新键（旧键 terminal.themeID 保持不变）
        if defaults.string(forKey: "terminal.theme.mode.v1") == nil {
            defaults.set(initialMode, forKey: "terminal.theme.mode.v1")
            defaults.set(initialDark, forKey: "terminal.theme.darkID")
            defaults.set(initialLight, forKey: "terminal.theme.lightID")
            defaults.set(initialCustom, forKey: "terminal.theme.customID")
        }
        cursorStyle = defaults.string(forKey: "terminal.cursorStyle") ?? "block"
        let line = defaults.double(forKey: "terminal.lineHeight")
        lineHeight = line > 0 ? CGFloat(line) : 1.0
        cursorBlink = defaults.object(forKey: "terminal.cursorBlink") as? Bool ?? true
        if let data = defaults.data(forKey: "terminal.customPalette"),
           let palette = try? JSONDecoder().decode(TerminalPaletteOverride.self, from: data) {
            customPalette = palette
        } else {
            customPalette = nil
        }
        func flag(_ key: String) -> Bool {
            defaults.object(forKey: key) as? Bool ?? true
        }
        semanticHighlightEnabled = flag("terminal.semantic.enabled")
        highlightIP = flag("terminal.semantic.ip")
        highlightURL = flag("terminal.semantic.url")
        highlightPath = flag("terminal.semantic.path")
        highlightError = flag("terminal.semantic.error")
        highlightWarning = flag("terminal.semantic.warning")
        highlightSuccess = flag("terminal.semantic.success")
        highlightTimestamp = flag("terminal.semantic.timestamp")
        highlightHash = flag("terminal.semantic.hash")
        appearance = defaults.string(forKey: "app.appearance") ?? "system"

        // v0.28.14 通用与连接（新增键默认值与旧键回读）
        accent = defaults.string(forKey: "app.accent") ?? "system"
        language = defaults.string(forKey: "app.language") ?? "system"
        quitOnLastWindowClosed = defaults.object(forKey: "app.quitOnLastWindow") as? Bool ?? false
        let scrollback = defaults.integer(forKey: "terminal.scrollback")
        scrollbackLines = scrollback > 0 ? scrollback : 500
        let sshTimeout = defaults.integer(forKey: "app.connections.sshTimeout")
        sshConnectTimeoutSeconds = sshTimeout > 0 ? sshTimeout : 30
        rdpDefaultResolution = defaults.string(forKey: "app.connections.rdpResolution") ?? "auto"
        vncDefaultQuality = defaults.string(forKey: "app.connections.vncQuality") ?? "balanced"
        // 文件剪贴板默认开启（object(forKey:) 区分「未设置」与「显式关闭」）
        rdpFileClipboardEnabled =
            defaults.object(forKey: "app.connections.rdpFileClipboard") as? Bool ?? true
        // RDP 显示（v0.28.38）
        rdpUIScalePercent = defaults.object(forKey: "app.rdp.uiScale") as? Int ?? 0
        rdpZoomMode = defaults.string(forKey: "app.rdp.zoom") ?? "fit"
        // 默认物理键位：Command→Win、Control→Control，避免把 macOS Command 直接当远端 Control
        rdpKeyboardMode = defaults.string(forKey: "app.rdp.keyboardMode") ?? "windows"

        // 智能命令补全（任务书 §8.4；设置页 UI 在 P6）
        suggestionEnabled = defaults.object(forKey: "terminal.suggest.enabled") as? Bool ?? true
        let maxCount = defaults.integer(forKey: "terminal.suggest.maxCount")
        maxSuggestions = maxCount > 0 ? maxCount : 10
        let minChars = defaults.integer(forKey: "terminal.suggest.minChars")
        suggestionMinChars = minChars > 0 ? minChars : 1
        arrowKeysNavigateHistory = defaults.object(forKey: "terminal.suggest.arrowHistory") as? Bool ?? false
        remotePathCompletionEnabled = defaults.object(forKey: "terminal.suggest.remotePath") as? Bool ?? true
        suggestionChineseDescriptions = defaults.object(forKey: "terminal.suggest.chineseDesc") as? Bool ?? true
        suggestionShowIcons = defaults.object(forKey: "terminal.suggest.showIcons") as? Bool ?? true
        suggestionShowsKnowledgeDetail = defaults.object(forKey: "terminal.suggest.knowledgeDetail") as? Bool ?? true

        // v0.28.65：SFTP
        let download = defaults.string(forKey: "sftp.downloadDirectory") ?? ""
        sftpDownloadDirectory = download.isEmpty
            ? (FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first?.path
               ?? NSHomeDirectory())
            : download
        let concurrent = defaults.integer(forKey: "sftp.maxConcurrentUploads")
        sftpMaxConcurrentUploads = concurrent > 0 ? min(max(concurrent, 1), 8) : 4
        sftpConfirmOverwrite = defaults.object(forKey: "sftp.confirmOverwrite") as? Bool ?? true
        sftpFolderExpandMode = defaults.string(forKey: "sftp.folderExpandMode") ?? "single"
        sftpDoubleClickSyncCD = defaults.object(forKey: "sftp.doubleClickSyncCD") as? Bool ?? false
        sftpHistoryLimit = defaults.object(forKey: "sftp.historyLimit") as? Int ?? 200

        // v0.28.65：监控（与 MonitorManager / MonitorSession 共用键）
        let monitorInterval = defaults.integer(forKey: "termflow.monitor.interval.v1")
        monitorIntervalSeconds = monitorInterval > 0 ? monitorInterval : 5
        let chartWindow = defaults.integer(forKey: "termflow.monitor.chartWindowMinutes")
        monitorChartWindowMinutes = chartWindow > 0 ? chartWindow : 5

        // v0.28.72：AI 助手
        aiAssistantEnabled = defaults.object(forKey: "ai.assistantEnabled") as? Bool ?? true
        let contextWindow = defaults.integer(forKey: "ai.contextWindowTokens")
        aiContextWindowTokens = contextWindow > 0 ? contextWindow : 8_000
        sshIdleDisconnectMinutes = defaults.object(forKey: "terminal.ssh.idleDisconnectMinutes") as? Int ?? 0
        sshMaxReconnectAttempts = defaults.object(forKey: "terminal.ssh.maxReconnectAttempts") as? Int ?? 0

        observeSystemAppearance()
    }

    /// 跟随系统时，系统深浅变化需要主动刷新（否则显式 scheme 会停留在旧值）。
    /// 主题切换由 DistributedNotificationCenter 广播；回到前台时再兜底校准一次，
    /// 避免极端情况下漏掉通知。
    private func observeSystemAppearance() {
        let themeChange = DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("AppleInterfaceThemeChangedNotification"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.refreshSystemColorScheme() }
        }
        let becameActive = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.refreshSystemColorScheme() }
        }
        appearanceObservers = [themeChange, becameActive]
    }

    private func refreshSystemColorScheme() {
        let next = Self.currentSystemColorScheme()
        guard next != systemColorScheme else { return }
        systemColorScheme = next
    }

    /// 供后台传输线程读取（不走 MainActor）
    nonisolated static func configuredMaxConcurrentUploads() -> Int {
        let value = UserDefaults.standard.integer(forKey: "sftp.maxConcurrentUploads")
        return value > 0 ? min(max(value, 1), 8) : 4
    }

    /// 监控历史窗口（秒）；MonitorSession 在后台线程调用
    nonisolated static func configuredHistoryWindow() -> TimeInterval {
        let minutes = UserDefaults.standard.integer(forKey: "termflow.monitor.chartWindowMinutes")
        return TimeInterval(minutes > 0 ? minutes : 5) * 60
    }

    /// 系统全部等宽字体族（供设置页选择）
    nonisolated static func monospacedFontFamilies() -> [String] {
        var result: Set<String> = []
        let families = NSFontManager.shared.availableFontFamilies
        for family in families {
            guard let members = NSFontManager.shared.availableMembers(ofFontFamily: family) as? [[Any]] else {
                continue
            }
            for member in members {
                // member: [fontName, style, weight, traits]
                guard member.count >= 4, let traits = member[3] as? Int else { continue }
                if traits & NSFontMonoSpaceTrait != 0 {
                    result.insert(family)
                    break
                }
            }
        }
        return result.sorted { $0.localizedCompare($1) == .orderedAscending }
    }
}
