import Foundation

// MARK: - 文件属性检查器模型（TF-FMTS P8-C3）
//
// 本地与远程共用一份展示模型；取不到的字段一律 nil，
// UI 显示「不可用」，绝不填假值。只读展示，不改权限（Chmod 仍走现有流程）。

struct FileInspectorInfo: Equatable, Sendable, Identifiable {
    /// 以完整路径作身份（同路径同文件）
    let id: String
    let name: String
    let isDirectory: Bool
    /// 人类可读大小；目录为 nil（目录大小无语义）
    let size: UInt64?
    let modified: Date?
    let created: Date?
    let path: String
    /// 所属主机展示（本机 / user@host）
    let host: String
    /// rwx 形式权限；不可用时 nil
    let permissions: String?
    /// 所属用户；不可用时 nil
    let owner: String?
    /// 所属用户组；不可用时 nil
    let group: String?

    /// 类型描述：目录 / 扩展名大写 / "文件"
    var kindLabel: String {
        if isDirectory { return "文件夹" }
        let ext = (name as NSString).pathExtension
        return ext.isEmpty ? "文件" : ext.uppercased()
    }

    var sizeLabel: String? {
        guard let size, !isDirectory else { return nil }
        return ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)
    }

    /// 本地文件 → 属性（attributesOfItem；读不到的项如实置 nil）
    static func local(url: URL, host: String = "本机") -> FileInspectorInfo? {
        let fm = FileManager.default
        guard let attrs = try? fm.attributesOfItem(atPath: url.path) else { return nil }
        let isDir = (attrs[.type] as? FileAttributeType) == .typeDirectory
        let size = (attrs[.size] as? NSNumber)?.uint64Value
        let posix = (attrs[.posixPermissions] as? NSNumber)?.uint32Value
        return FileInspectorInfo(
            id: url.path,
            name: url.lastPathComponent,
            isDirectory: isDir,
            size: isDir ? nil : size,
            modified: attrs[.modificationDate] as? Date,
            created: attrs[.creationDate] as? Date,
            path: url.path,
            host: host,
            permissions: posix.map { PermissionFormatter.rwx($0) },
            owner: attrs[.ownerAccountName] as? String,
            group: attrs[.groupOwnerAccountName] as? String
        )
    }

    /// 远程条目 → 属性（SFTP longname 不含 owner/group 结构化字段，如实置 nil）
    static func remote(_ entry: RemoteEntry, host: String) -> FileInspectorInfo? {
        FileInspectorInfo(
            id: entry.absolutePath,
            name: entry.name,
            isDirectory: entry.isDirectory,
            size: entry.isDirectory ? nil : entry.size,
            modified: entry.modificationDate,
            created: nil,               // SFTP v3 无 ctime
            path: entry.absolutePath,
            host: host,
            permissions: entry.permissions.map { PermissionFormatter.rwx($0) },
            owner: nil,
            group: nil
        )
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
