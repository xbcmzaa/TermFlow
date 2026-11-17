import Foundation

// MARK: - 终端外观模式（Phase 13）
//
// 与应用外观（app.appearance）完全独立：
// - followApp：跟随 TermFlow 应用外观
// - followSystem：跟随 macOS 系统外观
// - alwaysDark / alwaysLight：固定深浅
// - custom：使用用户明确选择的主题（customThemeID）
//
// 两者在应用本身也跟随系统时表现可能相同，但底层设置与语义不同。

enum TerminalThemeMode: String, CaseIterable, Codable, Sendable {
    case followApp
    case followSystem
    case alwaysDark
    case alwaysLight
    case custom

    var title: String {
        switch self {
        case .followApp: return "跟随应用外观"
        case .followSystem: return "跟随 macOS 系统外观"
        case .alwaysDark: return "始终深色"
        case .alwaysLight: return "始终浅色"
        case .custom: return "自定义"
        }
    }
}

// MARK: - 用户自定义主题存储
//
// 内置主题不写入存储、不可被覆盖；编辑内置主题时创建独立副本。
// 自定义主题与内置主题共享同一 TerminalTheme 模型，便于导入导出。

@MainActor
final class TerminalThemeStore: ObservableObject {
    static let shared = TerminalThemeStore()

    private enum Key {
        static let custom = "terminal.themes.custom.v1"
    }

    private let defaults: UserDefaults

    @Published private(set) var customThemes: [TerminalTheme]
    /// 主题集合版本（增删改自增；设置页与导入预览据此刷新）
    @Published private(set) var revision: Int = 0

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Key.custom),
           let decoded = try? JSONDecoder().decode([TerminalTheme].self, from: data) {
            customThemes = decoded.filter { $0.ansi.count == 16 }
        } else {
            // 解码失败时保留原始字节供诊断，避免静默覆盖损坏数据
            if let broken = defaults.data(forKey: Key.custom), !broken.isEmpty,
               defaults.data(forKey: Key.custom + ".corrupt") == nil {
                defaults.set(broken, forKey: Key.custom + ".corrupt")
            }
            customThemes = []
        }
    }

    // MARK: 读取

    /// 内置 + 自定义（设置页列表顺序）
    var allThemes: [TerminalTheme] {
        TerminalTheme.builtins + customThemes
    }

    func themes(for appearance: TerminalTheme.Appearance) -> [TerminalTheme] {
        allThemes.filter { $0.appearance == appearance }
    }

    func theme(id: String) -> TerminalTheme {
        TerminalTheme.resolve(id: id, custom: customThemes)
    }

    func contains(id: String) -> Bool {
        allThemes.contains { $0.id == id }
    }

    func isBuiltIn(id: String) -> Bool {
        TerminalTheme.builtins.contains { $0.id == id }
    }

    /// 查找同名同色的已存在主题（内置或自定义），用于重复导入时跳过
    func equivalentTheme(to theme: TerminalTheme) -> TerminalTheme? {
        let name = theme.name.trimmingCharacters(in: .whitespacesAndNewlines)
        return allThemes.first {
            $0.name.trimmingCharacters(in: .whitespacesAndNewlines) == name
                && $0.paletteSignature == theme.paletteSignature
        }
    }

    // MARK: 编辑

    /// 新建空主题（基于当前主题的浅/深外观）
    func makeNewTheme(basedOn base: TerminalTheme,
                      appearance: TerminalTheme.Appearance,
                      name: String = "新主题") -> TerminalTheme {
        var copy = base
        copy.id = "custom-" + UUID().uuidString
        copy.name = name
        copy.appearance = appearance
        copy.isBuiltIn = false
        copy.source = "custom"
        copy.author = NSFullUserName()
        copy.themeDescription = "用户自定义主题"
        copy.createdAt = Date()
        copy.updatedAt = Date()
        return copy
    }

    /// 复制任意主题（内置主题复制后成为独立自定义主题）
    func duplicate(_ theme: TerminalTheme, name: String? = nil) -> TerminalTheme {
        theme.duplicated(id: "custom-" + UUID().uuidString, name: name)
    }

    @discardableResult
    func add(_ theme: TerminalTheme) -> TerminalTheme {
        var stored = theme
        stored.isBuiltIn = false
        if stored.source.isEmpty { stored.source = "custom" }
        stored.updatedAt = Date()
        if let index = customThemes.firstIndex(where: { $0.id == stored.id }) {
            customThemes[index] = stored
        } else {
            customThemes.append(stored)
        }
        persist()
        return stored
    }

    @discardableResult
    func update(_ theme: TerminalTheme) -> TerminalTheme {
        guard let index = customThemes.firstIndex(where: { $0.id == theme.id }) else {
            return add(theme)
        }
        var stored = theme
        stored.isBuiltIn = false
        stored.updatedAt = Date()
        customThemes[index] = stored
        persist()
        return stored
    }

    func remove(id: String) {
        customThemes.removeAll { $0.id == id }
        persist()
    }

    /// 确保主题可编辑：内置主题返回副本，自定义主题原样返回
    func editableCopy(of theme: TerminalTheme) -> TerminalTheme {
        isBuiltIn(id: theme.id) ? duplicate(theme, name: "\(theme.name) 副本") : theme
    }

    // MARK: 持久化

    private func persist() {
        revision += 1
        if let data = try? JSONEncoder().encode(customThemes) {
            defaults.set(data, forKey: Key.custom)
        }
    }
}
