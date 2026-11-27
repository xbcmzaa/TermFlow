import Testing
import Foundation
@testable import TermFlow

// MARK: - TF-SFTP-DIRECTORY-PREFETCH 自动化测试
//
// 分两类：
//  1) 纯逻辑：独立缓存实例 + 假数据源，验证 TTL/LRU/隔离/合并/优先级/防抖/取消；
//  2) 真实链路：TransferHarness 起真实 Citadel SFTP 服务端，验证缓存优先打开、
//     过期先展示后台刷新、文件操作后一致性、快速切换目录、性能对比。

// MARK: - 假数据源

@MainActor
private final class FakeDirectorySource: DirectoryListingSource {

    let directorySourceID = UUID()
    var isDirectorySourceConnected = true
    var delay: Duration = .zero
    var delaysByPath: [String: Duration] = [:]
    var failingPaths: Set<String> = []
    var entriesByPath: [String: [RemoteEntry]] = [:]

    private(set) var calls: [String] = []
    /// 底层请求真正返回（即使已被取消）的路径，用于验证「取消后底层仍在跑」
    private(set) var finished: [String] = []
    private(set) var active = 0
    private(set) var peak = 0

    func directoryListing(path: String) async throws -> DirectoryListingResult {
        calls.append(path)
        active += 1
        peak = max(peak, active)
        defer { active -= 1 }
        let effectiveDelay = delaysByPath[path] ?? delay
        if effectiveDelay > .zero {
            // 模拟真实 SFTP 请求：任务取消不会中断底层协议调用，仍会运行到返回
            await Self.nonCancellableDelay(effectiveDelay)
        }
        finished.append(path)
        if failingPaths.contains(path) { throw FakeError.failed }
        return DirectoryListingResult(resolvedPath: path, entries: entriesByPath[path] ?? [])
    }

    private static func nonCancellableDelay(_ duration: Duration) async {
        let seconds = Double(duration.components.seconds)
            + Double(duration.components.attoseconds) / 1_000_000_000_000_000_000
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.global().asyncAfter(deadline: .now() + seconds) {
                continuation.resume()
            }
        }
    }

    enum FakeError: Error { case failed }
}

private func makeEntry(_ name: String, parent: String = "/remote", isDirectory: Bool = false) -> RemoteEntry {
    RemoteEntry(name: name,
                longname: name,
                isDirectory: isDirectory,
                isSymlink: false,
                size: isDirectory ? nil : 42,
                permissions: isDirectory ? 0o040755 : 0o100644,
                modificationDate: Date(timeIntervalSince1970: 1_700_000_000),
                absolutePath: parent.hasSuffix("/") ? parent + name : parent + "/" + name)
}

@MainActor
private func eventually(timeout: TimeInterval = 5, _ condition: @MainActor () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(15))
    }
    return condition()
}

// MARK: - 纯逻辑测试

@MainActor
@Suite("目录缓存与预加载调度", .serialized)
struct DirectoryCachePrefetchUnitTests {

    @Test("Phase1 缓存命中：有效期内直接返回且不触发网络")
    func cacheHit() {
        let cache = RemoteDirectoryCache(configuration: .init(ttl: 30, capacity: 10))
        let sessionID = UUID()
        cache.store(sessionID: sessionID, path: "/remote/dir", entries: [makeEntry("a.txt")])

        let lookup = cache.lookup(sessionID: sessionID, path: "/remote/dir")
        guard case .fresh(let snapshot) = lookup else {
            Issue.record("有效期内应为 fresh，实际 \(lookup)")
            return
        }
        #expect(snapshot.entries.map(\.name) == ["a.txt"])
    }

    @Test("Phase1 缓存过期：超过 TTL 转为 stale，仍可先展示")
    func cacheExpiry() {
        var clock = Date(timeIntervalSince1970: 1_700_000_000)
        let cache = RemoteDirectoryCache(configuration: .init(ttl: 30, capacity: 10),
                                         now: { clock })
        let sessionID = UUID()
        cache.store(sessionID: sessionID, path: "/remote/dir", entries: [makeEntry("a.txt")])

        clock = clock.addingTimeInterval(10)
        #expect(cache.state(sessionID: sessionID, path: "/remote/dir").isFresh)

        clock = clock.addingTimeInterval(25)   // 35 秒后
        guard case .stale(let snapshot) = cache.state(sessionID: sessionID, path: "/remote/dir") else {
            Issue.record("超过 TTL 应为 stale")
            return
        }
        #expect(snapshot.entries.map(\.name) == ["a.txt"])
    }

    @Test("Phase1 单目录失效与 Session 清理互不影响")
    func invalidationScope() {
        let cache = RemoteDirectoryCache(configuration: .init(ttl: 30, capacity: 10))
        let a = UUID(), b = UUID()
        cache.store(sessionID: a, path: "/r/one", entries: [makeEntry("1.txt")])
        cache.store(sessionID: a, path: "/r/two", entries: [makeEntry("2.txt")])
        cache.store(sessionID: b, path: "/r/one", entries: [makeEntry("other.txt")])

        cache.invalidate(sessionID: a, path: "/r/one")
        #expect(!cache.state(sessionID: a, path: "/r/one").isFresh)
        #expect(cache.state(sessionID: a, path: "/r/two").isFresh)

        cache.invalidateSession(a)
        #expect(!cache.state(sessionID: a, path: "/r/two").isFresh)
        #expect(cache.state(sessionID: b, path: "/r/one").isFresh, "Session 清理不得波及其他会话")
    }

    @Test("Phase1 子树失效：删除文件夹时子目录缓存一并清除")
    func subtreeInvalidation() {
        let cache = RemoteDirectoryCache(configuration: .init(ttl: 30, capacity: 10))
        let s = UUID()
        cache.store(sessionID: s, path: "/r/dir", entries: [makeEntry("x", parent: "/r/dir")])
        cache.store(sessionID: s, path: "/r/dir/sub", entries: [makeEntry("y", parent: "/r/dir/sub")])
        cache.store(sessionID: s, path: "/r/dir2", entries: [makeEntry("z", parent: "/r/dir2")])

        cache.invalidateSubtree(sessionID: s, path: "/r/dir")
        #expect(!cache.state(sessionID: s, path: "/r/dir").isFresh)
        #expect(!cache.state(sessionID: s, path: "/r/dir/sub").isFresh)
        #expect(cache.state(sessionID: s, path: "/r/dir2").isFresh, "前缀相同但非子目录的缓存不得误删")
    }

    @Test("Phase1 LRU 淘汰：超过容量移除最久未使用目录")
    func lruEviction() {
        let cache = RemoteDirectoryCache(configuration: .init(ttl: 300, capacity: 2))
        let s = UUID()
        cache.store(sessionID: s, path: "/r/1", entries: [])
        cache.store(sessionID: s, path: "/r/2", entries: [])
        _ = cache.lookup(sessionID: s, path: "/r/1")   // 1 变为最近使用
        cache.store(sessionID: s, path: "/r/3", entries: [])

        #expect(cache.count == 2)
        #expect(cache.state(sessionID: s, path: "/r/1").isFresh, "最近访问过的目录应保留")
        #expect(!cache.state(sessionID: s, path: "/r/2").isFresh, "最久未使用目录应被淘汰")
        #expect(cache.state(sessionID: s, path: "/r/3").isFresh)
    }

    @Test("Phase1 Session 隔离：同路径不同会话绝不共享")
    func sessionIsolation() {
        let cache = RemoteDirectoryCache(configuration: .init(ttl: 300, capacity: 10))
        let a = UUID(), b = UUID()
        cache.store(sessionID: a, path: "/srv/data", entries: [makeEntry("a-only.txt", parent: "/srv/data")])

        #expect(cache.state(sessionID: a, path: "/srv/data").isFresh)
        #expect(!cache.state(sessionID: b, path: "/srv/data").isFresh,
                "不同 Session 的同名路径不得命中彼此的缓存")
    }

    @Test("Phase2 同路径并发请求合并为一次网络读取")
    func coalescing() async throws {
        let cache = RemoteDirectoryCache(configuration: .init(ttl: 300, capacity: 10))
        let scheduler = DirectoryPrefetchScheduler(cache: cache,
                                                   configuration: .init(maxConcurrentPrefetch: 3))
        let source = FakeDirectorySource()
        source.delay = .milliseconds(120)

        async let first = scheduler.fetch(source, path: "/r/same")
        async let second = scheduler.fetch(source, path: "/r/same")
        let (a, b) = try await (first, second)

        #expect(a.resolvedPath == "/r/same")
        #expect(b.resolvedPath == "/r/same")
        #expect(source.calls.count == 1, "同 Session 同路径的并发请求必须合并，实际 \(source.calls.count) 次")
        #expect(scheduler.metricsSnapshot().coalescedRequests >= 1)
    }

    @Test("Phase2 预加载并发不超过配置上限")
    func concurrencyLimit() async {
        let cache = RemoteDirectoryCache(configuration: .init(ttl: 300, capacity: 50))
        let scheduler = DirectoryPrefetchScheduler(cache: cache,
                                                   configuration: .init(maxConcurrentPrefetch: 3))
        let source = FakeDirectorySource()
        source.delay = .milliseconds(60)

        for index in 0..<12 {
            scheduler.prefetch(source, path: "/r/dir-\(index)", priority: .visible)
        }
        await scheduler.drain(timeout: 10)

        #expect(source.peak <= 3, "预加载并发峰值应为 3，实际 \(source.peak)")
        #expect(scheduler.metricsSnapshot().peakConcurrent <= 3)
        #expect(source.calls.count == 12)
    }

    @Test("Phase2 用户主动打开优先于排队中的预加载")
    func userPriority() async throws {
        let cache = RemoteDirectoryCache(configuration: .init(ttl: 300, capacity: 50))
        let scheduler = DirectoryPrefetchScheduler(cache: cache,
                                                   configuration: .init(maxConcurrentPrefetch: 2))
        let source = FakeDirectorySource()
        source.delay = .milliseconds(150)

        // 占满 2 个并发槽
        scheduler.prefetch(source, path: "/r/visible-1", priority: .visible)
        scheduler.prefetch(source, path: "/r/visible-2", priority: .visible)
        // 排队中的低优先级预加载
        scheduler.prefetch(source, path: "/r/visible-3", priority: .visible)
        scheduler.prefetch(source, path: "/r/intent-4", priority: .intent)

        let result = try await scheduler.fetch(source, path: "/r/user-open", priority: .user)
        #expect(result.resolvedPath == "/r/user-open")

        await scheduler.drain(timeout: 10)
        let calls = source.calls
        let userIndex = try #require(calls.firstIndex(of: "/r/user-open"))
        let queuedIndex = try #require(calls.firstIndex(of: "/r/visible-3"))
        #expect(userIndex < queuedIndex, "用户主动请求必须越过排队的预加载，实际顺序 \(calls)")
    }

    @Test("Phase2 悬停意图防抖：快速掠过只请求最后一个目录")
    func hoverDebounce() async {
        let cache = RemoteDirectoryCache(configuration: .init(ttl: 300, capacity: 50))
        let scheduler = DirectoryPrefetchScheduler(cache: cache,
                                                   configuration: .init(maxConcurrentPrefetch: 3,
                                                                        intentDebounce: .milliseconds(80)))
        let source = FakeDirectorySource()

        scheduler.scheduleIntent(source, path: "/r/hover-a")
        scheduler.scheduleIntent(source, path: "/r/hover-b")
        scheduler.scheduleIntent(source, path: "/r/hover-c")

        try? await Task.sleep(for: .milliseconds(250))
        await scheduler.drain(timeout: 5)

        #expect(source.calls == ["/r/hover-c"], "防抖后只应请求最后悬停的目录，实际 \(source.calls)")
    }

    @Test("Phase2 取消预加载：队列中的任务不再发起请求")
    func cancelQueuedPrefetch() async {
        let cache = RemoteDirectoryCache(configuration: .init(ttl: 300, capacity: 50))
        let scheduler = DirectoryPrefetchScheduler(cache: cache,
                                                   configuration: .init(maxConcurrentPrefetch: 1))
        let source = FakeDirectorySource()
        source.delay = .milliseconds(200)

        scheduler.prefetch(source, path: "/r/blocker", priority: .visible)
        scheduler.prefetch(source, path: "/r/target", priority: .visible)
        scheduler.cancel(source, path: "/r/target")

        await scheduler.drain(timeout: 5)
        #expect(source.calls.contains("/r/blocker"))
        #expect(!source.calls.contains("/r/target"), "已取消的预加载不得继续发起请求")
    }

    @Test("Phase6 预加载失败不影响用户手动打开")
    func prefetchFailureDoesNotBreakUserOpen() async throws {
        let cache = RemoteDirectoryCache(configuration: .init(ttl: 300, capacity: 50))
        let scheduler = DirectoryPrefetchScheduler(cache: cache,
                                                   configuration: .init(maxConcurrentPrefetch: 2))
        let source = FakeDirectorySource()
        source.failingPaths = ["/r/broken"]
        source.entriesByPath["/r/ok"] = [makeEntry("ok.txt", parent: "/r/ok")]

        scheduler.prefetch(source, path: "/r/broken", priority: .visible)
        await scheduler.drain(timeout: 5)
        #expect(scheduler.metricsSnapshot().prefetchFailed == 1)

        let result = try await scheduler.fetch(source, path: "/r/ok", priority: .user)
        #expect(result.entries.map(\.name) == ["ok.txt"])
        #expect(!cache.state(sessionID: source.directorySourceID, path: "/r/broken").isFresh)
    }

    @Test("Phase5 双栏共享：同 Session 同路径共享同一份缓存")
    func dualPaneSharedCache() async {
        let cache = RemoteDirectoryCache(configuration: .init(ttl: 300, capacity: 10))
        let scheduler = DirectoryPrefetchScheduler(cache: cache,
                                                   configuration: .init(maxConcurrentPrefetch: 2))
        let source = FakeDirectorySource()
        source.entriesByPath["/r/shared"] = [makeEntry("shared.txt", parent: "/r/shared")]

        scheduler.prefetch(source, path: "/r/shared", priority: .visible)
        await scheduler.drain(timeout: 5)

        // 两个栏位读取同一个 (Session, 路径)：命中同一份缓存，第二个栏位不产生新请求
        let first = cache.lookup(sessionID: source.directorySourceID, path: "/r/shared")
        let second = cache.lookup(sessionID: source.directorySourceID, path: "/r/shared")
        #expect(first.isFresh && second.isFresh)
        #expect(first.snapshot?.entries.map(\.name) == ["shared.txt"])
        #expect(source.calls.count == 1)
    }

    @Test("Phase5 取消一个会话的预加载不影响另一个会话")
    func cancelSessionIsolation() async {
        let cache = RemoteDirectoryCache(configuration: .init(ttl: 300, capacity: 10))
        let scheduler = DirectoryPrefetchScheduler(cache: cache,
                                                   configuration: .init(maxConcurrentPrefetch: 2))
        let a = FakeDirectorySource()
        let b = FakeDirectorySource()
        a.delay = .milliseconds(250)
        b.delay = .milliseconds(60)

        scheduler.prefetch(a, path: "/r/a-dir", priority: .visible)
        scheduler.prefetch(b, path: "/r/b-dir", priority: .visible)
        scheduler.cancelSession(a.directorySourceID)

        await scheduler.drain(timeout: 5)
        #expect(cache.state(sessionID: b.directorySourceID, path: "/r/b-dir").isFresh,
                "取消 A 会话不得影响 B 会话的预加载")
    }

    @Test("Phase4/6 断线清理：Session 缓存清空、预加载队列取消")
    func disconnectCleanup() async {
        let cache = RemoteDirectoryCache(configuration: .init(ttl: 300, capacity: 10))
        let scheduler = DirectoryPrefetchScheduler(cache: cache,
                                                   configuration: .init(maxConcurrentPrefetch: 1))
        let source = FakeDirectorySource()
        source.delay = .milliseconds(150)
        cache.store(sessionID: source.directorySourceID, path: "/r/cached", entries: [])

        scheduler.prefetch(source, path: "/r/pending-1", priority: .visible)
        scheduler.prefetch(source, path: "/r/pending-2", priority: .visible)

        scheduler.cancelSession(source.directorySourceID)
        cache.invalidateSession(source.directorySourceID)

        await scheduler.drain(timeout: 5)
        #expect(!cache.state(sessionID: source.directorySourceID, path: "/r/cached").isFresh)
        #expect(source.calls.count <= 1, "断线后不得继续堆积新预加载，实际 \(source.calls)")
    }

    @Test("Phase1 缓存内存占用估算（容量决策依据）")
    func memoryEstimate() {
        let cache = RemoteDirectoryCache(configuration: .init(ttl: 300, capacity: 200))
        let s = UUID()
        for d in 0..<100 {
            let entries = (0..<50).map { makeEntry("file-\($0).txt", parent: "/r/d\(d)") }
            cache.store(sessionID: s, path: "/r/d\(d)", entries: entries)
        }
        let bytes = cache.estimatedBytes
        print("[PREFETCH-METRICS] 100 目录 × 50 条目 ≈ \(bytes) bytes（\(bytes / 1024) KB）")
        #expect(cache.count == 100)
        #expect(bytes > 0)
    }
}

// MARK: - 缓存失效版本控制与调度取消（TF-SFTP-PREFETCH-CONSISTENCY）

@MainActor
@Suite("缓存一致性与预加载取消", .serialized)
struct PrefetchConsistencyUnitTests {

    @Test("失效后旧请求不能回填缓存")
    func staleRequestCannotRefill() {
        let cache = RemoteDirectoryCache(configuration: .init(ttl: 300, capacity: 10))
        let s = UUID()
        let token = cache.writeToken(sessionID: s)
        let entries = [makeEntry("before.txt", parent: "/r/dir")]

        #expect(cache.store(sessionID: s, path: "/r/dir", entries: entries, token: token))
        cache.invalidate(sessionID: s, path: "/r/dir")
        #expect(!cache.store(sessionID: s, path: "/r/dir", entries: entries, token: token),
                "失效后旧凭证必须失去写入资格")
        #expect(!cache.state(sessionID: s, path: "/r/dir").isFresh)
        #expect(cache.metricsSnapshot().rejectedWrites >= 1)
    }

    @Test("子树失效覆盖子目录在途请求")
    func subtreeInvalidationCoversInFlightChild() {
        let cache = RemoteDirectoryCache(configuration: .init(ttl: 300, capacity: 10))
        let s = UUID()
        let childToken = cache.writeToken(sessionID: s)

        cache.invalidateSubtree(sessionID: s, path: "/r/dir")
        #expect(!cache.store(sessionID: s, path: "/r/dir/sub", entries: [], token: childToken),
                "子树失效必须让子目录在途结果失去写入资格")
    }

    @Test("Session 失效覆盖该会话全部在途请求，且不影响其他会话")
    func sessionInvalidationCoversAllInFlight() {
        let cache = RemoteDirectoryCache(configuration: .init(ttl: 300, capacity: 10))
        let a = UUID(), b = UUID()
        let tokenA = cache.writeToken(sessionID: a)
        let tokenB = cache.writeToken(sessionID: b)

        cache.invalidateSession(a)
        #expect(!cache.store(sessionID: a, path: "/r/one", entries: [], token: tokenA))
        #expect(!cache.store(sessionID: a, path: "/r/two", entries: [], token: tokenA))
        #expect(cache.store(sessionID: b, path: "/r/one", entries: [], token: tokenB),
                "Session 失效不得使其他会话的在途请求失效")
    }

    @Test("失效后新请求可正常写入与命中")
    func newRequestWritesAfterInvalidation() {
        let cache = RemoteDirectoryCache(configuration: .init(ttl: 300, capacity: 10))
        let s = UUID()
        _ = cache.writeToken(sessionID: s)
        cache.invalidate(sessionID: s, path: "/r/dir")

        let freshToken = cache.writeToken(sessionID: s)
        #expect(cache.store(sessionID: s, path: "/r/dir", entries: [makeEntry("new.txt")], token: freshToken))
        guard case .fresh(let snapshot) = cache.lookup(sessionID: s, path: "/r/dir") else {
            Issue.record("新请求写入后应命中")
            return
        }
        #expect(snapshot.entries.map(\.name) == ["new.txt"])
    }

    @Test("新旧请求乱序返回：旧结果晚到也不能覆盖新缓存")
    func outOfOrderResultsKeepNewest() {
        let cache = RemoteDirectoryCache(configuration: .init(ttl: 300, capacity: 10))
        let s = UUID()
        let oldToken = cache.writeToken(sessionID: s)   // 旧请求开始
        cache.invalidate(sessionID: s, path: "/r/dir")  // 期间目录变化
        let newToken = cache.writeToken(sessionID: s)   // 新请求开始

        // 新请求先返回并写入
        #expect(cache.store(sessionID: s, path: "/r/dir",
                            entries: [makeEntry("new.txt")], token: newToken))
        // 旧请求后返回：拒绝
        #expect(!cache.store(sessionID: s, path: "/r/dir",
                             entries: [makeEntry("old.txt")], token: oldToken))
        guard case .fresh(let snapshot) = cache.lookup(sessionID: s, path: "/r/dir") else {
            Issue.record("缓存应保留新结果")
            return
        }
        #expect(snapshot.entries.map(\.name) == ["new.txt"])
    }

    @Test("取消预加载后立即释放逻辑并发槽位（底层请求仍在运行）")
    func cancelReleasesSlotImmediately() async {
        let cache = RemoteDirectoryCache(configuration: .init(ttl: 300, capacity: 10))
        let scheduler = DirectoryPrefetchScheduler(cache: cache,
                                                   configuration: .init(maxConcurrentPrefetch: 1))
        let source = FakeDirectorySource()
        source.delaysByPath = ["/r/blocker": .milliseconds(500), "/r/queued": .milliseconds(30)]

        scheduler.prefetch(source, path: "/r/blocker", priority: .visible)
        scheduler.prefetch(source, path: "/r/queued", priority: .visible)
        try? await Task.sleep(for: .milliseconds(40))
        #expect(source.calls == ["/r/blocker"], "单并发时 queued 不应启动")

        scheduler.cancel(source, path: "/r/blocker")
        #expect(await eventually(timeout: 2) { source.calls.contains("/r/queued") },
                "取消后必须立即释放槽位并启动排队任务")
        #expect(!source.finished.contains("/r/blocker"), "底层请求应与槽位解耦继续运行")
        #expect(scheduler.liveTaskCount >= 1, "底层请求必须保留生命周期跟踪")
        _ = await eventually(timeout: 3) { source.finished.contains("/r/blocker") }
    }

    @Test("取消后底层成功返回也不得写入缓存")
    func cancelledResultNeverCached() async {
        let cache = RemoteDirectoryCache(configuration: .init(ttl: 300, capacity: 10))
        let scheduler = DirectoryPrefetchScheduler(cache: cache,
                                                   configuration: .init(maxConcurrentPrefetch: 1))
        let source = FakeDirectorySource()
        source.delaysByPath = ["/r/slow": .milliseconds(200)]
        source.entriesByPath["/r/slow"] = [makeEntry("slow.txt")]

        scheduler.prefetch(source, path: "/r/slow", priority: .visible)
        try? await Task.sleep(for: .milliseconds(40))
        scheduler.cancel(source, path: "/r/slow")

        _ = await eventually(timeout: 3) { source.finished.contains("/r/slow") }
        try? await Task.sleep(for: .milliseconds(60))
        #expect(!cache.state(sessionID: source.directorySourceID, path: "/r/slow").isFresh,
                "被取消请求的结果不得回填缓存")
        #expect(scheduler.metricsSnapshot().cancelled == 1, "取消只计一次")
    }

    @Test("完成与取消不重复释放：取消后并发容量完整可用")
    func noDoubleReleaseAfterCancel() async {
        let cache = RemoteDirectoryCache(configuration: .init(ttl: 300, capacity: 50))
        let scheduler = DirectoryPrefetchScheduler(cache: cache,
                                                   configuration: .init(maxConcurrentPrefetch: 3))
        let source = FakeDirectorySource()
        source.delaysByPath = ["/r/cancelled": .milliseconds(150)]
        source.delay = .milliseconds(60)

        scheduler.prefetch(source, path: "/r/cancelled", priority: .visible)
        try? await Task.sleep(for: .milliseconds(30))
        scheduler.cancel(source, path: "/r/cancelled")
        scheduler.cancel(source, path: "/r/cancelled")   // 重复取消应为 no-op
        _ = await eventually(timeout: 3) { source.finished.contains("/r/cancelled") }
        await scheduler.drain(timeout: 5)

        for index in 0..<6 {
            scheduler.prefetch(source, path: "/r/after-\(index)", priority: .visible)
        }
        await scheduler.drain(timeout: 10)
        #expect(source.peak == 3, "取消不得泄漏配额；后续应能跑满 3 并发，实际峰值 \(source.peak)")
        #expect(await eventually(timeout: 3) { scheduler.liveTaskCount == 0 })
    }

    @Test("用户主动打开不等待已取消的预加载（底层仍未返回）")
    func userRequestDoesNotWaitCancelledPrefetch() async throws {
        let cache = RemoteDirectoryCache(configuration: .init(ttl: 300, capacity: 10))
        let scheduler = DirectoryPrefetchScheduler(cache: cache,
                                                   configuration: .init(maxConcurrentPrefetch: 1))
        let source = FakeDirectorySource()
        source.delaysByPath = [
            "/r/old-prefetch": .milliseconds(600),
            "/r/user-open": .milliseconds(40),
        ]

        scheduler.prefetch(source, path: "/r/old-prefetch", priority: .visible)
        try? await Task.sleep(for: .milliseconds(30))
        scheduler.cancel(source, path: "/r/old-prefetch")

        let started = ContinuousClock.now
        _ = try await scheduler.fetch(source, path: "/r/user-open", priority: .user)
        let elapsed = ContinuousClock.now - started

        #expect(elapsed < .milliseconds(300), "用户请求不得等待已取消的旧预加载，实际 \(elapsed)")
        #expect(source.calls.contains("/r/old-prefetch") && source.calls.contains("/r/user-open"))
        #expect(!source.finished.contains("/r/old-prefetch"), "旧底层请求此时应仍在运行")
    }

    @Test("多次快速取消与切换目录后调度器仍可用")
    func repeatedCancelsStayHealthy() async {
        let cache = RemoteDirectoryCache(configuration: .init(ttl: 300, capacity: 50))
        let scheduler = DirectoryPrefetchScheduler(cache: cache,
                                                   configuration: .init(maxConcurrentPrefetch: 2))
        let source = FakeDirectorySource()
        source.delay = .milliseconds(80)

        for index in 0..<5 {
            scheduler.prefetch(source, path: "/r/flip-\(index)", priority: .visible)
            scheduler.cancel(source, path: "/r/flip-\(index)")
        }
        scheduler.cancelSession(source.directorySourceID)
        await scheduler.drain(timeout: 5)

        scheduler.prefetch(source, path: "/r/final", priority: .visible)
        await scheduler.drain(timeout: 5)
        #expect(cache.state(sessionID: source.directorySourceID, path: "/r/final").isFresh)
        #expect(await eventually(timeout: 3) { scheduler.liveTaskCount == 0 })
    }
}

// MARK: - 真实 SFTP 链路测试（本地 Citadel 服务端）

@MainActor
@Suite("目录预加载真实链路", .serialized)
struct DirectoryPrefetchIntegrationTests {

    private func waitIdle(_ session: SFTPSession, timeout: TimeInterval = 15) async {
        _ = await eventually(timeout: timeout) { !session.listing }
        await DirectoryPrefetchScheduler.shared.drain(timeout: timeout)
    }

    @Test("Phase3 缓存优先：第二次打开同一目录不产生网络请求")
    func cacheFirstOpen() async throws {
        let h = try await TransferHarness.make(listDelay: .milliseconds(80))
        defer { Task { await h.shutdown() } }

        let dir = h.remoteRoot.appendingPathComponent("cached", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("hello".utf8).write(to: dir.appendingPathComponent("hello.txt"))

        h.session.list(dir.path)
        await waitIdle(h.session)
        #expect(h.session.currentPath == dir.path)

        // 首次网络加载写入缓存后，第二次打开应直接命中
        let before = h.faults.callCount(.list)
        h.session.list(dir.path)
        await waitIdle(h.session)
        let after = h.faults.callCount(.list)

        #expect(after == before, "有效缓存命中不得再发起远端列举，实际新增 \(after - before) 次")
        #expect(h.session.entries.contains { $0.name == "hello.txt" })
        #expect(h.session.directoryLoadTimings.last?.kind == .cacheHit)
    }

    @Test("Phase3 过期缓存：先展示旧内容，再后台刷新为最新")
    func staleThenRefresh() async throws {
        let h = try await TransferHarness.make(listDelay: .milliseconds(250))
        defer { Task { await h.shutdown() } }

        let dir = h.remoteRoot.appendingPathComponent("stale", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("new".utf8).write(to: dir.appendingPathComponent("new.txt"))

        // 预置一份过期快照（模拟 30 秒前读取过）
        let staleEntry = makeEntry("stale-only.txt", parent: dir.path)
        RemoteDirectoryCache.shared.store(sessionID: h.session.id,
                                          path: dir.path,
                                          entries: [staleEntry],
                                          fetchedAt: Date(timeIntervalSinceNow: -60))

        h.session.list(dir.path)
        // 网络尚未返回时应已展示旧缓存
        #expect(await eventually(timeout: 2) {
            h.session.entries.contains { $0.name == "stale-only.txt" }
        }, "过期缓存必须先展示，不能等网络")
        #expect(h.session.isShowingStaleDirectory)

        await waitIdle(h.session)
        #expect(h.session.entries.contains { $0.name == "new.txt" }, "后台刷新后应替换为最新远端内容")
        #expect(!h.session.entries.contains { $0.name == "stale-only.txt" })
        #expect(!h.session.isShowingStaleDirectory)
    }

    @Test("Phase4 上传完成后目标目录缓存失效")
    func uploadInvalidatesCache() async throws {
        let h = try await TransferHarness.make()
        defer { Task { await h.shutdown() } }

        let dir = h.remoteRoot.appendingPathComponent("upload-target", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        h.session.list(dir.path)
        await waitIdle(h.session)
        #expect(RemoteDirectoryCache.shared.state(sessionID: h.session.id, path: dir.path).isFresh)

        let local = h.localRoot.appendingPathComponent("payload.bin")
        try Data(repeating: 7, count: 4096).write(to: local)
        h.session.upload(local: local, to: dir.path)

        let done = await eventually(timeout: 20) {
            h.session.transfers.contains { $0.kind == .upload && $0.state == .done }
        }
        #expect(done, "上传未完成")
        #expect(!RemoteDirectoryCache.shared.state(sessionID: h.session.id, path: dir.path).isFresh,
                "上传改变远端目录内容后必须失效缓存")
    }

    @Test("Phase4 删除/重命名后缓存内容与远端一致")
    func deleteRenameConsistency() async throws {
        let h = try await TransferHarness.make()
        defer { Task { await h.shutdown() } }

        let dir = h.remoteRoot.appendingPathComponent("mutations", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("a".utf8).write(to: dir.appendingPathComponent("old-name.txt"))

        h.session.list(dir.path)
        await waitIdle(h.session)
        guard let oldEntry = h.session.entries.first(where: { $0.name == "old-name.txt" }) else {
            Issue.record("未列出 old-name.txt")
            return
        }

        h.session.rename(oldEntry, to: "renamed.txt")
        let renamed = await eventually(timeout: 15) {
            h.session.entries.contains { $0.name == "renamed.txt" }
        }
        #expect(renamed, "重命名后列表未刷新")

        // 缓存内容必须与重命名后的远端一致（不得残留旧名称）
        let lookup = RemoteDirectoryCache.shared.lookup(sessionID: h.session.id, path: dir.path)
        if let snapshot = lookup.snapshot {
            #expect(snapshot.entries.contains { $0.name == "renamed.txt" })
            #expect(!snapshot.entries.contains { $0.name == "old-name.txt" })
        }

        guard let renamedEntry = h.session.entries.first(where: { $0.name == "renamed.txt" }) else {
            Issue.record("未列出 renamed.txt")
            return
        }
        h.session.delete([renamedEntry])
        let deleted = await eventually(timeout: 15) {
            !h.session.entries.contains { $0.name == "renamed.txt" }
        }
        #expect(deleted, "删除后列表未刷新")
        let afterDelete = RemoteDirectoryCache.shared.lookup(sessionID: h.session.id, path: dir.path)
        if let snapshot = afterDelete.snapshot {
            #expect(!snapshot.entries.contains { $0.name == "renamed.txt" })
        }
    }

    @Test("Phase6 快速切换目录：旧请求结果不覆盖当前页，但仍可进入缓存")
    func rapidSwitchKeepsLatest() async throws {
        let h = try await TransferHarness.make(listDelay: .milliseconds(150))
        defer { Task { await h.shutdown() } }

        let a = h.remoteRoot.appendingPathComponent("slowA", isDirectory: true)
        let b = h.remoteRoot.appendingPathComponent("fastB", isDirectory: true)
        try FileManager.default.createDirectory(at: a, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: b, withIntermediateDirectories: true)
        try Data("a".utf8).write(to: a.appendingPathComponent("only-a.txt"))
        try Data("b".utf8).write(to: b.appendingPathComponent("only-b.txt"))

        // 等连接时的首轮列举收尾，确保随后的 A 请求真正进入在途（而不是被最新请求覆盖掉）
        _ = await eventually(timeout: 15) { !h.session.listing }
        h.session.list(a.path)
        try? await Task.sleep(for: .milliseconds(40))   // A 已进入在途
        h.session.list(b.path)   // 立刻切走

        #expect(await eventually(timeout: 15) { !h.session.listing && h.session.currentPath == b.path })
        try? await Task.sleep(for: .milliseconds(400))
        #expect(h.session.currentPath == b.path)
        #expect(h.session.entries.contains { $0.name == "only-b.txt" })
        #expect(!h.session.entries.contains { $0.name == "only-a.txt" }, "旧目录结果不得覆盖当前页")
        // 迟到结果仍写入缓存（不浪费已完成的读取）
        #expect(await eventually(timeout: 5) {
            RemoteDirectoryCache.shared.state(sessionID: h.session.id, path: a.path).isFresh
        }, "旧请求的结果应写入缓存而不是直接丢弃")
    }

    @Test("验收 大目录（300 文件 + 20 子目录）与深层连续浏览")
    func largeDirectoryAndDeepBrowsing() async throws {
        let h = try await TransferHarness.make(listDelay: .milliseconds(15))
        defer { Task { await h.shutdown() } }

        let big = h.remoteRoot.appendingPathComponent("big", isDirectory: true)
        try FileManager.default.createDirectory(at: big, withIntermediateDirectories: true)
        for index in 0..<300 {
            try Data("x".utf8).write(to: big.appendingPathComponent("f\(index).txt"))
        }
        for index in 0..<20 {
            let sub = big.appendingPathComponent("dir-\(String(format: "%02d", index))", isDirectory: true)
            try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
            try Data("y".utf8).write(to: sub.appendingPathComponent("inner.txt"))
        }
        // 深层结构必须在首次列举前建好：否则会与「预加载缓存」形成预期内的旧数据
        let deep = big.appendingPathComponent("dir-00/l1/l2/l3", isDirectory: true)
        try FileManager.default.createDirectory(at: deep, withIntermediateDirectories: true)
        try Data("deep".utf8).write(to: deep.appendingPathComponent("deep.txt"))

        // 大目录首次打开 + 缓存命中
        h.session.list(big.path)
        await waitIdle(h.session)
        #expect(h.session.entries.count == 320, "应列出 300 文件 + 20 子目录，实际 \(h.session.entries.count)")
        let before = h.faults.callCount(.list)
        h.session.list(big.path)
        await waitIdle(h.session)
        #expect(h.faults.callCount(.list) == before, "大目录第二次打开应命中缓存")

        // 可见区域预加载只覆盖前 8 个子目录（不递归孙级，不做整棵树扫描）
        let subdirs = h.session.entries.filter(\.isDirectory).map(\.absolutePath)
        let cachedDirs = subdirs.filter {
            RemoteDirectoryCache.shared.state(sessionID: h.session.id, path: $0).isFresh
        }
        #expect(cachedDirs.count <= 8, "单次目录展示最多预加载 8 个子目录，实际 \(cachedDirs.count)")

        // 深层连续浏览
        for component in ["dir-00", "l1", "l2", "l3"] {
            guard let entry = h.session.entries.first(where: { $0.name == component && $0.isDirectory }) else {
                Issue.record("未找到目录 \(component)，当前 \(h.session.currentPath)")
                return
            }
            h.session.enter(entry)
            await waitIdle(h.session)
        }
        #expect(h.session.currentPath == deep.path)
        #expect(h.session.entries.contains { $0.name == "deep.txt" })
    }

    @Test("验收 双 Session 并行浏览：缓存隔离且请求不互相取消")
    func twoSessionsIsolation() async throws {
        let h = try await TransferHarness.make(listDelay: .milliseconds(60))
        let other = try await h.newSession()
        defer {
            other.disconnect()
            Task { await h.shutdown() }
        }
        _ = await eventually(timeout: 15) { !h.session.listing && !other.listing }

        let dirA = h.remoteRoot.appendingPathComponent("sess-a", isDirectory: true)
        let dirB = h.remoteRoot.appendingPathComponent("sess-b", isDirectory: true)
        try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)
        try Data("a".utf8).write(to: dirA.appendingPathComponent("a.txt"))
        try Data("b".utf8).write(to: dirB.appendingPathComponent("b.txt"))

        let before = h.faults.callCount(.list)
        h.session.list(dirA.path)
        other.list(dirB.path)
        await waitIdle(h.session)
        await waitIdle(other)
        #expect(h.session.currentPath == dirA.path)
        #expect(other.currentPath == dirB.path)
        #expect(h.faults.callCount(.list) - before == 2, "不同 Session 的请求不得合并（各自持有连接）")

        // 同一路径在两个会话各有一份缓存：清理 A 不影响 B
        other.list(dirA.path)
        await waitIdle(other)
        #expect(RemoteDirectoryCache.shared.state(sessionID: h.session.id, path: dirA.path).isFresh)
        #expect(RemoteDirectoryCache.shared.state(sessionID: other.id, path: dirA.path).isFresh)
        RemoteDirectoryCache.shared.invalidate(sessionID: h.session.id, path: dirA.path)
        #expect(!RemoteDirectoryCache.shared.state(sessionID: h.session.id, path: dirA.path).isFresh)
        #expect(RemoteDirectoryCache.shared.state(sessionID: other.id, path: dirA.path).isFresh,
                "不同 Session 的缓存绝不能互相清理或污染")
    }

    @Test("验收 传输进行中：预加载让路、主动浏览不被阻塞")
    func transfersTakePriorityOverPrefetch() async throws {
        let h = try await TransferHarness.make(writeDelay: .milliseconds(50))
        defer { Task { await h.shutdown() } }
        _ = await eventually(timeout: 15) { !h.session.listing }

        let target = h.remoteRoot.appendingPathComponent("transfer-target", isDirectory: true)
        let other = h.remoteRoot.appendingPathComponent("other-dir", isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        try Data("o".utf8).write(to: other.appendingPathComponent("o.txt"))

        let local = h.localRoot.appendingPathComponent("big.bin")
        try Data(repeating: 5, count: 8 * 1024 * 1024).write(to: local)
        h.session.upload(local: local, to: target.path)

        // 传输开始后：后台预加载必须让路
        #expect(await eventually(timeout: 10) {
            h.session.transfers.contains { $0.state == .running }
        }, "上传未进入运行态")
        #expect(!h.session.allowsDirectoryPrefetch, "传输进行中应暂停后台预加载")

        DirectoryPrefetchScheduler.shared.prefetch(h.session, path: other.path, priority: .visible)
        await DirectoryPrefetchScheduler.shared.drain(timeout: 5)
        #expect(!RemoteDirectoryCache.shared.state(sessionID: h.session.id, path: other.path).isFresh,
                "传输进行中不得发起预加载请求")

        // 主动浏览其他目录不受影响
        h.session.list(other.path)
        #expect(await eventually(timeout: 15) { !h.session.listing && h.session.currentPath == other.path })
        #expect(h.session.entries.contains { $0.name == "o.txt" })

        let done = await eventually(timeout: 60) {
            h.session.transfers.contains { $0.kind == .upload && $0.state == .done }
        }
        #expect(done, "上传未完成")
        #expect(h.session.allowsDirectoryPrefetch, "传输结束后应恢复预加载")
    }

    @Test("读取期间失效：UI 可更新但旧结果不得回填缓存")
    func invalidateDuringReadSeparatesUIAndCache() async throws {
        let h = try await TransferHarness.make(listDelay: .milliseconds(300))
        defer { Task { await h.shutdown() } }
        _ = await eventually(timeout: 15) { !h.session.listing }

        let dir = h.remoteRoot.appendingPathComponent("during-read", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: dir.appendingPathComponent("file.txt"))

        h.session.list(dir.path)
        try? await Task.sleep(for: .milliseconds(60))
        // 读取尚未返回时目录被修改并失效
        h.session.invalidateRemoteDirectoryCache(dir.path)
        await waitIdle(h.session)

        // UI 可按请求身份正常更新
        #expect(h.session.currentPath == dir.path)
        #expect(h.session.entries.contains { $0.name == "file.txt" })
        // 但缓存必须保持失效，不能被迟到的旧读取回填
        #expect(!RemoteDirectoryCache.shared.state(sessionID: h.session.id, path: dir.path).isFresh,
                "失效后旧读取不得重新写入缓存")
    }

    @Test("真实链路：旧凭证被拒，新读取可正常写入")
    func realLinkWriteTokenSemantics() async throws {
        let h = try await TransferHarness.make(listDelay: .milliseconds(30))
        defer { Task { await h.shutdown() } }
        _ = await eventually(timeout: 15) { !h.session.listing }

        let dir = h.remoteRoot.appendingPathComponent("token", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("t".utf8).write(to: dir.appendingPathComponent("t.txt"))

        let old = try await DirectoryPrefetchScheduler.shared.fetch(h.session, path: dir.path, priority: .user)
        #expect(old.writeToken != nil)
        h.session.invalidateRemoteDirectoryCache(dir.path)

        let rejected = RemoteDirectoryCache.shared.store(sessionID: h.session.id,
                                                         path: old.resolvedPath,
                                                         entries: old.entries,
                                                         token: old.writeToken)
        #expect(!rejected, "失效前签发的凭证不得写入缓存")
        #expect(!RemoteDirectoryCache.shared.state(sessionID: h.session.id, path: dir.path).isFresh)

        let fresh = try await DirectoryPrefetchScheduler.shared.fetch(h.session, path: dir.path, priority: .user)
        let accepted = RemoteDirectoryCache.shared.store(sessionID: h.session.id,
                                                         path: fresh.resolvedPath,
                                                         entries: fresh.entries,
                                                         token: fresh.writeToken)
        #expect(accepted, "失效后新请求应可正常写入")
        #expect(RemoteDirectoryCache.shared.state(sessionID: h.session.id, path: dir.path).isFresh)
    }

    @Test("remoteToRemote：目标 Session + 目标路径失效，源会话缓存不受影响")
    func remoteToRemoteInvalidatesTargetSession() async throws {
        let a = try await TransferHarness.make()
        let b = try await TransferHarness.make()
        defer { Task { await a.shutdown(); await b.shutdown() } }
        let manager = TransferManager(scheduler: TransferScheduler(maxConcurrent: 2),
                                      quarantineStore: InMemoryQuarantineStore())

        let payload = TransferFixtures.payload(bytes: 200_000, seed: 201)
        try TransferFixtures.write(payload, to: URL(fileURLWithPath: a.remotePath("relay.bin")))
        let targetDir = b.remoteRoot.appendingPathComponent("incoming", isDirectory: true)
        try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)
        try Data("old".utf8).write(to: targetDir.appendingPathComponent("existing.txt"))

        b.session.list(targetDir.path)
        await waitIdle(b.session)
        a.session.list(a.remoteRoot.path)
        await waitIdle(a.session)
        #expect(RemoteDirectoryCache.shared.state(sessionID: b.session.id, path: targetDir.path).isFresh)
        #expect(RemoteDirectoryCache.shared.state(sessionID: a.session.id, path: a.remoteRoot.path).isFresh)

        let entry = RemoteEntry(name: "relay.bin", longname: "relay.bin", isDirectory: false, isSymlink: false,
                                size: UInt64(payload.count), permissions: 0o100644,
                                modificationDate: Date(), absolutePath: a.remotePath("relay.bin"))
        let id = manager.enqueueRemoteToRemote(entry: entry,
                                               from: a.session,
                                               to: b.session,
                                               targetDir: targetDir.path)
        let state = await TransferWait.state(manager, id, is: { $0 == .done || $0.isFailed })
        #expect(state == .done, "中继失败：\(String(describing: state))")

        // 目标目录必须按目标 Session 失效；源端为复制语义，缓存不应受影响
        #expect(!RemoteDirectoryCache.shared.state(sessionID: b.session.id, path: targetDir.path).isFresh,
                "remoteToRemote 后目标目录缓存必须失效")
        #expect(RemoteDirectoryCache.shared.state(sessionID: a.session.id, path: a.remoteRoot.path).isFresh,
                "复制不改源目录，源缓存不应被无效失效")

        // 重新打开目标目录能看到新文件
        b.session.refresh()
        await waitIdle(b.session)
        #expect(b.session.entries.contains { $0.name == "relay.bin" })
        let refreshed = RemoteDirectoryCache.shared.lookup(sessionID: b.session.id, path: targetDir.path)
        #expect(refreshed.snapshot?.entries.contains { $0.name == "relay.bin" } == true)
    }

    @Test("remoteToRemote 取消且已写入字节：目标目录缓存失效")
    func remoteToRemoteCancelledPartialInvalidatesTarget() async throws {
        let a = try await TransferHarness.make()
        let b = try await TransferHarness.make(writeDelay: .milliseconds(40))
        defer { Task { await a.shutdown(); await b.shutdown() } }
        let manager = TransferManager(scheduler: TransferScheduler(maxConcurrent: 2),
                                      quarantineStore: InMemoryQuarantineStore())

        let payload = TransferFixtures.payload(bytes: 4 * 1024 * 1024, seed: 203)
        try TransferFixtures.write(payload, to: URL(fileURLWithPath: a.remotePath("big-relay.bin")))
        let targetDir = b.remoteRoot.appendingPathComponent("partial", isDirectory: true)
        try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)
        b.session.list(targetDir.path)
        await waitIdle(b.session)
        #expect(RemoteDirectoryCache.shared.state(sessionID: b.session.id, path: targetDir.path).isFresh)

        let entry = RemoteEntry(name: "big-relay.bin", longname: "big-relay.bin", isDirectory: false, isSymlink: false,
                                size: UInt64(payload.count), permissions: 0o100644,
                                modificationDate: Date(), absolutePath: a.remotePath("big-relay.bin"))
        let id = manager.enqueueRemoteToRemote(entry: entry,
                                               from: a.session,
                                               to: b.session,
                                               targetDir: targetDir.path)

        let wrote = await eventually(timeout: 20) {
            guard let job = manager.job(id) else { return false }
            return job.state == .running && job.transferredBytes > 0
        }
        #expect(wrote, "中继未进入已写入状态")
        manager.cancel(id)
        let finalState = await TransferWait.state(manager, id, is: {
            $0 == .done || $0 == .cancelled || $0 == .interrupted || $0.isFailed
        })
        #expect(finalState == .cancelled, "任务应被取消，实际 \(String(describing: finalState))")

        #expect(!RemoteDirectoryCache.shared.state(sessionID: b.session.id, path: targetDir.path).isFresh,
                "已写入字节后取消，目标目录可能留下部分/临时文件，必须失效")
    }

    @Test("Phase7 性能对比：冷启动网络加载 vs 缓存命中（P50/P95 + 请求数）")
    func performanceComparison() async throws {
        let h = try await TransferHarness.make(listDelay: .milliseconds(8))
        defer { Task { await h.shutdown() } }

        var dirs: [String] = []
        for d in 0..<24 {
            let url = h.remoteRoot.appendingPathComponent("perf-\(d)", isDirectory: true)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            for f in 0..<12 {
                try Data("x".utf8).write(to: url.appendingPathComponent("f\(f).txt"))
            }
            dirs.append(url.path)
        }

        // 冷启动：逐个首次打开（无缓存）
        for path in dirs {
            h.session.list(path)
            await waitIdle(h.session)
        }

        // 预加载：清掉冷启动留下的缓存，让统一调度器真实执行一遍后台读取并写入缓存
        RemoteDirectoryCache.shared.invalidateSession(h.session.id)
        for path in dirs {
            DirectoryPrefetchScheduler.shared.prefetch(h.session, path: path, priority: .visible)
        }
        await DirectoryPrefetchScheduler.shared.drain(timeout: 30)
        let prefetchMetrics = DirectoryPrefetchScheduler.shared.metricsSnapshot()

        // 缓存命中：再次逐个打开
        let before = h.faults.callCount(.list)
        for path in dirs {
            h.session.list(path)
            await waitIdle(h.session)
        }
        let extraRequests = h.faults.callCount(.list) - before

        let dirSet = Set(dirs)
        let cold = h.session.directoryLoadTimings.filter { $0.kind == .network && dirSet.contains($0.path) }
        let warm = h.session.directoryLoadTimings.filter { $0.kind == .cacheHit }
        let coldP50 = percentile(cold.map(\.seconds), 0.5)
        let coldP95 = percentile(cold.map(\.seconds), 0.95)
        let warmP50 = percentile(warm.map(\.seconds), 0.5)
        let warmP95 = percentile(warm.map(\.seconds), 0.95)
        let hitRate = cold.isEmpty && warm.isEmpty ? 0 : Double(warm.count) / Double(cold.count + warm.count)

        print("""
        [PREFETCH-METRICS] 性能对比（本地 127.0.0.1，listDelay=8ms，\(dirs.count) 目录 × 12 文件）
          cold: n=\(cold.count) P50=\(String(format: "%.2f", coldP50 * 1000))ms P95=\(String(format: "%.2f", coldP95 * 1000))ms
          warm: n=\(warm.count) P50=\(String(format: "%.3f", warmP50 * 1000))ms P95=\(String(format: "%.3f", warmP95 * 1000))ms
          缓存命中率=\(String(format: "%.1f", hitRate * 100))%  缓存命中阶段新增网络请求=\(extraRequests)
          预加载指标=\(prefetchMetrics)
        """)

        #expect(cold.count >= dirs.count)
        #expect(warm.count >= dirs.count)
        #expect(extraRequests == 0, "全部命中缓存时不应产生远端列举，实际 \(extraRequests) 次")
        #expect(warmP95 < coldP50, "缓存命中的 P95 应显著低于冷启动的 P50")
    }

    private func percentile(_ values: [TimeInterval], _ q: Double) -> TimeInterval {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        let rank = max(1, Int((Double(sorted.count) * q).rounded(.up)))
        return sorted[min(sorted.count - 1, rank - 1)]
    }
}
