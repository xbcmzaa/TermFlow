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
    /// App 外观："system" 跟随系统 / "dark" / "light"
    @Published var appearance: String {
        didSet { defaults.set(appearance, forKey: "app.appearance") }
    }
    /// 已保存密码用 Touch ID / 开机密码保护（写入路由与 KeychainStore 共用同一 UserDefaults 键）
    @Published var useTouchID: Bool {
        didSet { defaults.set(useTouchID, forKey: KeychainStore.touchIDDefaultsKey) }
    }

    var colorScheme: ColorScheme? {
        switch appearance {
        case "dark": return .dark
        case "light": return .light
        default: return nil
        }
    }

    var theme: TerminalTheme {
        TerminalTheme.builtin(id: themeID)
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
        themeID = defaults.string(forKey: "terminal.themeID") ?? TerminalTheme.xtermDark.id
        cursorStyle = defaults.string(forKey: "terminal.cursorStyle") ?? "block"
        appearance = defaults.string(forKey: "app.appearance") ?? "system"
        useTouchID = defaults.bool(forKey: KeychainStore.touchIDDefaultsKey)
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
