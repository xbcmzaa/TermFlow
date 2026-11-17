import Foundation
import Combine

// MARK: - 系统预置命令状态存储（v0.31.0）
//
// command_preset_state 表只保存用户的启停与排序，不保存预置命令内容：
// - 预置内容（PresetCommand）由应用代码内置，升级时只更新代码；
// - 未出现在表中的预置 ID 默认启用（DEFAULT 语义），用户停用后落表，升级不恢复；
// - 绝不把系统预置命令写入 snippet 表，两套数据严格分离。

@MainActor
final class CommandPresetStateStore: ObservableObject {

    struct PresetState: Equatable, Sendable {
        var enabled: Bool
        var sortKey: Int64
    }

    @Published private(set) var states: [String: PresetState] = [:]

    private let db: SQLiteDatabase

    /// 全局共享实例（快捷栏与管理页共用，状态变化实时联动；本类为 MainActor 隔离，
    /// SwiftUI 视图均在主线程访问）
    static let shared = CommandPresetStateStore()

    init(database: SQLiteDatabase? = nil) {
        if let database {
            self.db = database
        } else if let shared = try? AppDatabase.shared() {
            self.db = shared
        } else if let memory = try? SQLiteDatabase(path: ":memory:") {
            self.db = memory
        } else {
            fatalError("SQLite 内存库无法初始化")
        }
        load()
    }

    /// 预置命令是否启用：无记录 = 默认启用
    func isEnabled(_ presetID: String) -> Bool {
        states[presetID]?.enabled ?? true
    }

    /// 被用户**停用**的预置 ID（裸业务 ID，不带 `preset:` 前缀）。
    ///
    /// 供统一命令中心以「停用集合」值快照传入 `PresetCommandAdapter`
    /// （预置默认启用，因此「停用集合」与 `isEnabled` 语义等价）。
    /// **只读投影，不写库、不改任何既有状态。**
    var disabledIDs: Set<String> {
        Set(states.compactMap { $0.value.enabled ? nil : $0.key })
    }

    func sortKey(_ presetID: String) -> Int64 {
        states[presetID]?.sortKey ?? 0
    }

    /// 启用/停用（立即落库；预置库升级不覆盖此状态）
    func setEnabled(_ presetID: String, _ enabled: Bool) {
        let existing = states[presetID]
        states[presetID] = PresetState(enabled: enabled,
                                       sortKey: existing?.sortKey ?? 0)
        try? db.run(
            """
            INSERT INTO command_preset_state (presetID, enabled, sortKey)
            VALUES (?, ?, ?)
            ON CONFLICT(presetID) DO UPDATE SET enabled = excluded.enabled
            """,
            [.text(presetID), .int(enabled ? 1 : 0), .int(existing?.sortKey ?? 0)]
        )
    }

    /// 调整排序（仅影响用户自定义排序视图；预置默认顺序仍以库内定义为准）
    func setSortKey(_ presetID: String, _ sortKey: Int64) {
        let existing = states[presetID]
        states[presetID] = PresetState(enabled: existing?.enabled ?? true,
                                       sortKey: sortKey)
        try? db.run(
            """
            INSERT INTO command_preset_state (presetID, enabled, sortKey)
            VALUES (?, ?, ?)
            ON CONFLICT(presetID) DO UPDATE SET sortKey = excluded.sortKey
            """,
            [.text(presetID), .int(existing?.enabled ?? true ? 1 : 0), .int(sortKey)]
        )
    }

    // MARK: 读取

    private func load() {
        let rows = (try? db.query(
            "SELECT presetID, enabled, sortKey FROM command_preset_state",
            map: { row -> (String, PresetState) in
                (row.text(0), PresetState(enabled: row.int(1) != 0, sortKey: row.int(2)))
            }
        )) ?? []
        states = Dictionary(rows, uniquingKeysWith: { $1 })
    }
}
