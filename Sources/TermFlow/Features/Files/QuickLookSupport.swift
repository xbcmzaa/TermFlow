import Foundation

// MARK: - 原生 Quick Look 预览域模型（TF-FMTS P8-E）
//
// 职责边界：
// - 本文件只做**纯数据与纯函数**（目标列表 / 缓存路径 / 清理策略），全部可离线单测；
//   面板控制（QLPreviewPanel）在 `QuickLookController`，下载执行在 SFTPSession 扩展。
// - 复用 macOS Quick Look，不自行实现任何格式解析。
// - 诚实原则：macOS 没有公开的「该类型能否预览」API，因此不按扩展名过滤文件
//   （Finder 同语义——未知类型由系统展示图标+属性回退页），只跳过目录。

/// 一个预览目标：本地真实 URL，或一个待下载缓存的远程条目
struct QuickLookTarget: Identifiable, Equatable, Sendable {

    enum Origin: Equatable, Sendable {
        /// 本地文件：直接用真实路径，不做任何复制
        case local(URL)
        /// 远程文件：下载进按连接隔离的缓存
        case remote(connectionID: UUID, entry: RemoteEntry)
    }

    let origin: Origin

    var id: String {
        switch origin {
        case .local(let url): return url.path
        case .remote(_, let entry): return entry.absolutePath
        }
    }

    var displayName: String {
        switch origin {
        case .local(let url): return url.lastPathComponent
        case .remote(_, let entry): return entry.name
        }
    }

    var isRemote: Bool {
        if case .remote = origin { return true }
        return false
    }
}

// MARK: - 预览目标列表（导航序列）

/// 由触发栏的**当前展示列表**构造预览序列：保持展示顺序，跳过目录。
enum QuickLookTargetList {

    /// 本地栏 → 目标序列（跳过目录）
    static func plan(from entries: [LocalEntry]) -> [QuickLookTarget] {
        entries.filter { !$0.isDirectory }.map { QuickLookTarget(origin: .local($0.url)) }
    }

    /// 远程栏 → 目标序列（跳过目录；连接身份用于缓存隔离）
    static func plan(from entries: [RemoteEntry], connectionID: UUID) -> [QuickLookTarget] {
        entries.filter { !$0.isDirectory }
            .map { QuickLookTarget(origin: .remote(connectionID: connectionID, entry: $0)) }
    }

    /// 初始预览目标：优先命中当前选中项（多选时取**选择顺序第一个文件**，
    /// 语义明确、不随机）；选中项不在列表（或为空选择）时从第一个文件开始。
    static func initialIndex(in targets: [QuickLookTarget], preferredID: String?) -> Int {
        guard !targets.isEmpty else { return 0 }
        if let preferredID, let hit = targets.firstIndex(where: { $0.id == preferredID }) {
            return hit
        }
        return 0
    }

    /// 方向键导航：越界回绕（Finder 同语义）；空列表原位不动。
    static func neighbor(of index: Int, delta: Int, count: Int) -> Int {
        guard count > 0 else { return index }
        return ((index + delta) % count + count) % count
    }
}

// MARK: - 预览缓存（远程文件）

/// 应用专属临时缓存：`TMP/TermFlowQuickLook/conn-<uuid>/<name>-<size>-<mtime>`。
///
/// 失效与隔离策略（保守）：
/// - 缓存键含**连接身份**（不同服务器同名文件绝不冲突）、远程路径、size、mtime——
///   这些来自最近一次目录列举，是 SFTP v3 可得的唯一变更标识；
/// - 任一标识变化 → 键变化 → 新文件，旧文件由过期清理回收；
/// - size 或 mtime 不可知（无法验证版本）→ **不复用缓存**，每次下载写唯一 UUID 文件；
/// - 关闭预览不删除（Quick Look 可能仍在读）；应用退出清全量；崩溃遗留由下次启动按龄清理。
enum QuickLookCache {

    /// 缓存根目录（应用专属临时目录，不进用户桌面/下载）
    static var root: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("TermFlowQuickLook", isDirectory: true)
    }

    /// 每个连接一个子目录（连接身份隔离）
    static func sessionDir(root: URL, connectionID: UUID) -> URL {
        root.appendingPathComponent("conn-\(connectionID.uuidString)", isDirectory: true)
    }

    /// 给定远端条目的**期望缓存路径**（键含版本标识）
    ///
    /// 关键约束：**必须保留扩展名**。Quick Look 靠文件后缀选择预览生成器，
    /// 后缀被版本键截断的缓存文件在系统眼里是「未知类型」，只能给出兜底占位页
    ///（真机表现为远程预览一直报「无法预览」）。版本键放在主干之后：`name-<size>-<mtime>.ext`。
    static func expectedFile(root: URL, connectionID: UUID, entry: RemoteEntry) -> URL {
        let dir = sessionDir(root: root, connectionID: connectionID)
        let name = sanitized(entry.name)
        let nsName = name as NSString
        let stem = nsName.deletingPathExtension
        let ext = nsName.pathExtension
        let suffix = ext.isEmpty ? "" : ".\(ext)"
        switch (entry.size, entry.modificationDate) {
        case let (size?, modified?):
            let stamp = Int(modified.timeIntervalSince1970)
            return dir.appendingPathComponent("\(stem)-\(size)-\(stamp)\(suffix)")
        default:
            // 版本标识缺失：无法验证是否过期 → 唯一文件，本次预览必定新鲜
            return dir.appendingPathComponent("\(stem)-\(UUID().uuidString)\(suffix)")
        }
    }

    /// 已有可复用缓存：键命中、文件存在、且**大小与远端一致**才算有效。
    ///
    /// 只判断「文件存在」会把上次中断留下的半截文件当成有效缓存，
    /// Quick Look 打开后只能报「文件损坏/无法预览」——这类残留必须识别为无效。
    static func reusableFile(root: URL, connectionID: UUID, entry: RemoteEntry) -> URL? {
        guard let size = entry.size, entry.modificationDate != nil else { return nil }
        let candidate = expectedFile(root: root, connectionID: connectionID, entry: entry)
        guard let values = try? candidate.resourceValues(forKeys: [.fileSizeKey]),
              let fileSize = values.fileSize, UInt64(fileSize) == size else {
            return nil
        }
        return candidate
    }

    /// 确保目录存在（幂等）
    static func ensureDir(root: URL, connectionID: UUID) throws -> URL {
        let dir = sessionDir(root: root, connectionID: connectionID)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// 启动清理：删除超过 `olderThan` 秒的缓存文件（崩溃遗留），返回删除数量
    @discardableResult
    static func cleanStale(root: URL, olderThan seconds: TimeInterval, now: Date = Date()) -> Int {
        let fm = FileManager.default
        guard let connDirs = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else {
            return 0
        }
        var removed = 0
        for dir in connDirs {
            guard let files = try? fm.contentsOfDirectory(
                at: dir, includingPropertiesForKeys: [.contentModificationDateKey]) else { continue }
            for file in files {
                let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?
                    .contentModificationDate ?? now
                if now.timeIntervalSince(modified) > seconds {
                    try? fm.removeItem(at: file)
                    removed += 1
                }
            }
        }
        return removed
    }

    /// 退出清理：整目录删除（只删本应用专属缓存根，不触碰其他任何路径）
    static func cleanAll(root: URL) {
        try? FileManager.default.removeItem(at: root)
    }

    /// 文件名安全化（防路径分隔符与隐藏字符）
    private static func sanitized(_ name: String) -> String {
        name.replacingOccurrences(of: "/", with: "_")
    }
}

// MARK: - 预览诊断日志

/// 预览链路的现场日志：`~/Library/Logs/TermFlow/quicklook.log`（追加写）。
///
/// 为什么需要：远程预览的失败原因藏在 SFTP 原始错误里（状态码、路径、阶段），
/// 界面提示只能给一行；真机排查时必须有完整现场可回看。日志只记预览相关事实，
/// 不记用户凭据、不记文件内容。
enum QuickLookDiagnostics {

    static var logURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/TermFlow", isDirectory: true)
            .appendingPathComponent("quicklook.log")
    }

    private static let lock = NSLock()

    /// 追加一行（时间戳 + 消息）；写日志失败一律忽略，绝不影响预览主流程
    static func log(_ message: String) {
        let stamp = ISO8601DateFormatter().string(from: Date())
        let line = "[\(stamp)] \(message)\n"
        guard let data = line.data(using: .utf8) else { return }
        lock.lock()
        defer { lock.unlock() }
        let url = logURL
        let fm = FileManager.default
        if !fm.fileExists(atPath: url.path) {
            try? fm.createDirectory(at: url.deletingLastPathComponent(),
                                    withIntermediateDirectories: true)
            fm.createFile(atPath: url.path, contents: nil)
        }
        guard let handle = try? FileHandle(forWritingTo: url) else { return }
        defer { try? handle.close() }
        try? handle.seekToEnd()
        try? handle.write(contentsOf: data)
    }

    /// 错误现场展开：类型 + NSError domain/code + 本地化描述 + 递归 underlying
    static func describe(_ error: Error) -> String {
        let ns = error as NSError
        var text = "\(type(of: error)) domain=\(ns.domain) code=\(ns.code) desc=\(error.localizedDescription)"
        if let underlying = ns.userInfo[NSUnderlyingErrorKey] as? Error {
            text += " | underlying[\(describe(underlying))]"
        }
        if !ns.userInfo.isEmpty {
            let extra = ns.userInfo.filter { $0.key != NSUnderlyingErrorKey }
                .map { "\($0.key)=\($0.value)" }
                .joined(separator: ", ")
            if !extra.isEmpty { text += " | userInfo{\(extra)}" }
        }
        return text
    }
}

