import Foundation
import Combine

// MARK: - 命令补全管理（v0.28.67）
//
// 用户对补全命令的真实管理状态（全部落 UserDefaults，即时影响候选）：
//   - 使用频次：终端里回车执行的首 token 计数（历史命令与内置命令统一排序）；
//   - 频次加成：临时抬高排序，不改真实使用记录；
//   - 置顶：候选中永远排第一；
//   - 加锁：保护记录不被「清空全部记录」清除，同时禁止删除；
//   - 删除：内置命令从候选/列表中隐藏（可恢复），历史命令隐藏，自定义命令直接移除；
//   - 自定义命令：命令文本 + 中文说明，与内置命令一起参与匹配与排序。
//
// 纯本地、零网络；数据变更即发布 revision，补全控制器据此刷新候选。

/// 补全排序权重（纯值类型，便于匹配层无状态使用）
struct CommandRanking: Sendable, Hashable {
    var pinned: Set<String> = []
    var weights: [String: Int] = [:]

    static let none = CommandRanking()

    func weight(for name: String) -> Int { weights[name] ?? 0 }
    func isPinned(_ name: String) -> Bool { pinned.contains(name) }
}

/// 用户自定义补全命令
struct CustomCompletionCommand: Codable, Identifiable, Hashable, Sendable {
    var id: UUID = UUID()
    /// 命令文本（可含参数，如 "systemctl restart nginx"）
    var command: String
    /// 中文说明（候选中展示，也参与搜索）
    var note: String
}

@MainActor
final class CommandCompletionStore: ObservableObject {

    static let shared = CommandCompletionStore()

    /// 单条命令的管理记录
    struct Entry: Codable, Hashable {
        var usage: Int = 0
        var boost: Int = 0
        var pinned: Bool = false
        var locked: Bool = false
        var hidden: Bool = false

        var weight: Int { usage + boost }
    }

    /// 命令提示页的行（内置命令 + 历史命令）
    struct PromptItem: Identifiable, Hashable {
        let name: String
        let summary: String
        let isHistory: Bool
        var id: String { name }
    }

    // MARK: - 持久化

    private enum Keys {
        static let entries = "terminal.suggest.manage.entries.v1"
        static let custom = "terminal.suggest.manage.custom.v1"
    }

    private let defaults: UserDefaults
    /// 内置知识库（进程内只解析一次）
    let builtins: [CommandSpec]
    private let builtinNames: Set<String>

    @Published private(set) var entries: [String: Entry]
    @Published private(set) var customCommands: [CustomCompletionCommand]
    /// 管理状态版本号：补全控制器把它纳入输入指纹，变更后立即重算候选
    @Published private(set) var revision: Int = 0

    private var cachedCatalog: [CommandSpec]?

    /// - Parameter builtins: 内置知识库快照。
    ///   `nil`（生产路径）→ 取 `ShellCandidateCatalog`（统一查询服务）；
    ///   显式传入仅用于测试隔离。
    ///
    ///   B3-B 之前这里是默认参数 `CommandSpecRepository.loadBuiltins()` ——
    ///   即「补全候选数据绕过统一命令中心」的那条路径。现在生产路径**不再直接读 JSON**。
    init(defaults: UserDefaults = .standard,
         builtins: [CommandSpec]? = nil) {
        self.defaults = defaults
        let loaded = builtins ?? ShellCandidateCatalog.shared.specs()
        self.builtins = loaded
        self.builtinNames = Set(loaded.map(\.name))

        if let data = defaults.data(forKey: Keys.entries),
           let decoded = try? JSONDecoder().decode([String: Entry].self, from: data) {
            entries = decoded
        } else {
            entries = [:]
        }
        if let data = defaults.data(forKey: Keys.custom),
           let decoded = try? JSONDecoder().decode([CustomCompletionCommand].self, from: data) {
            customCommands = decoded
        } else {
            customCommands = []
        }
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(entries) {
            defaults.set(data, forKey: Keys.entries)
        }
        if let data = try? JSONEncoder().encode(customCommands) {
            defaults.set(data, forKey: Keys.custom)
        }
    }

    private func mutate(_ body: () -> Void) {
        body()
        cachedCatalog = nil
        revision += 1
        persist()
    }

    // MARK: - 查询

    func entry(for name: String) -> Entry { entries[name] ?? Entry() }

    /// 补全实际使用的命令库：内置（未隐藏）+ 自定义 + 历史（执行过且未隐藏）
    /// v0.32.0：组装时标注 origin（builtin/custom/history）——候选生成层
    /// 据此映射 SuggestionCandidate.source（§2.5 来源标注）
    var catalog: [CommandSpec] {
        if let cachedCatalog { return cachedCatalog }

        var result: [CommandSpec] = []
        var names = Set<String>()

        for var spec in builtins where !entry(for: spec.name).hidden {
            spec.origin = .builtin
            result.append(spec)
            names.insert(spec.name)
        }

        for custom in customCommands {
            let name = custom.command.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, names.insert(name).inserted else { continue }
            result.append(CommandSpec(
                name: name,
                summary: custom.note.isEmpty ? "自定义命令" : custom.note,
                summaryEN: "",
                category: .basic,
                keywords: custom.note.isEmpty ? [] : [custom.note],
                origin: .custom
            ))
        }

        // 历史命令：用户真实执行过、且既非内置也非自定义的 token
        for (name, record) in entries.sorted(by: { $0.key < $1.key })
        where record.usage > 0 && !record.hidden && !names.contains(name) {
            result.append(CommandSpec(
                name: name,
                summary: "历史命令 · \(record.usage) 次",
                summaryEN: "",
                category: .basic,
                origin: .history
            ))
        }

        cachedCatalog = result
        return result
    }

    /// 匹配层排序权重（置顶 + 使用频次 + 加成）
    var ranking: CommandRanking {
        var ranking = CommandRanking()
        for (name, record) in entries {
            if record.pinned { ranking.pinned.insert(name) }
            let weight = record.usage + record.boost
            if weight > 0 { ranking.weights[name] = weight }
        }
        return ranking
    }

    /// 命令提示页行（含已删除项，供恢复）
    func promptItems(matching query: String) -> [PromptItem] {
        let keyword = query.trimmingCharacters(in: .whitespaces)
        var items: [PromptItem] = []

        for spec in builtins {
            items.append(PromptItem(name: spec.name, summary: spec.summary, isHistory: false))
        }
        for (name, record) in entries
        where record.usage > 0 && !builtinNames.contains(name)
            && !customCommands.contains(where: { $0.command == name }) {
            items.append(PromptItem(name: name, summary: "历史命令", isHistory: true))
        }

        if !keyword.isEmpty {
            items = items.filter {
                $0.name.localizedStandardContains(keyword)
                    || $0.summary.localizedStandardContains(keyword)
            }
        }

        return items.sorted { lhs, rhs in
            let l = entry(for: lhs.name)
            let r = entry(for: rhs.name)
            if l.hidden != r.hidden { return !l.hidden }
            if l.pinned != r.pinned { return l.pinned }
            if l.weight != r.weight { return l.weight > r.weight }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
    }

    var visiblePromptCount: Int {
        let builtinVisible = builtins.filter { !entry(for: $0.name).hidden }.count
        let customNames = Set(customCommands.map(\.command))
        let historyVisible = entries.filter {
            $0.value.usage > 0 && !$0.value.hidden
                && !builtinNames.contains($0.key)
                && !customNames.contains($0.key)
        }.count
        return builtinVisible + historyVisible
    }

    var customRows: [CustomCompletionCommand] {
        customCommands.sorted { lhs, rhs in
            let l = entry(for: lhs.command)
            let r = entry(for: rhs.command)
            if l.pinned != r.pinned { return l.pinned }
            if l.weight != r.weight { return l.weight > r.weight }
            return lhs.command.localizedStandardCompare(rhs.command) == .orderedAscending
        }
    }

    // MARK: - 使用频次

    /// 记录一次真实执行（终端回车）。忽略标志符/路径/变量等非命令 token。
    func recordUsage(_ rawName: String) {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= 64,
              !name.hasPrefix("-"), !name.hasPrefix("$"), !name.hasPrefix("#"),
              !name.contains("/"), !name.contains("="),
              !name.contains(where: \.isWhitespace) else { return }

        var record = entry(for: name)
        // 防止极端情况下的整数溢出（UserDefaults 里被手工写入异常值）
        if record.usage < Int.max - 1 { record.usage += 1 }
        mutate { entries[name] = record }
    }

    func setBoost(_ name: String, to value: Int) {
        var record = entry(for: name)
        let clamped = min(max(value, 0), 99)
        guard record.boost != clamped else { return }
        record.boost = clamped
        mutate { entries[name] = record }
    }

    func adjustBoost(_ name: String, delta: Int) {
        setBoost(name, to: entry(for: name).boost + delta)
    }

    func togglePinned(_ name: String) {
        var record = entry(for: name)
        record.pinned.toggle()
        mutate { entries[name] = record }
    }

    func toggleLocked(_ name: String) {
        var record = entry(for: name)
        record.locked.toggle()
        mutate { entries[name] = record }
    }

    /// 删除（内置/历史 = 隐藏，可恢复）
    func hide(_ name: String) {
        var record = entry(for: name)
        guard !record.locked else { return }
        record.hidden = true
        record.pinned = false
        mutate { entries[name] = record }
    }

    func restore(_ name: String) {
        var record = entry(for: name)
        record.hidden = false
        mutate { entries[name] = record }
    }

    /// 清空全部使用记录与加成；加锁条目保留记录
    func clearRecords() {
        var changed = false
        for (name, var record) in entries where !record.locked {
            if record.usage != 0 || record.boost != 0 { changed = true }
            record.usage = 0
            record.boost = 0
            entries[name] = record
        }
        guard changed else { return }
        mutate {}
    }

    var hasClearableRecords: Bool {
        entries.values.contains { !$0.locked && ($0.usage > 0 || $0.boost > 0) }
    }

    // MARK: - 自定义命令

    enum CustomValidationError: LocalizedError {
        case emptyCommand
        case duplicate
        case invalidCommand

        var errorDescription: String? {
            switch self {
            case .emptyCommand: return "命令不能为空"
            case .duplicate: return "已存在同名命令"
            case .invalidCommand: return "命令不能以 - 开头或包含换行"
            }
        }
    }

    /// 新增/更新自定义命令（id 已存在则更新）
    func upsertCustom(_ item: CustomCompletionCommand) throws {
        let command = item.command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !command.isEmpty else { throw CustomValidationError.emptyCommand }
        guard !command.hasPrefix("-"), !command.contains("\n") else {
            throw CustomValidationError.invalidCommand
        }
        let duplicate = customCommands.contains {
            $0.id != item.id && $0.command.caseInsensitiveCompare(command) == .orderedSame
        } || builtinNames.contains(command)
        guard !duplicate else { throw CustomValidationError.duplicate }

        var normalized = item
        normalized.command = command
        normalized.note = item.note.trimmingCharacters(in: .whitespacesAndNewlines)

        mutate {
            if let index = customCommands.firstIndex(where: { $0.id == item.id }) {
                customCommands[index] = normalized
            } else {
                customCommands.append(normalized)
            }
        }
    }

    func deleteCustom(id: UUID) {
        guard let index = customCommands.firstIndex(where: { $0.id == id }) else { return }
        let name = customCommands[index].command
        mutate {
            customCommands.remove(at: index)
            entries.removeValue(forKey: name)
        }
    }

    // MARK: - 测试支持

    /// 仅用于测试：注入内置知识库并清空持久化状态
    static func makeForTesting(builtins: [CommandSpec],
                               defaults: UserDefaults) -> CommandCompletionStore {
        defaults.removeObject(forKey: Keys.entries)
        defaults.removeObject(forKey: Keys.custom)
        return CommandCompletionStore(defaults: defaults, builtins: builtins)
    }
}
