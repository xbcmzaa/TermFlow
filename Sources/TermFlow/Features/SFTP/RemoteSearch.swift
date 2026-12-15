import Foundation

// MARK: - 远端递归搜索（TF-SFTP-REDESIGN-01 Phase 2 §3.4）
//
// 与列表内的「筛选」严格区分：
//  - 筛选：只过滤当前已加载的目录项，零网络请求，输入即时生效；
//  - 搜索：真正向远端逐层列举并匹配，明确标注扫描了多少目录、是否被上限截断。
//
// 约束：
//  - 广度优先 + 深度/目录数/结果数三重上限，绝不递归整棵远端文件系统；
//  - 只通过传入的 `SFTPSession` 读取，不持有全局状态，不跨会话复用结果；
//  - 可取消（每一步检查），取消后返回已收集结果并标记 cancelled；
//  - 单个子目录读取失败不中断整体搜索，只累计失败数。

/// 搜索上限（全部有默认值，调用方可以不传）
struct RemoteSearchLimits: Sendable, Equatable {
    var maxDepth = 3
    var maxDirectories = 240
    var maxResults = 400
    /// 每层单目录最多读取的条目数（防止超大目录拖慢搜索）
    var maxEntriesPerDirectory = 4000

    static let `default` = RemoteSearchLimits()
}

/// 搜索进度（供 UI 展示真实扫描量，不伪造百分比）
struct RemoteSearchProgress: Sendable, Equatable {
    var scannedDirectories = 0
    var matched = 0
}

/// 搜索结果
struct RemoteSearchOutcome: Sendable {
    let keyword: String
    let root: String
    let entries: [RemoteEntry]
    /// 是否因上限提前结束
    let truncated: Bool
    /// 被取消
    let cancelled: Bool
    let scannedDirectories: Int
    let failures: Int

    /// 面向用户的摘要：明确说明「这是远端递归搜索结果」与是否完整
    var summary: String {
        var parts: [String] = []
        parts.append("远端搜索「\(keyword)」：\(entries.count) 项")
        parts.append("扫描 \(scannedDirectories) 个目录")
        if truncated { parts.append("已达上限，结果可能不完整") }
        if cancelled { parts.append("已取消") }
        if failures > 0 { parts.append("\(failures) 个目录读取失败") }
        return parts.joined(separator: " · ")
    }
}

enum RemoteSearchService {

    /// 在 `root` 下递归查找名称包含 `keyword` 的条目（不区分大小写）
    static func search(session: SFTPSession,
                       root: String,
                       keyword: String,
                       limits: RemoteSearchLimits = .default,
                       onProgress: (@Sendable (RemoteSearchProgress) -> Void)? = nil,
                       isCancelled: @escaping @Sendable () -> Bool = { false }) async -> RemoteSearchOutcome {
        let trimmed = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return RemoteSearchOutcome(keyword: trimmed, root: root, entries: [],
                                       truncated: false, cancelled: false,
                                       scannedDirectories: 0, failures: 0)
        }
        let needle = trimmed.lowercased()

        var queue: [(path: String, depth: Int)] = [(root, 0)]
        var visited: Set<String> = [root]
        var results: [RemoteEntry] = []
        var scanned = 0
        var failures = 0
        var truncated = false
        var cancelled = false

        while !queue.isEmpty {
            if isCancelled() { cancelled = true; break }
            if scanned >= limits.maxDirectories { truncated = true; break }
            if results.count >= limits.maxResults { truncated = true; break }

            let current = queue.removeFirst()
            scanned += 1
            onProgress?(RemoteSearchProgress(scannedDirectories: scanned, matched: results.count))

            let listing: DirectoryListingResult
            do {
                listing = try await session.directoryListing(path: current.path)
            } catch {
                failures += 1
                continue
            }

            for entry in listing.entries.prefix(limits.maxEntriesPerDirectory) {
                if entry.name.lowercased().contains(needle) {
                    results.append(entry)
                    if results.count >= limits.maxResults { break }
                }
                guard entry.isDirectory, !entry.isSymlink, current.depth + 1 <= limits.maxDepth else { continue }
                guard visited.insert(entry.absolutePath).inserted else { continue }
                queue.append((entry.absolutePath, current.depth + 1))
            }
        }

        return RemoteSearchOutcome(keyword: trimmed,
                                   root: root,
                                   entries: results,
                                   truncated: truncated,
                                   cancelled: cancelled,
                                   scannedDirectories: scanned,
                                   failures: failures)
    }
}
