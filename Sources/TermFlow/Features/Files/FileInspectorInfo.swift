import Foundation

// MARK: - 文件属性检查器模型（TF-FMTS P8-C3；Phase 4 补全字段）
//
// 本地与远程共用一份展示模型；取不到的字段一律 nil，
// UI 显示「不可用」，绝不填假值。只读展示，不改权限（Chmod 仍走现有流程）。
//
// Phase 4 补充：访问时间、是否隐藏、是否符号链接、链接目标。
//  - 本地：来自 FileManager / URLResourceValues（destinationOfSymbolicLink 取链接目标）；
//  - 远程：隐藏按 `.` 前缀、链接目标从 SFTP longname 的 `name -> target` 解析，
//    服务端不提供时如实为 nil（SFTP v3 没有结构化 readlink，不伪造）。

struct FileInspectorInfo: Equatable, Sendable, Identifiable {
    /// 以完整路径作身份（同路径同文件）
    let id: String
    let name: String
    let isDirectory: Bool
    /// 人类可读大小；目录为 nil（目录大小无语义）
    let size: UInt64?
    let modified: Date?
    let created: Date?
    /// 访问时间（本地可读；远程 SFTP v3 不返回，为 nil）
    let accessed: Date?
    let path: String
    /// 所属主机展示（本机 / user@host）
    let host: String
    /// rwx 形式权限；不可用时 nil
    let permissions: String?
    /// 所属用户；不可用时 nil
    let owner: String?
    /// 所属用户组；不可用时 nil
    let group: String?
    /// 是否为隐藏条目（`.` 开头 / 本地 isHidden 标记）
    let isHidden: Bool
    /// 是否为符号链接
    let isSymlink: Bool
    /// 链接目标（可读取时）；否则 nil
    let linkTarget: String?

    /// Phase 4 新增字段带默认值：旧调用点（只填到 group）无需改动
    init(id: String,
         name: String,
         isDirectory: Bool,
         size: UInt64?,
         modified: Date?,
         created: Date?,
         accessed: Date? = nil,
         path: String,
         host: String,
         permissions: String?,
         owner: String?,
         group: String?,
         isHidden: Bool = false,
         isSymlink: Bool = false,
         linkTarget: String? = nil) {
        self.id = id
        self.name = name
        self.isDirectory = isDirectory
        self.size = size
        self.modified = modified
        self.created = created
        self.accessed = accessed
        self.path = path
        self.host = host
        self.permissions = permissions
        self.owner = owner
        self.group = group
        self.isHidden = isHidden
        self.isSymlink = isSymlink
        self.linkTarget = linkTarget
    }

    /// 类型描述：目录 / 语言 / 扩展名（与列表「类型」列同一口径）
    var kindLabel: String {
        FileGlyphSpec.resolve(name: name,
                              isDirectory: isDirectory,
                              isSymlink: isSymlink,
                              isHidden: isHidden).kindLabel
    }

    var sizeLabel: String? {
        guard let size, !isDirectory else { return nil }
        return FileSizeFormatter.string(size)
    }

    /// 本地文件 → 属性（attributesOfItem；读不到的项如实置 nil）
    static func local(url: URL, host: String = "本机") -> FileInspectorInfo? {
        let fm = FileManager.default
        guard let attrs = try? fm.attributesOfItem(atPath: url.path) else { return nil }
        let isDir = (attrs[.type] as? FileAttributeType) == .typeDirectory
        let size = (attrs[.size] as? NSNumber)?.uint64Value
        let posix = (attrs[.posixPermissions] as? NSNumber)?.uint32Value
        let symlinkTarget = try? fm.destinationOfSymbolicLink(atPath: url.path)
        let values = try? url.resourceValues(forKeys: [.contentAccessDateKey,
                                                       .isHiddenKey,
                                                       .isSymbolicLinkKey])
        return FileInspectorInfo(
            id: url.path,
            name: url.lastPathComponent,
            isDirectory: isDir,
            size: isDir ? nil : size,
            modified: attrs[.modificationDate] as? Date,
            created: attrs[.creationDate] as? Date,
            accessed: values?.contentAccessDate,
            path: url.path,
            host: host,
            permissions: posix.map { PermissionFormatter.rwx($0) },
            owner: attrs[.ownerAccountName] as? String,
            group: attrs[.groupOwnerAccountName] as? String,
            isHidden: values?.isHidden ?? FileGlyphSpec.isHiddenName(url.lastPathComponent),
            isSymlink: values?.isSymbolicLink ?? (symlinkTarget != nil),
            linkTarget: symlinkTarget
        )
    }

    /// 远程条目 → 属性（SFTP longname 不含结构化 owner/group，如实置 nil）
    static func remote(_ entry: RemoteEntry, host: String) -> FileInspectorInfo? {
        FileInspectorInfo(
            id: entry.absolutePath,
            name: entry.name,
            isDirectory: entry.isDirectory,
            size: entry.isDirectory ? nil : entry.size,
            modified: entry.modificationDate,
            created: nil,               // SFTP v3 无 ctime
            accessed: nil,              // SFTP v3 目录列举不返回 atime
            path: entry.absolutePath,
            host: host,
            permissions: entry.permissions.map { PermissionFormatter.rwx($0) },
            owner: nil,
            group: nil,
            isHidden: FileGlyphSpec.isHiddenName(entry.name),
            isSymlink: entry.isSymlink,
            linkTarget: entry.isSymlink ? SymlinkLongname.target(in: entry.longname) : nil
        )
    }
}

/// 从 `ls -l` 风格 longname 中取符号链接目标：`lrwxr-xr-x 1 u g 7 date name -> /target`
enum SymlinkLongname {
    static func target(in longname: String) -> String? {
        guard let range = longname.range(of: " -> ", options: .backwards) else { return nil }
        let target = longname[range.upperBound...].trimmingCharacters(in: .whitespaces)
        return target.isEmpty ? nil : target
    }
}

/// 权限位 → "rwxr-xr-x"（本地与远程共用，保证两端口径一致）
enum PermissionFormatter {
    static func rwx(_ permissions: UInt32) -> String {
        let perms: [(UInt32, String)] = [
            (0o400, "r"), (0o200, "w"), (0o100, "x"),
            (0o040, "r"), (0o020, "w"), (0o010, "x"),
            (0o004, "r"), (0o002, "w"), (0o001, "x"),
        ]
        return perms.reduce(into: "") { result, pair in
            result += (permissions & pair.0) != 0 ? pair.1 : "-"
        }
    }
}

// MARK: - 多选摘要（P8-C3 §5.3）

enum FileInspectorSummary {

    struct Summary: Equatable, Sendable {
        let count: Int
        let directoryCount: Int
        /// 已知大小的合计（部分条目大小未知时如实标注）
        let totalBytes: UInt64?
        let hasUnknownSize: Bool
    }

    static func summarize(infos: [FileInspectorInfo]) -> Summary? {
        guard !infos.isEmpty else { return nil }
        let directories = infos.filter(\.isDirectory).count
        let files = infos.filter { !$0.isDirectory }
        let known = files.compactMap(\.size)
        return Summary(
            count: infos.count,
            directoryCount: directories,
            totalBytes: known.isEmpty ? nil : known.reduce(0, +),
            hasUnknownSize: known.count < files.count
        )
    }
}
