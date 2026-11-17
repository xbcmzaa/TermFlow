import Foundation

/// v0.28.90：工程由 XTerm 更名为 TermFlow——运行时标识同步改名，并保证老用户数据/设置不丢。
///
/// 需要搬迁的三处：
/// - 数据目录 `~/Library/Application Support/XTerm` → `.../TermFlow`
///   （目标目录可能已存在 master.key/rdp，不能整目录改名，逐项搬运）
/// - 数据库文件 `xterm.sqlite` → `termflow.sqlite`（含 -wal/-shm 旁路文件）
/// - UserDefaults 域 `com.xterm.mac` → `com.termflow.mac`（终端外观、AI 凭据库、布局等全部设置）
///
/// 钥匙串旧条目由 `KeychainStore.legacyService` 兜底读取，不在此处处理。
enum LegacyRenameMigration {

    static let legacySupportDirName = "XTerm"
    static let legacyDatabaseName = "xterm.sqlite"
    static let legacyDefaultsDomain = "com.xterm.mac"
    private static let defaultsMarkerKey = "termflow.migrated.legacy-xterm-defaults"

    /// 进程启动最早调用（任何 UserDefaults 读取之前）：把旧域设置搬到当前域。
    /// 已存在同名键时以当前域为准，旧值只补齐缺项。
    @discardableResult
    static func migrateUserDefaultsIfNeeded() -> Bool {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: defaultsMarkerKey) else { return false }
        if let legacy = UserDefaults(suiteName: legacyDefaultsDomain) {
            for (key, value) in legacy.dictionaryRepresentation() where defaults.object(forKey: key) == nil {
                defaults.set(value, forKey: key)
            }
        }
        defaults.set(true, forKey: defaultsMarkerKey)
        return true
    }

    /// 数据目录合并：目标目录已存在时逐项搬运，同名文件以 TermFlow 现有内容为准；
    /// 搬不走的旧文件留在原地，绝不删除用户数据。
    static func migrateSupportDirectoryIfNeeded(base: URL, target: URL) {
        let fm = FileManager.default
        let legacy = base.appendingPathComponent(legacySupportDirName, isDirectory: true)
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: legacy.path, isDirectory: &isDirectory),
              isDirectory.boolValue else { return }
        try? fm.createDirectory(at: target, withIntermediateDirectories: true)
        let items = (try? fm.contentsOfDirectory(at: legacy, includingPropertiesForKeys: nil)) ?? []
        for item in items {
            let destination = target.appendingPathComponent(item.lastPathComponent)
            guard !fm.fileExists(atPath: destination.path) else { continue }
            try? fm.moveItem(at: item, to: destination)
        }
    }

    /// 数据库文件改名（SQLite 的 -wal/-shm 必须与主库同名，一并搬走）
    static func migrateDatabaseFileIfNeeded(in directory: URL) {
        let fm = FileManager.default
        let newPath = directory.appendingPathComponent("termflow.sqlite").path
        let oldPath = directory.appendingPathComponent(legacyDatabaseName).path
        guard !fm.fileExists(atPath: newPath), fm.fileExists(atPath: oldPath) else { return }
        for suffix in ["", "-wal", "-shm"] {
            guard fm.fileExists(atPath: oldPath + suffix) else { continue }
            try? fm.moveItem(atPath: oldPath + suffix, toPath: newPath + suffix)
        }
    }
}
