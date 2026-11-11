import Foundation
import AppKit
import SwiftUI

/// 终端外观设置（字体/字号/主题/光标），UserDefaults 持久化
@MainActor
final class TerminalSettings: ObservableObject {
    static let shared = TerminalSettings()

    private let defaults: UserDefaults

    @Published var fontName: String {
        didSet { defaults.set(fontName, forKey: "terminal.fontName") }
    }
    @Published var fontSize: CGFloat {
        didSet { defaults.set(Double(fontSize), forKey: "terminal.fontSize") }
    }
    @Published var themeID: String {
        didSet { defaults.set(themeID, forKey: "terminal.themeID") }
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

    // MARK: 智能命令补全（v0.27 任务书 §8.4）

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
    var colorScheme: ColorScheme? {
        switch appearance {
        case "dark": return .dark
        case "light": return .light
        default: return nil
        }
    }

    /// SwiftUI 场景 tint：「跟随系统」时不覆盖（nil 保持系统强调色），
    /// 预设时返回 TermFlowPalette.accent 让原生控件统一取色
    var accentTintColor: Color? {
        accent == "system" ? nil : TermFlowPalette.accent
    }

    var theme: TerminalTheme {
        TerminalTheme.builtin(id: themeID).applying(customPalette)
    }

    /// 生效主题：会话临时 > 服务器 > 全局（服务器/会话主题使用官方色板，不叠加全局自定义）
    func effectiveTheme(serverThemeID: String, sessionOverrideID: String?) -> TerminalTheme {
        if let sessionOverrideID, !sessionOverrideID.isEmpty {
            return TerminalTheme.builtin(id: sessionOverrideID)
        }
        if !serverThemeID.isEmpty {
            return TerminalTheme.builtin(id: serverThemeID)
        }
        return theme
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
        themeID = defaults.string(forKey: "terminal.themeID") ?? TerminalTheme.termFlowDark.id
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
