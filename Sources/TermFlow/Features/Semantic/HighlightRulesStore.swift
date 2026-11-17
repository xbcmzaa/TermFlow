import Foundation

// MARK: - 高亮规则存储（v0.28.66）
//
// UserDefaults JSON 持久化；终端「高亮规则」设置页与渲染桥共用同一实例。
// revision 在每次规则集合变化时 +1，渲染侧据此判断是否需要重建快照
// （NSRegularExpression 不可比较，用版本号 + 解析后颜色数组共同判定）。

@MainActor
final class HighlightRulesStore: ObservableObject {
    static let shared = HighlightRulesStore()

    private enum Key {
        /// Phase 13 新格式（深浅双样式 / 匹配类型 / 分类）；旧键只读不覆盖
        static let rules = "terminal.highlight.rules.v2"
        static let legacyRules = "terminal.highlight.rules.v1"
        static let presets = "terminal.highlight.presets.v1"
    }

    private let defaults: UserDefaults

    @Published private(set) var rules: [HighlightRule]
    @Published private(set) var presets: [HighlightPreset]
    /// 当前规则来自哪个方案（nil = 自定义 / 编辑中）
    @Published private(set) var activePresetID: UUID?
    /// 规则集合版本（任何增删改都自增）
    @Published private(set) var revision: Int = 0

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        // 优先读 v2；没有则读取旧 v1（旧 JSON 由 HighlightRule 的容错解码转换为新模型）。
        // 旧键保留不删除，迁移失败也不会丢数据。
        if let data = defaults.data(forKey: Key.rules),
           let decoded = try? JSONDecoder().decode([HighlightRule].self, from: data),
           !decoded.isEmpty {
            self.rules = decoded
        } else if let broken = defaults.data(forKey: Key.rules),
                  !broken.isEmpty,
                  defaults.data(forKey: Key.rules + ".corrupt") == nil {
            // 解码失败：保留原始字节供诊断，不静默丢弃
            defaults.set(broken, forKey: Key.rules + ".corrupt")
            self.rules = HighlightRuleDefaults.terminalRules()
        } else if let legacy = defaults.data(forKey: Key.legacyRules),
                  let decoded = try? JSONDecoder().decode([HighlightRule].self, from: legacy),
                  !decoded.isEmpty {
            self.rules = decoded
        } else {
            self.rules = HighlightRuleDefaults.terminalRules()
        }
        if let data = defaults.data(forKey: Key.presets),
           let decoded = try? JSONDecoder().decode([HighlightPreset].self, from: data) {
            self.presets = decoded
        } else {
            self.presets = []
        }
        self.activePresetID = nil
    }

    // MARK: 读取

    /// 启用中的规则，按优先级升序（同优先级按数组顺序）
    var enabledRules: [HighlightRule] {
        rules.enumerated()
            .filter { $0.element.isEnabled && $0.element.isValid }
            .sorted {
                $0.element.priority == $1.element.priority
                    ? $0.offset < $1.offset
                    : $0.element.priority < $1.element.priority
            }
            .map(\.element)
    }

    var enabledCount: Int {
        rules.filter { $0.isEnabled && $0.isValid }.count
    }

    // MARK: 编辑

    func add(_ rule: HighlightRule) {
        rules.append(rule)
        didEdit()
    }

    func update(_ rule: HighlightRule) {
        guard let index = rules.firstIndex(where: { $0.id == rule.id }) else { return }
        rules[index] = rule
        didEdit()
    }

    func remove(id: UUID) {
        rules.removeAll { $0.id == id }
        didEdit()
    }

    func toggle(id: UUID) {
        guard let index = rules.firstIndex(where: { $0.id == id }) else { return }
        rules[index].isEnabled.toggle()
        didEdit()
    }

    func movePriority(id: UUID, delta: Int) {
        guard let index = rules.firstIndex(where: { $0.id == id }) else { return }
        let next = max(1, min(999, rules[index].priority + delta))
        guard next != rules[index].priority else { return }
        rules[index].priority = next
        didEdit()
    }

    /// 复制规则：内置规则复制为自定义规则，自定义规则也生成副本
    @discardableResult
    func duplicate(id: UUID) -> HighlightRule? {
        guard let rule = rules.first(where: { $0.id == id }) else { return nil }
        var copy = rule.duplicated()
        if rule.category != .minimal { copy.category = .custom }
        // 副本排在源规则之后，优先级下移一位避免同优先级歧义
        copy.priority = min(999, rule.priority + 1)
        if let index = rules.firstIndex(where: { $0.id == id }) {
            rules.insert(copy, at: index + 1)
        } else {
            rules.append(copy)
        }
        didEdit()
        return copy
    }

    /// 整体替换（导入规则集使用）
    func replaceAll(with newRules: [HighlightRule]) {
        rules = newRules
        activePresetID = nil
        didEdit()
    }

    /// 追加导入的规则：
    /// - 重新生成本地 id，绝不覆盖已有规则；
    /// - 内容完全相同的规则视为重复导入，跳过；
    /// - 返回（新增数，跳过数）。
    @discardableResult
    func appendImported(_ imported: [HighlightRule]) -> (added: Int, skipped: Int) {
        let base = rules.map(\.priority).max() ?? 0
        var signatures = Set(rules.map(Self.contentSignature))
        var added = 0
        var skipped = 0
        for var rule in imported {
            let signature = Self.contentSignature(rule)
            guard !signatures.contains(signature) else {
                skipped += 1
                continue
            }
            signatures.insert(signature)
            rule.id = UUID()
            rule.isBuiltIn = false
            rule.priority = min(999, base + added + 1)
            rules.append(rule)
            added += 1
        }
        if added > 0 { didEdit() }
        return (added, skipped)
    }

    /// 规则内容指纹（名称、表达式、匹配方式、范围与深浅样式）
    static func contentSignature(_ rule: HighlightRule) -> String {
        [rule.name, rule.pattern, rule.matchType.rawValue,
         "\(rule.caseSensitive)", "\(rule.wholeWord)",
         rule.targetScope.rawValue,
         rule.darkStyle.signature, rule.lightStyle.signature].joined(separator: "|")
    }

    /// 恢复推荐规则（同时保留用户方案列表）
    func restoreDefaults() {
        rules = HighlightRuleDefaults.terminalRules()
        didEdit(preset: nil)
    }

    // MARK: 方案

    @discardableResult
    func savePreset(named name: String) -> HighlightPreset {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let preset = HighlightPreset(name: clean.isEmpty ? "方案 \(presets.count + 1)" : clean,
                                     rules: rules)
        presets.append(preset)
        activePresetID = preset.id
        persistPresets()
        return preset
    }

    func applyPreset(id: UUID) {
        guard let preset = presets.first(where: { $0.id == id }) else { return }
        rules = preset.rules
        didEdit(preset: preset.id)
    }

    /// 用当前规则覆盖指定预设
    func overwritePreset(id: UUID) {
        guard let index = presets.firstIndex(where: { $0.id == id }) else { return }
        presets[index].rules = rules
        activePresetID = id
        persistPresets()
    }

    func deletePreset(id: UUID) {
        presets.removeAll { $0.id == id }
        if activePresetID == id { activePresetID = nil }
        persistPresets()
    }

    // MARK: 持久化

    private func didEdit(preset: UUID? = nil) {
        activePresetID = preset
        revision += 1
        if let data = try? JSONEncoder().encode(rules) {
            defaults.set(data, forKey: Key.rules)
        }
    }

    private func persistPresets() {
        if let data = try? JSONEncoder().encode(presets) {
            defaults.set(data, forKey: Key.presets)
        }
    }
}
