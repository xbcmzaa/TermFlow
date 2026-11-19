import Foundation
import Testing
@testable import TermFlow

// MARK: - Phase 7-3 / D-6、D-7：目录上传
//
// D-6：目录枚举必须在后台执行，且可取消；
// D-7：目录重命名必须作用于实际目标根目录，子项落在新根下。

@Suite("目录上传（D-6 / D-7）", .serialized)
@MainActor
struct TransferDirectoryUploadTests {

    private func makeManager() -> TransferManager {
        TransferManager(scheduler: TransferScheduler(maxConcurrent: 4),
                        quarantineStore: InMemoryQuarantineStore())
    }

    private func isTerminal(_ state: TransferJob.State) -> Bool {
        state == .done || state == .cancelled || state == .interrupted || state.isFailed
    }

    /// 造一棵小树：a/{b/c.txt, d.txt}, e.txt, 空目录 empty
    private func makeTree(at root: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: root.appendingPathComponent("a/b"), withIntermediateDirectories: true)
        try fm.createDirectory(at: root.appendingPathComponent("empty"), withIntermediateDirectories: true)
        try Data("c".utf8).write(to: root.appendingPathComponent("a/b/c.txt"))
        try Data("d".utf8).write(to: root.appendingPathComponent("a/d.txt"))
        try Data("e".utf8).write(to: root.appendingPathComponent("e.txt"))
    }

    @Test func 目录重命名作用于目标根目录() async throws {
        let h = try await TransferHarness.make()
        defer { Task { await h.shutdown() } }
        let manager = makeManager()

        let base = h.localRoot.appendingPathComponent("src", isDirectory: true)
        try makeTree(at: base)

        let ids = await manager.enqueueUpload(local: base,
                                              to: h.remoteRoot.path,
                                              remoteName: "renamed",
                                              session: h.session)
        #expect(!ids.isEmpty)
        for id in ids {
            _ = await TransferWait.state(manager, id, timeout: 30, is: isTerminal)
        }

        let fm = FileManager.default
        let newRoot = h.remotePath("renamed")
        #expect(fm.fileExists(atPath: newRoot + "/a/b/c.txt"), "子文件必须落在新根下")
        #expect(fm.fileExists(atPath: newRoot + "/a/d.txt"))
        #expect(fm.fileExists(atPath: newRoot + "/e.txt"))
        #expect(fm.fileExists(atPath: newRoot + "/empty"), "空目录也要创建")
        #expect(!fm.fileExists(atPath: h.remotePath("src")), "不得再写入旧根名")
    }

    @Test func 目录上传取消后不产生任务() async throws {
        let h = try await TransferHarness.make()
        defer { Task { await h.shutdown() } }
        let manager = makeManager()

        // 造一棵足够大的树，让枚举有明确的取消窗口
        let base = h.localRoot.appendingPathComponent("big", isDirectory: true)
        let fm = FileManager.default
        for index in 0..<1200 {
            let dir = base.appendingPathComponent("d\(index / 100)")
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data("x".utf8).write(to: dir.appendingPathComponent("f\(index).txt"))
        }

        let before = manager.jobs.count
        let task = Task { @MainActor in
            await manager.enqueueUpload(local: base, to: h.remoteRoot.path, session: h.session)
        }
        task.cancel()
        let ids = await task.value

        #expect(ids.isEmpty, "取消后不应产生任何任务，实际 \(ids.count) 个")
        #expect(manager.jobs.count == before, "取消后任务列表不应增长")
    }

    /// D-6 的直接证据：枚举真正执行时不在主线程。
    /// 旧实现（MainActor 上同步枚举 2000 个文件）会把主线程整段卡住。
    @Test func 目录枚举不阻塞主线程() async throws {
        let h = try await TransferHarness.make()
        defer { Task { await h.shutdown() } }
        let manager = makeManager()

        let base = h.localRoot.appendingPathComponent("wide", isDirectory: true)
        let fm = FileManager.default
        for index in 0..<2000 {
            let dir = base.appendingPathComponent("d\(index % 40)")
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data("y".utf8).write(to: dir.appendingPathComponent("f\(index).txt"))
        }

        let observation = ThreadObservation()
        TransferManager.collectTreeObserver = { observation.record(isMainThread: Thread.isMainThread) }
        defer { TransferManager.collectTreeObserver = nil }

        var ticks = 0
        let enqueue = Task { @MainActor in
            await manager.enqueueUpload(local: base, to: h.remoteRoot.path, session: h.session)
        }
        // 主线程心跳：只要还能被调度就计数（与枚举耗时无关，避免并行负载下抖动）
        while !enqueue.isCancelled, ticks < 200 {
            ticks += 1
            try? await Task.sleep(for: .milliseconds(1))
            if await manager.jobs.contains(where: { $0.sourceName.hasSuffix(".txt") }) { break }
        }
        _ = await enqueue.value

        let observedOnMain = observation.isMainThread
        #expect(observedOnMain != nil, "枚举观测点未被触发，用例没有真正覆盖目录枚举")
        #expect(observedOnMain == false, "目录枚举在主线程执行（D-6 回归）")
        #expect(ticks > 0, "枚举期间主线程完全得不到调度机会")
    }
}

/// 记录目录枚举执行线程的观测盒（枚举在 detached 任务里，跨线程写入需要加锁）
private final class ThreadObservation: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Bool?

    func record(isMainThread: Bool) {
        lock.lock()
        value = isMainThread
        lock.unlock()
    }

    var isMainThread: Bool? {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}
