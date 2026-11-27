import Foundation

// MARK: - 目录预加载调度器（TF-SFTP-DIRECTORY-PREFETCH Phase 2）
//
// 职责：
//  - 统一发起「列目录」网络请求，按 (Session, 路径) 合并并发请求；
//  - 预加载并发上限（默认 3，可配置 2~4），用户主动打开不受预加载配额限制；
//  - 优先级：用户主动打开 > 可见区域预加载 > 悬停/键盘意图预加载；
//  - 悬停意图防抖，鼠标快速掠过大量文件夹不会产生请求风暴；
//  - 支持取消单个预加载、取消整个 Session 的预加载（断线/切服务器）；
//  - 成功结果写入统一目录缓存；失败只记录指标，绝不影响手动打开目录。

/// 调度器依赖的最小数据源协议。`SFTPSession` 实现；测试用假实现验证调度语义。
@MainActor
protocol DirectoryListingSource: AnyObject {
    var directorySourceID: UUID { get }
    var isDirectorySourceConnected: Bool { get }
    /// 是否允许后台预加载（例如有正在进行的上传/下载时应让路给用户操作）
    var allowsDirectoryPrefetch: Bool { get }
    func directoryListing(path: String) async throws -> DirectoryListingResult
}

extension DirectoryListingSource {
    var allowsDirectoryPrefetch: Bool { true }
}

/// 预加载指标（用于性能报告与测试断言）
struct DirectoryPrefetchMetrics: Sendable {
    /// 用户主动请求次数
    var userRequests = 0
    /// 因同键在途而合并的次数
    var coalescedRequests = 0
    /// 进入预加载队列次数
    var prefetchEnqueued = 0
    /// 实际开始的预加载次数
    var prefetchStarted = 0
    /// 成功完成的预加载次数
    var prefetchCompleted = 0
    /// 失败的预加载次数
    var prefetchFailed = 0
    /// 结果因目录失效而拒绝回填缓存的次数
    var prefetchStaleDropped = 0
    /// 被取消（队列/在途/防抖）的次数
    var cancelled = 0
    /// 悬停意图被防抖合并的次数
    var intentCoalesced = 0
    /// 同时运行的预加载峰值（不得超过配置上限）
    var peakConcurrent = 0
}

@MainActor
final class DirectoryPrefetchScheduler {

    enum Priority: Int, Comparable, Sendable {
        /// 悬停/键盘选中：用户意图但尚未确认
        case intent = 0
        /// 当前目录可见区域的子文件夹
        case visible = 1
        /// 用户主动打开
        case user = 2

        static func < (lhs: Priority, rhs: Priority) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    struct Configuration: Sendable {
        /// 同时运行的预加载上限（任务书要求 2~4）
        var maxConcurrentPrefetch: Int
        /// 悬停/键盘意图防抖时长
        var intentDebounce: Duration

        init(maxConcurrentPrefetch: Int = 3, intentDebounce: Duration = .milliseconds(250)) {
            self.maxConcurrentPrefetch = max(1, maxConcurrentPrefetch)
            self.intentDebounce = intentDebounce
        }
    }

    static let shared = DirectoryPrefetchScheduler()

    let cache: RemoteDirectoryCache
    private(set) var configuration: Configuration

    private struct Pending {
        let key: RemoteDirectoryKey
        let source: DirectoryListingSource
        let path: String
        var priority: Priority
        let order: Int
    }

    private var queue: [Pending] = []
    private var inFlight: [RemoteDirectoryKey: Task<DirectoryListingResult, Error>] = [:]
    private var inFlightToken: [RemoteDirectoryKey: UUID] = [:]
    private var inFlightPriority: [RemoteDirectoryKey: Priority] = [:]
    /// 正在占用预加载配额的任务（key → 任务令牌，防止旧任务的收尾误清新任务）
    private var runningPrefetch: [RemoteDirectoryKey: UUID] = [:]
    private var debounceTasks: [RemoteDirectoryKey: Task<Void, Never>] = [:]
    private var sequence = 0
    /// 已取消但底层 SFTP 请求可能仍在运行的令牌：结果只丢弃，不再写缓存
    private var cancelledRequests: Set<UUID> = []
    /// 底层请求生命周期跟踪（含已取消的孤儿请求），避免失去资源管理
    private var liveTasks: [UUID: Task<DirectoryListingResult, Error>] = [:]
    private var metrics = DirectoryPrefetchMetrics()

    init(cache: RemoteDirectoryCache = .shared,
         configuration: Configuration = Configuration()) {
        self.cache = cache
        self.configuration = configuration
    }

    // MARK: 配置

    func updateConfiguration(_ configuration: Configuration) {
        self.configuration = configuration
        pump()
    }

    // MARK: 用户主动请求（SFTPSession.list 使用）

    /// 用户主动打开/刷新目录。**不受预加载并发上限约束**，并会与同键在途预加载合并。
    func fetch(_ source: DirectoryListingSource, path: String, priority: Priority = .user) async throws -> DirectoryListingResult {
        let key = Self.key(for: source, path: path)
        metrics.userRequests += 1

        if let task = inFlight[key] {
            metrics.coalescedRequests += 1
            // 用户点击把该路径提升为用户级：之后缓存失效不得取消这次请求
            if let current = inFlightPriority[key], priority > current {
                inFlightPriority[key] = priority
            }
            return try await task.value
        }

        let token = UUID()
        let task = makeTask(source: source, path: path)
        inFlight[key] = task
        inFlightToken[key] = token
        inFlightPriority[key] = priority
        track(task, key: key, token: token, priority: priority)
        return try await task.value
    }

    // MARK: 预加载（非阻塞）

    /// 入队预加载。有效缓存已在内存时直接跳过（不产生网络请求）。
    func prefetch(_ source: DirectoryListingSource, path: String, priority: Priority) {
        guard priority != .user,
              source.isDirectorySourceConnected,
              source.allowsDirectoryPrefetch else { return }
        let key = Self.key(for: source, path: path)

        if inFlight[key] != nil { return }
        if case .fresh = cache.state(sessionID: key.sessionID, path: key.path) { return }

        if let index = queue.firstIndex(where: { $0.key == key }) {
            if priority > queue[index].priority {
                queue[index].priority = priority
            }
            return
        }

        metrics.prefetchEnqueued += 1
        sequence += 1
        queue.append(Pending(key: key, source: source, path: path, priority: priority, order: sequence))
        pump()
    }

    /// 悬停/键盘选中意图：短暂防抖后再预加载。
    /// 同一会话内新的意图会取消此前尚未触发的意图（鼠标已经移到别的目标）。
    func scheduleIntent(_ source: DirectoryListingSource, path: String) {
        guard source.isDirectorySourceConnected, source.allowsDirectoryPrefetch else { return }
        let key = Self.key(for: source, path: path)

        if inFlight[key] != nil { return }
        if case .fresh = cache.state(sessionID: key.sessionID, path: key.path) { return }

        // 取消同会话的其他未触发意图
        let others = debounceTasks.keys.filter { $0.sessionID == key.sessionID && $0 != key }
        for other in others {
            debounceTasks[other]?.cancel()
            debounceTasks.removeValue(forKey: other)
            metrics.cancelled += 1
        }
        if debounceTasks[key] != nil {
            metrics.intentCoalesced += 1
        }
        debounceTasks[key]?.cancel()

        let delay = configuration.intentDebounce
        debounceTasks[key] = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard let self, !Task.isCancelled else { return }
            self.debounceTasks.removeValue(forKey: key)
            self.prefetch(source, path: path, priority: .intent)
        }
    }

    // MARK: 取消

    /// 取消某目录尚未开始/在途的预加载（目录被修改后使用）
    func cancel(_ source: DirectoryListingSource, path: String) {
        let key = Self.key(for: source, path: path)
        if let task = debounceTasks.removeValue(forKey: key) {
            task.cancel()
            metrics.cancelled += 1
        }
        let before = queue.count
        queue.removeAll { $0.key == key }
        if queue.count != before { metrics.cancelled += 1 }

        // 只取消预加载任务；用户主动请求不能因缓存失效被打断
        if let task = inFlight[key],
           inFlightPriority[key] != .user,
           let token = inFlightToken[key] {
            // 先标记取消（即使底层请求随后成功也绝不写缓存），再立即释放逻辑槽位
            cancelledRequests.insert(token)
            forgetInFlight(key: key)
            runningPrefetch.removeValue(forKey: key)
            task.cancel()
            // 底层请求与槽位解耦：任务仍保留在 liveTasks 中直到真正结束
            pump()
        }
    }

    /// 清理整个 Session 的预加载（SFTP 断开 / 切换服务器）
    func cancelSession(_ sessionID: UUID) {
        for (key, task) in debounceTasks where key.sessionID == sessionID {
            task.cancel()
            metrics.cancelled += 1
        }
        debounceTasks = debounceTasks.filter { $0.key.sessionID != sessionID }

        let removedQueued = queue.filter { $0.key.sessionID == sessionID }.count
        metrics.cancelled += removedQueued
        queue.removeAll { $0.key.sessionID == sessionID }

        for (key, task) in inFlight where key.sessionID == sessionID {
            if let token = inFlightToken[key] {
                cancelledRequests.insert(token)
            }
            forgetInFlight(key: key)
            runningPrefetch.removeValue(forKey: key)
            task.cancel()
        }
        pump()
    }

    // MARK: 指标

    func metricsSnapshot() -> DirectoryPrefetchMetrics { metrics }

    /// 底层请求数（含已取消但仍未返回的孤儿请求）：用于资源管理与测试观测
    var liveTaskCount: Int { liveTasks.count }

    func resetMetrics() {
        metrics = DirectoryPrefetchMetrics()
    }

    /// 测试用：等待队列与在途任务全部结束
    func drain(timeout: TimeInterval = 5) async {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if queue.isEmpty && inFlight.isEmpty && debounceTasks.isEmpty && runningPrefetch.isEmpty {
                return
            }
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    // MARK: 内部

    private static func key(for source: DirectoryListingSource, path: String) -> RemoteDirectoryKey {
        RemoteDirectoryKey(sessionID: source.directorySourceID,
                           path: RemotePathCanonicalizer.canonical(path))
    }

    private func makeTask(source: DirectoryListingSource, path: String) -> Task<DirectoryListingResult, Error> {
        // 凭证必须在真正发起读取前签发：读取期间任何失效都会使本次结果失去写缓存资格
        let writeToken = cache.writeToken(sessionID: source.directorySourceID)
        return Task { @MainActor in
            // 已被取消（切目录/失效/断线）就不再向服务端发起请求
            try Task.checkCancellation()
            let result = try await source.directoryListing(path: path)
            try Task.checkCancellation()
            return DirectoryListingResult(resolvedPath: result.resolvedPath,
                                          entries: result.entries,
                                          writeToken: writeToken)
        }
    }

    /// 观察任务完成：清理在途状态、写入缓存（仅预加载）、推进队列。
    private func track(_ task: Task<DirectoryListingResult, Error>,
                       key: RemoteDirectoryKey,
                       token: UUID,
                       priority: Priority) {
        liveTasks[token] = task
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                // 完成/失败/取消三种路径统一收尾（令牌不匹配时不会误清后续任务）
                self.liveTasks.removeValue(forKey: token)
                self.cancelledRequests.remove(token)
                self.finish(key: key, token: token)
            }
            do {
                let result = try await task.value
                // 取消后底层可能仍成功返回：结果一律不得污染缓存
                guard !self.cancelledRequests.contains(token) else {
                    self.metrics.cancelled += 1
                    return
                }
                guard priority != .user else { return }
                // 写入受失效代号保护：读取期间目录被修改则拒绝回填
                let stored = self.cache.store(sessionID: key.sessionID,
                                              path: result.resolvedPath,
                                              entries: result.entries,
                                              token: result.writeToken)
                if stored {
                    self.metrics.prefetchCompleted += 1
                } else {
                    self.metrics.prefetchStaleDropped += 1
                }
            } catch is CancellationError {
                self.metrics.cancelled += 1
            } catch {
                if priority != .user {
                    self.metrics.prefetchFailed += 1
                }
            }
        }
    }

    private func forgetInFlight(key: RemoteDirectoryKey) {
        inFlight.removeValue(forKey: key)
        inFlightToken.removeValue(forKey: key)
        inFlightPriority.removeValue(forKey: key)
    }

    private func finish(key: RemoteDirectoryKey, token: UUID) {
        // 令牌不匹配说明该键已被新任务接管，旧任务的收尾不得影响新任务
        if inFlightToken[key] == token {
            forgetInFlight(key: key)
        }
        if runningPrefetch[key] == token {
            runningPrefetch.removeValue(forKey: key)
        }
        pump()
    }

    private func pump() {
        guard !queue.isEmpty else { return }
        // 高优先级在前；同优先级按入队顺序
        queue.sort { lhs, rhs in
            lhs.priority != rhs.priority ? lhs.priority > rhs.priority : lhs.order < rhs.order
        }

        var index = 0
        while runningPrefetch.count < configuration.maxConcurrentPrefetch, index < queue.count {
            let pending = queue[index]
            queue.remove(at: index)

            guard pending.source.isDirectorySourceConnected,
                  pending.source.allowsDirectoryPrefetch else { continue }
            if inFlight[pending.key] != nil { continue }
            if case .fresh = cache.state(sessionID: pending.key.sessionID, path: pending.key.path) {
                continue
            }

            let token = UUID()
            runningPrefetch[pending.key] = token
            metrics.prefetchStarted += 1
            metrics.peakConcurrent = max(metrics.peakConcurrent, runningPrefetch.count)

            let task = makeTask(source: pending.source, path: pending.path)
            inFlight[pending.key] = task
            inFlightToken[pending.key] = token
            inFlightPriority[pending.key] = pending.priority
            track(task, key: pending.key, token: token, priority: pending.priority)
        }
    }
}
