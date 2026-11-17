import Foundation

// MARK: - 快捷命令面板的轻量用户状态（v0.36.0）
//
// 收藏与最近使用只存"命令 ID + 时间戳"，不复制任何命令内容，不触碰 SQLite 既有 schema。
// ID 约定：preset:<PresetCommand.id> / snippet:<Snippet.uuid>
// 绝不记录参数值、密码、密钥或其他敏感内容——所以这里没有参数字段。
// 持久化使用 UserDefaults，与 CommandCompletionStore（补全管理状态）同一范式，
// 但 key 完全独立，互不干扰。

@MainActor
final class QuickCommandStateStore: ObservableObject {

    struct RecentEntry: Codable, Hashable, Sendable {
        let id: String
        let usedAt: TimeInterval
    }

    private struct Persisted: Codable {
        var favorites: [String] = []
        var recents: [RecentEntry] = []
    }

    static let shared = QuickCommandStateStore()

    @Published private(set) var favorites: Set<String> = []
    @Published private(set) var recents: [RecentEntry] = []

    private let defaults: UserDefaults
    private let storageKey = "termflow.quickcmd.state.v1"
    /// 最近使用上限；超出后丢最旧项
    private let maxRecentCount = 20

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        load()
    }

    // MARK: 查询

    func isFavorite(_ id: String) -> Bool { favorites.contains(id) }

    /// 最近使用 ID 队列（已按时间倒序，去重）
    func recentIDs() -> [String] { recents.map(\.id) }

    // MARK: 变更

    func toggleFavorite(_ id: String) {
        if favorites.contains(id) {
            favorites.remove(id)
        } else {
            favorites.insert(id)
        }
        save()
    }

    /// 选择命令后打点；同一 ID 再次使用会移到队首（不产生重复项）
    func recordUse(_ id: String) {
        let now = Date().timeIntervalSince1970
        recents.removeAll { $0.id == id }
        recents.insert(RecentEntry(id: id, usedAt: now), at: 0)
        if recents.count > maxRecentCount {
            recents = Array(recents.prefix(maxRecentCount))
        }
        save()
    }

    func clearRecents() {
        recents.removeAll()
        save()
    }

    // MARK: 持久化

    private func load() {
        guard let data = defaults.data(forKey: storageKey),
              let persisted = try? JSONDecoder().decode(Persisted.self, from: data) else { return }
        favorites = Set(persisted.favorites)
        recents = Array(persisted.recents.prefix(maxRecentCount))
    }

    private func save() {
        let persisted = Persisted(favorites: favorites.sorted(), recents: recents)
        guard let data = try? JSONEncoder().encode(persisted) else { return }
        defaults.set(data, forKey: storageKey)
    }
}
