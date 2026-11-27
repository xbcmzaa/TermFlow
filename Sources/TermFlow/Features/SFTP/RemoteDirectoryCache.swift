import Foundation

// MARK: - 远端目录缓存（TF-SFTP-DIRECTORY-PREFETCH Phase 1）
//
// 设计约束（任务书 §三）：
//  - Key 必须同时包含 SFTP Session 身份与规范化远端路径，不同会话严格隔离；
//  - 复用既有 `RemoteEntry` 文件模型，不引入第二套目录数据结构；
//  - 内存缓存 + LRU + 可配置 TTL（默认 30 秒）+ 容量上限，不落 SQLite；
//  - 支持单目录失效与 Session 级清理；
//  - 缓存属于数据层，不绑定任何 SwiftUI View 生命周期。

/// 缓存键：会话实例身份 + 规范化后的远端绝对路径。
struct RemoteDirectoryKey: Hashable, Sendable {
    let sessionID: UUID
    let path: String
}

/// 一次缓存快照。`path` 为服务端 realpath 解析后的绝对路径（目录列举成功后写入）。
struct RemoteDirectorySnapshot: Sendable, Equatable {
    let path: String
    let entries: [RemoteEntry]
    let fetchedAt: Date
}

/// 缓存查询结果：命中且有效 / 命中但过期 / 未命中。
enum RemoteDirectoryLookup: Sendable {
    case miss
    case fresh(RemoteDirectorySnapshot)
    case stale(RemoteDirectorySnapshot)

    var snapshot: RemoteDirectorySnapshot? {
        switch self {
        case .miss: return nil
        case .fresh(let snapshot), .stale(let snapshot): return snapshot
        }
    }

    var isFresh: Bool {
        if case .fresh = self { return true }
        return false
    }
}

/// 目录读取结果写回缓存的凭证（TF-SFTP-PREFETCH-CONSISTENCY）。
///
/// 读取开始时由缓存签发；任何一次失效都会推进该会话的失效代号，
/// 使此前签发的凭证永久失效。这样「读取期间目录被修改」时，
/// 迟到的旧结果只能按其页面请求号决定是否更新 UI，**不能**再写回缓存。
struct RemoteDirectoryWriteToken: Sendable, Equatable {
    let sessionID: UUID
    let generation: UInt64
}

/// 目录列举结果（调度器与 SFTPSession 之间传递；Sendable，可跨隔离域）。
struct DirectoryListingResult: Sendable {
    /// 服务端解析后的绝对路径
    let resolvedPath: String
    let entries: [RemoteEntry]
    /// 写缓存凭证；由调度器在真正发起读取前签发
    let writeToken: RemoteDirectoryWriteToken?

    init(resolvedPath: String, entries: [RemoteEntry], writeToken: RemoteDirectoryWriteToken? = nil) {
        self.resolvedPath = resolvedPath
        self.entries = entries
        self.writeToken = writeToken
    }
}

/// 远端路径规范化：仅做无歧义的纯字符串处理，绝不猜测 `.`/`..` 的真实语义
/// （相对路径的解析必须交给服务端 realpath，否则会把不同的远端目录混成一个 Key）。
enum RemotePathCanonicalizer {

    static func canonical(_ raw: String) -> String {
        guard !raw.isEmpty else { return "/" }
        var path = raw
        // 折叠重复斜杠
        while path.contains("//") {
            path = path.replacingOccurrences(of: "//", with: "/")
        }
        // 去掉显式的当前目录段
        while path.contains("/./") {
            path = path.replacingOccurrences(of: "/./", with: "/")
        }
        if path.hasSuffix("/.") {
            path = String(path.dropLast(2))
        }
        // 去掉尾部斜杠（根路径除外）
        if path.count > 1, path.hasSuffix("/") {
            path.removeLast()
        }
        return path.isEmpty ? "/" : path
    }

    /// 父目录（根目录返回自身）
    static func parent(of path: String) -> String {
        let normalized = canonical(path)
        guard normalized != "/" else { return "/" }
        let parent = (normalized as NSString).deletingLastPathComponent
        return parent.isEmpty ? "/" : parent
    }

    /// 是否为绝对路径（相对路径不参与缓存：必须先由服务端解析）
    static func isAbsolute(_ path: String) -> Bool {
        path.hasPrefix("/")
    }
}

// MARK: - 缓存指标

/// 目录打开指标（P50/P95、命中率、网络请求数）。仅用于性能报告与测试，不参与业务逻辑。
struct DirectoryCacheMetrics: Sendable {
    var loads = 0
    var freshHits = 0
    var staleHits = 0
    var networkLoads = 0
    var failures = 0
    var stores = 0
    var evictions = 0
    /// 因失效代号过期而被拒绝回填的次数（读取期间目录被修改）
    var rejectedWrites = 0
    /// 每次「目录落到界面」的耗时（秒）
    var latencies: [TimeInterval] = []

    /// 命中率 = （有效命中 + 过期命中）/ 总打开次数。
    /// 过期命中也属于「用户不需要等待网络」的即时打开，因此计入命中。
    var hitRate: Double {
        guard loads > 0 else { return 0 }
        return Double(freshHits + staleHits) / Double(loads)
    }

    var p50: TimeInterval { percentile(0.5) }
    var p95: TimeInterval { percentile(0.95) }

    func percentile(_ q: Double) -> TimeInterval {
        guard !latencies.isEmpty else { return 0 }
        let sorted = latencies.sorted()
        let rank = max(1, Int((Double(sorted.count) * q).rounded(.up)))
        return sorted[min(sorted.count - 1, rank - 1)]
    }
}

// MARK: - 缓存本体

@MainActor
final class RemoteDirectoryCache {

    struct Configuration: Sendable, Equatable {
        /// 有效缓存存活时间；超过后仍会先展示，但会触发后台刷新
        var ttl: TimeInterval
        /// 最多缓存的目录数量（LRU 淘汰）
        var capacity: Int

        init(ttl: TimeInterval = 30, capacity: Int = 80) {
            self.ttl = ttl
            self.capacity = max(1, capacity)
        }
    }

    static let shared = RemoteDirectoryCache()

    private(set) var configuration: Configuration
    private let now: () -> Date

    private var storage: [RemoteDirectoryKey: RemoteDirectorySnapshot] = [:]
    /// 最近使用顺序：末尾最新，首位最旧
    private var recency: [RemoteDirectoryKey] = []
    /// 会话级失效代号：任何单目录/子树/Session 失效都会 +1。
    /// 采用会话级代号是保守且确定的做法：宁可丢弃同会话内其它目录的在途写入，
    /// 也绝不允许已失效的数据重新回填缓存。
    private var sessionGenerations: [UUID: UInt64] = [:]
    private var metrics = DirectoryCacheMetrics()

    init(configuration: Configuration = Configuration(), now: @escaping () -> Date = Date.init) {
        self.configuration = configuration
        self.now = now
    }

    // MARK: 查询

    /// 查询并计入 LRU 使用顺序（打开目录时使用）。
    func lookup(sessionID: UUID, path: String) -> RemoteDirectoryLookup {
        let result = state(sessionID: sessionID, path: path)
        if let snapshot = result.snapshot {
            touch(RemoteDirectoryKey(sessionID: sessionID, path: snapshot.path))
        }
        return result
    }

    /// 只读探测，不影响 LRU（调度器去重判断使用）。
    func state(sessionID: UUID, path: String) -> RemoteDirectoryLookup {
        let canonical = RemotePathCanonicalizer.canonical(path)
        guard RemotePathCanonicalizer.isAbsolute(canonical) else { return .miss }
        guard let snapshot = storage[RemoteDirectoryKey(sessionID: sessionID, path: canonical)] else {
            return .miss
        }
        let age = now().timeIntervalSince(snapshot.fetchedAt)
        return age <= configuration.ttl ? .fresh(snapshot) : .stale(snapshot)
    }

    // MARK: 写入

    /// 签发写缓存凭证：调度器在开始远端读取前调用。
    func writeToken(sessionID: UUID) -> RemoteDirectoryWriteToken {
        RemoteDirectoryWriteToken(sessionID: sessionID,
                                  generation: sessionGenerations[sessionID] ?? 0)
    }

    /// 当前失效代号（诊断/测试用）
    func generation(sessionID: UUID) -> UInt64 {
        sessionGenerations[sessionID] ?? 0
    }

    /// 写入快照。`path` 应优先使用服务端 realpath 的解析结果。
    ///
    /// - Parameter token: 读取开始前签发的凭证。凭证过期（期间发生过任何失效）时拒绝写入，
    ///   避免「读取期间文件被删除/重命名/上传」后旧列表重新回填缓存。
    /// - Returns: 是否真正写入。返回 false 表示结果已过期，仅允许按页面请求号更新 UI。
    @discardableResult
    func store(sessionID: UUID,
               path: String,
               entries: [RemoteEntry],
               fetchedAt: Date? = nil,
               token: RemoteDirectoryWriteToken? = nil) -> Bool {
        if let token {
            // 会话身份 + 失效代号双重校验：旧连接/旧请求的结果不得回填
            guard token.sessionID == sessionID,
                  token.generation == (sessionGenerations[sessionID] ?? 0) else {
                metrics.rejectedWrites += 1
                return false
            }
        }
        let canonical = RemotePathCanonicalizer.canonical(path)
        guard RemotePathCanonicalizer.isAbsolute(canonical) else { return false }
        let key = RemoteDirectoryKey(sessionID: sessionID, path: canonical)
        storage[key] = RemoteDirectorySnapshot(path: canonical,
                                               entries: entries,
                                               fetchedAt: fetchedAt ?? now())
        touch(key)
        metrics.stores += 1
        evictIfNeeded()
        return true
    }

    // MARK: 失效

    /// 单目录失效（父目录被修改后使用）
    func invalidate(sessionID: UUID, path: String) {
        let canonical = RemotePathCanonicalizer.canonical(path)
        let key = RemoteDirectoryKey(sessionID: sessionID, path: canonical)
        storage.removeValue(forKey: key)
        recency.removeAll { $0 == key }
        bumpGeneration(sessionID)
    }

    /// 失效某目录及其全部已缓存子目录（删除/重命名文件夹后使用）。
    /// 失效代号是会话级的，因此在途的子目录读取同样失去写入资格。
    func invalidateSubtree(sessionID: UUID, path: String) {
        let canonical = RemotePathCanonicalizer.canonical(path)
        let prefix = canonical.hasSuffix("/") ? canonical : canonical + "/"
        let removed = storage.keys.filter { key in
            guard key.sessionID == sessionID else { return false }
            return key.path == canonical || key.path.hasPrefix(prefix)
        }
        for key in removed {
            storage.removeValue(forKey: key)
            recency.removeAll { $0 == key }
        }
        bumpGeneration(sessionID)
    }

    /// Session 级清理（断线/切换服务器）。覆盖该会话全部在途请求。
    func invalidateSession(_ sessionID: UUID) {
        let removed = storage.keys.filter { $0.sessionID == sessionID }
        for key in removed {
            storage.removeValue(forKey: key)
        }
        recency.removeAll { $0.sessionID == sessionID }
        bumpGeneration(sessionID)
    }

    func removeAll() {
        let sessions = Set(storage.keys.map(\.sessionID)).union(sessionGenerations.keys)
        storage.removeAll()
        recency.removeAll()
        for session in sessions { bumpGeneration(session) }
    }

    // MARK: 指标

    func recordLoad(kind: DirectoryLoadKind, latency: TimeInterval) {
        metrics.latencies.append(latency)
        if metrics.latencies.count > 512 {
            metrics.latencies.removeFirst(metrics.latencies.count - 512)
        }
        switch kind {
        case .cacheHit:
            metrics.loads += 1
            metrics.freshHits += 1
        case .cacheStale:
            metrics.loads += 1
            metrics.staleHits += 1
        case .network:
            metrics.loads += 1
            metrics.networkLoads += 1
        case .staleRevalidated:
            // 后台刷新不增加「用户打开次数」，但要计入真实网络请求
            metrics.networkLoads += 1
        }
    }

    func recordFailure() {
        metrics.failures += 1
    }

    func metricsSnapshot() -> DirectoryCacheMetrics { metrics }

    func resetMetrics() {
        metrics = DirectoryCacheMetrics()
    }

    // MARK: 调试/测试可见性

    var count: Int { storage.count }

    /// 粗略内存占用估算：条目结构体开销 + 名称/长名/路径字节数。
    /// 不追求精确（Swift 对象头/字典开销不可见），用于报告量级与容量决策。
    var estimatedBytes: Int {
        var total = 0
        for snapshot in storage.values {
            total += 64   // 快照/键开销的量级估计
            for entry in snapshot.entries {
                total += 160
                total += entry.name.utf8.count
                total += entry.longname.utf8.count
                total += entry.absolutePath.utf8.count
            }
        }
        return total
    }

    // MARK: 内部

    private func bumpGeneration(_ sessionID: UUID) {
        sessionGenerations[sessionID, default: 0] &+= 1
    }

    private func touch(_ key: RemoteDirectoryKey) {
        recency.removeAll { $0 == key }
        recency.append(key)
    }

    private func evictIfNeeded() {
        while storage.count > configuration.capacity, let oldest = recency.first {
            recency.removeFirst()
            if storage.removeValue(forKey: oldest) != nil {
                metrics.evictions += 1
            }
        }
    }
}

/// 目录内容的来源（用于指标分类）
enum DirectoryLoadKind: Sendable {
    /// 有效缓存直接命中（无网络请求）
    case cacheHit
    /// 过期缓存先展示（随后后台刷新）
    case cacheStale
    /// 未命中，走正常网络加载
    case network
    /// 后台刷新完成
    case staleRevalidated
}

/// 单次「目录落到界面」的耗时记录（诊断/性能报告用，不参与业务逻辑）
struct DirectoryLoadTiming: Sendable {
    let path: String
    let kind: DirectoryLoadKind
    let seconds: TimeInterval
}


// MARK: - 会话清理入口

/// 断线 / 切换服务器 / 连接失败时统一清理该会话的目录缓存与预加载任务。
/// 放在数据层：View 生命周期变化不参与缓存清理（双栏/侧栏共享同一份缓存）。
@MainActor
enum DirectoryCacheCleanup {
    static func purge(sessionID: UUID) {
        DirectoryPrefetchScheduler.shared.cancelSession(sessionID)
        RemoteDirectoryCache.shared.invalidateSession(sessionID)
    }
}

