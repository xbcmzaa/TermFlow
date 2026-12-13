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
        static let favorites = "terminal.themes.favorites.v1"
    }

    private let defaults: UserDefaults

    @Published private(set) var customThemes: [TerminalTheme]
    /// 收藏的主题 id（内置与自定义均可收藏；只存引用，不改变主题数据）
    @Published private(set) var favoriteIDs: Set<String>
    /// 主题集合版本（增删改自增；设置页与导入预览据此刷新）
    @Published private(set) var revision: Int = 0
    /// 编辑期临时主题（仅内存）：用户在编辑器里点「应用到当前终端」时写入，
    /// 只被显式设置 themeOverrideID 的会话解析到，不改动已保存的自定义主题。
    @Published private(set) var transientThemes: [String: TerminalTheme] = [:]

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        var loadedCustom: [TerminalTheme] = []
        if let data = defaults.data(forKey: Key.custom),
           let decoded = try? JSONDecoder().decode([TerminalTheme].self, from: data) {
            loadedCustom = decoded.filter { $0.ansi.count == 16 }
        } else {
            // 解码失败时保留原始字节供诊断，避免静默覆盖损坏数据
            if let broken = defaults.data(forKey: Key.custom), !broken.isEmpty,
               defaults.data(forKey: Key.custom + ".corrupt") == nil {
                defaults.set(broken, forKey: Key.custom + ".corrupt")
            }
        }
        customThemes = loadedCustom
        // 过滤已不存在的 id（例如历史版本删除了自定义主题但收藏未同步）
        let validIDs = Set(TerminalTheme.builtins.map(\.id) + loadedCustom.map(\.id))
        favoriteIDs = Set(defaults.stringArray(forKey: Key.favorites) ?? [])
            .intersection(validIDs)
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
        if let transient = transientThemes[id] { return transient }
        return TerminalTheme.resolve(id: id, custom: customThemes)
    }

    func contains(id: String) -> Bool {
        transientThemes[id] != nil || allThemes.contains { $0.id == id }
    }

    func isBuiltIn(id: String) -> Bool {
        TerminalTheme.builtins.contains { $0.id == id }
    }

    // MARK: 收藏

    func isFavorite(id: String) -> Bool {
        favoriteIDs.contains(id)
    }

    /// 收藏 / 取消收藏；只允许已存在的主题，返回值表示操作后的收藏状态
    @discardableResult
    func toggleFavorite(id: String) -> Bool {
        guard contains(id: id) else { return false }
        let next: Bool
        if favoriteIDs.contains(id) {
            favoriteIDs.remove(id)
            next = false
        } else {
            favoriteIDs.insert(id)
            next = true
        }
        defaults.set(Array(favoriteIDs).sorted(), forKey: Key.favorites)
        return next
    }

    var favoriteThemes: [TerminalTheme] {
        allThemes.filter { favoriteIDs.contains($0.id) }
    }

    // MARK: 编辑期临时主题

    /// 写入临时主题（仅内存，不落盘）；供编辑器「应用到当前终端」使用
    func setTransient(_ theme: TerminalTheme, id: String) {
        transientThemes[id] = theme
    }

    func clearTransient(id: String) {
        transientThemes.removeValue(forKey: id)
    }

    func clearAllTransient() {
        transientThemes.removeAll()
    }

    /// 查找同名同色的已存在主题（保留旧行为，供 UI/测试判断完全相同的记录）
    func equivalentTheme(to theme: TerminalTheme) -> TerminalTheme? {
        let name = theme.name.trimmingCharacters(in: .whitespacesAndNewlines)
        return allThemes.first {
            $0.name.trimmingCharacters(in: .whitespacesAndNewlines) == name
                && $0.paletteSignature == theme.paletteSignature
        }
    }

    /// 仅按颜色指纹匹配（覆盖外观 + 背景/前景/光标/选区 + ANSI 16 色）。
    /// 用于导入去重：同一文件即使名称被自动改写，也不会重复生成副本。
    func paletteDuplicate(of theme: TerminalTheme) -> TerminalTheme? {
        allThemes.first { $0.paletteSignature == theme.paletteSignature }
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
        favoriteIDs.remove(id)
        transientThemes.removeValue(forKey: id)
        defaults.set(Array(favoriteIDs).sorted(), forKey: Key.favorites)
        persist()
    }

    // MARK: 导入

    struct ImportResult {
        let theme: TerminalTheme
        /// 库中已存在同色主题（颜色指纹相同）：没有新增记录
        let isDuplicate: Bool
        /// 名称与现有主题冲突，已自动生成新名称
        let renamed: Bool
    }

    /// 导入主题：不覆盖已有数据；同名同色视为重复，名称冲突自动加序号，ID 冲突重新生成。
    func importTheme(_ theme: TerminalTheme) -> ImportResult {
        let normalizedName = theme.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if let existing = equivalentTheme(to: theme) ?? paletteDuplicate(of: theme) {
            return ImportResult(theme: existing, isDuplicate: true, renamed: false)
        }
        var stored = theme
        var renamed = false
        if normalizedName.isEmpty {
            stored.name = uniqueName(basedOn: "导入主题")
            renamed = true
        } else if allThemes.contains(where: {
            $0.name.trimmingCharacters(in: .whitespacesAndNewlines) == normalizedName
        }) {
            stored.name = uniqueName(basedOn: normalizedName)
            renamed = true
        }
        if stored.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || contains(id: stored.id) {
            stored.id = "custom-" + UUID().uuidString
        }
        stored.isBuiltIn = false
        if stored.source.isEmpty { stored.source = "imported" }
        stored.createdAt = Date()
        stored.updatedAt = Date()
        let installed = add(stored)
        return ImportResult(theme: installed, isDuplicate: false, renamed: renamed)
    }

    /// 生成不与现有主题冲突的名称（`名称 2`、`名称 3`…）
    func uniqueName(basedOn name: String) -> String {
        let base = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let existing = Set(allThemes.map { $0.name.trimmingCharacters(in: .whitespacesAndNewlines) })
        guard existing.contains(base) else { return base }
        var index = 2
        while existing.contains("\(base) \(index)") { index += 1 }
        return "\(base) \(index)"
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
