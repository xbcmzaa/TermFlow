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
    /// NSApp.effectiveAppearance 的 KVO 兜底（通知偶发缺失时仍能刷新系统深浅）。
    nonisolated(unsafe) private var effectiveAppearanceObservation: NSKeyValueObservation?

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
        effectiveAppearanceObservation?.invalidate()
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
        didSet {
            defaults.set(themeModeRaw, forKey: "terminal.theme.mode.v1")
            // 用户显式切换过模式后，不再被「默认跟随外观」的一次性迁移改写。
            defaults.set(true, forKey: "terminal.theme.mode.explicit.v1")
        }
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
    /// RDP 音频输出（TF-NETCATTY-01）：远程声音播放到 Mac 扬声器，默认开启。
    /// 使用原生 macOS 音频后端（AVAudioEngine）；下次连接生效。
    @Published var rdpAudioOutputEnabled: Bool {
        didSet { defaults.set(rdpAudioOutputEnabled, forKey: "app.connections.rdpAudioOutput") }
    }
    /// RDP 本地播放音量（0...1，默认 1）：只影响本机播放，不改变远端音量。
    @Published var rdpAudioVolume: Double {
        didSet { defaults.set(rdpAudioVolume, forKey: "app.connections.rdpAudioVolume") }
    }
    /// RDP 本地静音（默认 false）：只影响本机播放。
    @Published var rdpAudioMuted: Bool {
        didSet { defaults.set(rdpAudioMuted, forKey: "app.connections.rdpAudioMuted") }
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
    /// RDP 本地画面模式（fit=适应窗口 / fill=拉伸填充 / original=1:1 原始尺寸）
    /// ——纯本地呈现，不触碰远程分辨率（是否跟随窗口由 rdpAutoResolution 决定）
    @Published var rdpZoomMode: String {
        didSet { defaults.set(rdpZoomMode, forKey: "app.rdp.zoom") }
    }
    /// 远端分辨率是否随窗口/显示器动态自适应（TF-RDP-DISPLAY-03）。
    /// false = 固定分辨率（预设/自定义），窗口变化只影响本地呈现。
    @Published var rdpAutoResolution: Bool {
        didSet { defaults.set(rdpAutoResolution, forKey: "app.rdp.autoResolution") }
    }
    /// 动态自适应的清晰度上限（0 = 原生，不限制长边；1920/1280 = 平衡/流畅）。
    /// 仅限制远端分辨率，不改变本地缩放模式；用于带宽/GPU 与清晰度的取舍。
    @Published var rdpDynamicMaxDimension: Int {
        didSet { defaults.set(rdpDynamicMaxDimension, forKey: "app.rdp.dynamicMaxDimension") }
    }
    /// 固定分辨率（0 = 未设置）；仅 rdpAutoResolution=false 时生效。
    @Published var rdpFixedWidth: Int {
        didSet { defaults.set(rdpFixedWidth, forKey: "app.rdp.fixedWidth") }
    }
    @Published var rdpFixedHeight: Int {
        didSet { defaults.set(rdpFixedHeight, forKey: "app.rdp.fixedHeight") }
    }
    /// RDP 键位映射模式（mac=Mac 习惯：⌘→Ctrl、⌥→Alt、⌃→Ctrl；
    /// windows=Windows 物理位：⌃→Ctrl、⌥→Alt、⌘→Win）。默认 windows。
    @Published var rdpKeyboardMode: String {
        didSet { defaults.set(rdpKeyboardMode, forKey: "app.rdp.keyboardMode") }
    }
    /// 只读模式：本机键鼠/滚轮输入不下发远端（工具栏真实拦截，不隐藏画面）。
    @Published var rdpReadOnly: Bool {
        didSet { defaults.set(rdpReadOnly, forKey: "app.rdp.readOnly") }
    }
    /// 剪贴板同步开关：关闭后不再把本机剪贴板变化推送远端，也不接收远端文本。
    @Published var rdpClipboardSync: Bool {
        didSet { defaults.set(rdpClipboardSync, forKey: "app.rdp.clipboardSync") }
    }

    // MARK: - 连接日志 / 会话录制（TF-SESSION-LOGS）

    /// SSH 会话自动记录输出日志（默认开启；会话内不再提供开关）。
    /// 旧键 `logs.session.enabled` 显式关闭的用户继续尊重其选择。
    @Published var sessionLogsEnabled: Bool {
        didSet { defaults.set(sessionLogsEnabled, forKey: "logs.session.enabled") }
    }
    /// 连接日志根目录；空 = `~/Library/Application Support/TermFlow/ConnectionLogs`。
    @Published var connectionLogsDirectory: String {
        didSet { defaults.set(connectionLogsDirectory, forKey: "logs.directory") }
    }
    /// 日志保留天数（0 = 永久保留）。
    @Published var connectionLogsRetentionDays: Int {
        didSet { defaults.set(connectionLogsRetentionDays, forKey: "logs.retentionDays") }
    }
    /// 日志总容量上限（MB，0 = 不限制）。
    @Published var connectionLogsMaxMB: Int {
        didSet { defaults.set(connectionLogsMaxMB, forKey: "logs.maxMB") }
    }
    /// RDP 连接后自动开始录制（每个会话仍可在工具栏单独启停）。
    @Published var rdpAutoRecord: Bool {
        didSet { defaults.set(rdpAutoRecord, forKey: "app.rdp.autoRecord") }
    }
    /// 录像画质："high" / "balanced" / "small"——只影响 H.264 目标码率，不改帧率/分辨率。
    @Published var rdpRecordingQuality: String {
        didSet { defaults.set(rdpRecordingQuality, forKey: "app.rdp.recordingQuality") }
    }

    // MARK: - 截图（TF-SESSION-LOGS 同族）

    /// 截图默认保存目录；空 = `~/Pictures/TermFlow Screenshots`。
    @Published var screenshotDirectory: String {
        didSet { defaults.set(screenshotDirectory, forKey: "screenshots.directory") }
    }
    /// 截图格式："png" / "jpeg"。
    @Published var screenshotFormat: String {
        didSet { defaults.set(screenshotFormat, forKey: "screenshots.format") }
    }
    /// JPEG 压缩质量（0.5...1.0）；PNG 忽略该值。
    @Published var screenshotQuality: Double {
        didSet { defaults.set(screenshotQuality, forKey: "screenshots.quality") }
    }

    // MARK: - 右侧本机终端

    /// 默认 shell 绝对路径；空 = 跟随 `$SHELL`（/etc/shells 兜底）。
    @Published var localTerminalShellPath: String {
        didSet { defaults.set(localTerminalShellPath, forKey: "localTerminal.shellPath") }
    }
    /// 新建本机终端的起始目录；空 = 用户主目录。
    @Published var localTerminalStartDirectory: String {
        didSet { defaults.set(localTerminalStartDirectory, forKey: "localTerminal.startDirectory") }
    }
    /// 本机终端自动记录输出日志（默认开启；独立于 SSH 开关）。
    /// 旧键 `localTerminal.logging` 显式关闭的用户继续尊重其选择。
    @Published var localTerminalLoggingEnabled: Bool {
        didSet { defaults.set(localTerminalLoggingEnabled, forKey: "localTerminal.logging") }
    }

    // MARK: - RDP 打开方式与共享目录

    /// 双击 RDP 会话的默认打开方式："builtin" 内置远程桌面 / "windowsApp" 交给 Windows App。
    @Published var rdpOpenMode: String {
        didSet { defaults.set(rdpOpenMode, forKey: "app.rdp.openMode") }
    }
    /// 新增共享目录时默认勾选只读（已有共享保持各自配置）。
    @Published var rdpSharesReadOnlyByDefault: Bool {
        didSet { defaults.set(rdpSharesReadOnlyByDefault, forKey: "app.rdp.sharesReadOnlyByDefault") }
    }

    /// 终端内容区域左右内边距（pt）。
    @Published var terminalPadding: CGFloat {
        didSet { defaults.set(Double(terminalPadding), forKey: "terminal.padding") }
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

    /// 把应用外观设置解析为终端的深浅（系统模式回落到给定系统值，纯函数便于测试）
    nonisolated static func themeAppearance(appAppearance raw: String,
                                            system: TerminalTheme.Appearance) -> TerminalTheme.Appearance {
        switch raw {
        case "dark": return .dark
        case "light": return .light
        default: return system
        }
    }

    /// 当前终端内容区域应使用的深浅外观
    var resolvedTerminalAppearance: TerminalTheme.Appearance {
        switch themeMode {
        case .followApp:
            return Self.themeAppearance(appAppearance: appearance,
                                        system: systemColorScheme.terminalThemeAppearance)
        case .followSystem: return systemColorScheme.terminalThemeAppearance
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
        // Phase 13 迁移（v0.40.2 修正）：
        // - 旧用户显式选过主题（旧 themeID 不是内置默认深色）→ 保持 alwaysDark；
        // - 从未选择过主题 / 新安装 → 默认 followApp，避免浅色应用里终端仍是深色。
        let storedLegacyThemeID = defaults.string(forKey: "terminal.themeID")
        let legacyThemeID = storedLegacyThemeID ?? TerminalTheme.termFlowDark.id
        let storedMode = defaults.string(forKey: "terminal.theme.mode.v1")
            .flatMap(TerminalThemeMode.init(rawValue:))
        let modeWasExplicit = defaults.bool(forKey: "terminal.theme.mode.explicit.v1")
        let storedDark = defaults.string(forKey: "terminal.theme.darkID")
        let initialMode: TerminalThemeMode
        if let storedMode {
            // 旧版迁移把所有人都写成 alwaysDark；若从未显式改过且仍在使用默认深色，
            // 视为「未选择」→ 跟随外观（用户改回「始终深色」后会写入 explicit 标记）。
            let usesDefaultDark = (storedDark ?? legacyThemeID) == TerminalTheme.termFlowDark.id
                && legacyThemeID == TerminalTheme.termFlowDark.id
            initialMode = (storedMode == .alwaysDark && !modeWasExplicit && usesDefaultDark)
                ? .followApp : storedMode
        } else {
            initialMode = storedLegacyThemeID == nil
                || storedLegacyThemeID == TerminalTheme.termFlowDark.id
                ? .followApp : .alwaysDark
        }
        let initialDark = storedDark ?? legacyThemeID
        let initialLight = defaults.string(forKey: "terminal.theme.lightID") ?? TerminalTheme.termFlowLight.id
        let initialCustom = defaults.string(forKey: "terminal.theme.customID") ?? legacyThemeID
        themeID = legacyThemeID
        themeModeRaw = initialMode.rawValue
        darkThemeID = initialDark
        lightThemeID = initialLight
        customThemeID = initialCustom
        // 写回新键（旧键 terminal.themeID 保持不变）
        if defaults.string(forKey: "terminal.theme.mode.v1") != initialMode.rawValue {
            defaults.set(initialMode.rawValue, forKey: "terminal.theme.mode.v1")
        }
        if storedDark == nil {
            defaults.set(initialDark, forKey: "terminal.theme.darkID")
        }
        if defaults.string(forKey: "terminal.theme.lightID") == nil {
            defaults.set(initialLight, forKey: "terminal.theme.lightID")
        }
        if defaults.string(forKey: "terminal.theme.customID") == nil {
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
        // TF-NETCATTY-01：音频输出默认开启（显式关闭才不请求 rdpsnd）
        rdpAudioOutputEnabled =
            defaults.object(forKey: "app.connections.rdpAudioOutput") as? Bool ?? true
        rdpAudioVolume = defaults.object(forKey: "app.connections.rdpAudioVolume") as? Double ?? 1
        rdpAudioMuted = defaults.object(forKey: "app.connections.rdpAudioMuted") as? Bool ?? false
        // RDP 显示（v0.28.38）
        rdpUIScalePercent = defaults.object(forKey: "app.rdp.uiScale") as? Int ?? 0
        rdpZoomMode = defaults.string(forKey: "app.rdp.zoom") ?? "fit"
        rdpAutoResolution =
            defaults.object(forKey: "app.rdp.autoResolution") as? Bool ?? true
        rdpDynamicMaxDimension =
            defaults.object(forKey: "app.rdp.dynamicMaxDimension") as? Int ?? 0
        rdpFixedWidth = defaults.object(forKey: "app.rdp.fixedWidth") as? Int ?? 0
        rdpFixedHeight = defaults.object(forKey: "app.rdp.fixedHeight") as? Int ?? 0
        // 默认物理键位：Command→Win、Control→Control，避免把 macOS Command 直接当远端 Control
        rdpKeyboardMode = defaults.string(forKey: "app.rdp.keyboardMode") ?? "windows"
        rdpReadOnly = defaults.object(forKey: "app.rdp.readOnly") as? Bool ?? false
        rdpClipboardSync = defaults.object(forKey: "app.rdp.clipboardSync") as? Bool ?? true
        // TF-SESSION-LOGS：SSH / 本机终端默认记录；旧键已显式关闭的值继续生效。
        let legacySessionLogsEnabled = defaults.object(forKey: "logs.session.enabled") as? Bool
        sessionLogsEnabled = legacySessionLogsEnabled ?? true
        connectionLogsDirectory = defaults.string(forKey: "logs.directory") ?? ""
        let logRetention = defaults.object(forKey: "logs.retentionDays") as? Int ?? 30
        connectionLogsRetentionDays = logRetention >= 0 ? logRetention : 30
        let logMaxMB = defaults.object(forKey: "logs.maxMB") as? Int ?? 2048
        connectionLogsMaxMB = logMaxMB >= 0 ? logMaxMB : 2048
        // TF-SESSION-LOGS：RDP 录屏保持默认关闭；用户可在设置中开启，或在会话内临时开启
        rdpAutoRecord = defaults.object(forKey: "app.rdp.autoRecord") as? Bool ?? false
        rdpRecordingQuality = defaults.string(forKey: "app.rdp.recordingQuality") ?? "balanced"
        screenshotDirectory = defaults.string(forKey: "screenshots.directory") ?? ""
        screenshotFormat = defaults.string(forKey: "screenshots.format") ?? "png"
        let shotQuality = defaults.object(forKey: "screenshots.quality") as? Double ?? 0.9
        screenshotQuality = min(max(shotQuality, 0.5), 1.0)
        // 本机终端：新键优先；旧键 termflow.localTerminal.shell 只做一次性迁移读取。
        let legacyLocalShell = defaults.string(forKey: "termflow.localTerminal.shell") ?? ""
        let localShell = defaults.string(forKey: "localTerminal.shellPath") ?? legacyLocalShell
        localTerminalShellPath = localShell
        if defaults.string(forKey: "localTerminal.shellPath") == nil, !legacyLocalShell.isEmpty {
            defaults.set(legacyLocalShell, forKey: "localTerminal.shellPath")
        }
        localTerminalStartDirectory = defaults.string(forKey: "localTerminal.startDirectory") ?? ""
        // 本机终端：新键优先；旧版只有全局开关显式关闭时，同步为本机默认关闭。
        localTerminalLoggingEnabled =
            defaults.object(forKey: "localTerminal.logging") as? Bool ?? (legacySessionLogsEnabled ?? true)
        rdpOpenMode = defaults.string(forKey: "app.rdp.openMode") ?? "builtin"
        rdpSharesReadOnlyByDefault =
            defaults.object(forKey: "app.rdp.sharesReadOnlyByDefault") as? Bool ?? false
        let padding = defaults.object(forKey: "terminal.padding") as? Double ?? 14
        terminalPadding = CGFloat(min(max(padding, 0), 40))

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
        // 分布通知偶发延迟/缺失时，用 KVO 兜底；effectiveAppearance 变化即刷新。
        effectiveAppearanceObservation = NSApp.observe(\.effectiveAppearance, options: [.new]) { [weak self] _, _ in
            Task { @MainActor [weak self] in self?.refreshSystemColorScheme() }
        }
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

private extension ColorScheme {
    /// SwiftUI 深浅 → 终端主题外观（终端主题只用 light/dark 两档）
    var terminalThemeAppearance: TerminalTheme.Appearance {
        self == .dark ? .dark : .light
    }
}
