import Foundation

/// 本地驱动器映射（RDPDR）的路径/共享名规则（TF-NETCATTY-01 / TF-RDP-RDPDR-02）。
///
/// 只接受用户显式选择的目录：默认不共享；不共享主目录或整个磁盘。
/// 共享名会出现在 Windows 资源管理器中，需清洗 `\ / : * ? " < > | 空格` 与控制字符
/// （drive 插件会把空格替换为 `_`，这里提前替换避免配置名与 Windows 显示不一致）。
enum RDPDriveMapping {
    static let shareNamePrefix = "TermFlow-"
    static let shareNameMaxLength = 32
    /// 与 C shim `TFRDP_MAX_DRIVES` 一致；超出的项不进入会话。
    static let maxShares = 16

    /// 目录可用性（配置 UI 展示「授权」状态；不是运行时映射状态）。
    enum Availability: String, Equatable, Sendable {
        case available
        case missing
        case notDirectory
        case unreadable

        var title: String {
            switch self {
            case .available: return "可访问"
            case .missing: return "路径不存在"
            case .notDirectory: return "不是目录"
            case .unreadable: return "无读取权限"
            }
        }
    }

    static func availability(forPath raw: String) -> Availability {
        let path = (raw.trimmingCharacters(in: .whitespacesAndNewlines) as NSString)
            .expandingTildeInPath
        guard !path.isEmpty else { return .missing }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) else {
            return .missing
        }
        guard isDirectory.boolValue else { return .notDirectory }
        guard FileManager.default.isReadableFile(atPath: path) else { return .unreadable }
        return .available
    }

    /// 规范化用户选择的目录路径；无效/不是目录返回 nil。
    /// 不做符号链接解析（保留用户选择的那一层路径语义），仅展开 `~` 并标准化。
    static func normalizedDirectoryPath(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let expanded = (trimmed as NSString).expandingTildeInPath
        let standardized = (expanded as NSString).standardizingPath
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: standardized, isDirectory: &isDirectory),
              isDirectory.boolValue else { return nil }
        return standardized
    }

    /// 由目录名派生 Windows 可见共享名（`TermFlow-<目录名>`，长度受限）。
    static func shareName(forPath path: String) -> String {
        let last = (path as NSString).lastPathComponent
        let base = (last.isEmpty || last == "/") ? "Drive" : last
        var sanitized = String(base.unicodeScalars.map { scalar -> Character in
            if scalar.value < 0x20 { return "-" }
            switch scalar {
            case "\\", "/", ":", "*", "?", "\"", "<", ">", "|", " ":
                return "-"
            default:
                return Character(String(scalar))
            }
        })
        .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(
            CharacterSet(charactersIn: ".")))

        if sanitized.isEmpty || sanitized == "/" {
            sanitized = "Drive"
        }
        if sanitized.hasPrefix(shareNamePrefix) {
            return String(sanitized.prefix(shareNameMaxLength))
        }
        let available = max(1, shareNameMaxLength - shareNamePrefix.count)
        return shareNamePrefix + String(sanitized.prefix(available))
    }

    /// 清洗用户自定义共享名（Windows 可见）；空则按目录名派生。
    static func sanitizedShareName(_ raw: String, fallbackPath: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return shareName(forPath: fallbackPath) }
        let cleaned = String(trimmed.unicodeScalars.map { scalar -> Character in
            if scalar.value < 0x20 { return "-" }
            switch scalar {
            case "\\", "/", ":", "*", "?", "\"", "<", ">", "|", " ":
                return "-"
            default:
                return Character(String(scalar))
            }
        }).trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(
            CharacterSet(charactersIn: ".")))
        return String((cleaned.isEmpty ? "Drive" : cleaned).prefix(shareNameMaxLength))
    }

    /// 会话内唯一共享名（大小写不敏感；重名追加 -2/-3…）。
    static func uniqueShareName(_ base: String, used: inout Set<String>) -> String {
        var candidate = base
        var index = 2
        while used.contains(candidate.lowercased()) {
            let suffix = "-\(index)"
            candidate = String(base.prefix(max(1, shareNameMaxLength - suffix.count))) + suffix
            index += 1
        }
        used.insert(candidate.lowercased())
        return candidate
    }

    /// 解析为**会话内有效共享**：稳定 shareID + 唯一共享名 + 规范化路径（最多 16）。
    ///
    /// - 空数组时回退旧单目录字段（迁移，不改变旧配置的语义）；
    /// - 空路径项丢弃（配置不残留空授权）；
    /// - 路径存在则规范化，不存在则保留原值交给引擎如实报 FAILED（不静默变「未配置」）；
    /// - 共享名大小写不敏感去重；不修改入参（会话间隔离，值语义）。
    static func resolveShares(_ shares: [RDPDriveShare], legacyPath: String?,
                              legacyReadOnly: Bool = false) -> [RDPDriveShare] {
        var source = shares
        if source.isEmpty {
            let legacy = legacyPath?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !legacy.isEmpty {
                source = [RDPDriveShare(shareName: "", path: legacy, readOnly: legacyReadOnly)]
            }
        }
        var result: [RDPDriveShare] = []
        var used: Set<String> = []
        for share in source {
            guard result.count < maxShares else { break }
            let rawPath = share.path.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !rawPath.isEmpty else { continue }
            let path = normalizedDirectoryPath(rawPath) ?? rawPath
            let base = sanitizedShareName(share.shareName, fallbackPath: path)
            let name = uniqueShareName(base, used: &used)
            result.append(RDPDriveShare(id: share.id, shareName: name, path: path,
                                        readOnly: share.readOnly))
        }
        return result
    }

    /// 保存前规范化：去空路径、清洗并去重共享名、保留 shareID 与路径原值。
    ///
    /// 只清理「空授权」，不因外接盘暂时未挂载而删除用户配置；不可用路径在编辑器中
    /// 标记并允许手动移除。共享名去重后写回配置，保证持久化数据本身唯一。
    static func normalizedSharesForPersistence(_ shares: [RDPDriveShare]) -> [RDPDriveShare] {
        var result: [RDPDriveShare] = []
        var used: Set<String> = []
        for share in shares {
            guard result.count < maxShares else { break }
            let path = share.path.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !path.isEmpty else { continue }
            let base = sanitizedShareName(share.shareName, fallbackPath: path)
            let name = uniqueShareName(base, used: &used)
            result.append(RDPDriveShare(id: share.id, shareName: name, path: path,
                                        readOnly: share.readOnly))
        }
        return result
    }
}
