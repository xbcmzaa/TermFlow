import Foundation
import Testing
@testable import TermFlow

// MARK: - Phase 7-3 / D-8、D-9

@Suite("拖出取消与目录列举并发（D-8 / D-9）", .serialized)
@MainActor
struct DragOutAndListConcurrencyTests {

    private func isTerminal(_ state: TransferJob.State) -> Bool {
        state == .done || state == .cancelled || state == .interrupted || state.isFailed
    }

    private func entry(_ h: TransferHarness, _ name: String, size: Int = 64 * 1024) -> RemoteEntry {
        let path = h.remotePath(name)
        try? TransferFixtures.write(TransferFixtures.payload(bytes: size), to: URL(fileURLWithPath: path))
        return RemoteEntry(name: name, longname: name, isDirectory: false, isSymlink: false,
                           size: UInt64(size), permissions: 0o100644,
                           modificationDate: Date(), absolutePath: path)
    }

    // MARK: - D-8：Finder 取消拖拽

    @Test func 取消拖出会撤销已提交任务() async throws {
        let h = try await TransferHarness.make(readDelay: .milliseconds(300))
        defer { Task { await h.shutdown() } }
        // 用独立实例而不是 .shared：并行跑其它套件时，别人对单例调用 shutdown()
        // 会把本用例的取消误判成 interrupted（跨套件全局状态污染）。
        let manager = TransferManager(scheduler: TransferScheduler(maxConcurrent: 4),
                                      quarantineStore: InMemoryQuarantineStore())
        defer { Task { await manager.shutdown() } }

        let item = entry(h, "drag.bin", size: 512 * 1024)
        let operation = DragOutOperation(manager: manager)

        let task = Task { @MainActor () -> Error? in
            do {
                _ = try await RemoteDragOutService.shared.materialize(entry: item,
                                                                       session: h.session,
                                                                       operation: operation,
                                                                       manager: manager)
                return nil
            } catch {
                return error
            }
        }

        // 等任务真正入队（并且已经在跑）再取消拖拽
        let started = await TransferWait.until(timeout: 10) {
            !operation.jobIDs.isEmpty
        }
        #expect(started, "拖出应先把任务交给队列（不允许绕过队列直连下载）")
        let jobID = try #require(operation.jobIDs.first)

        operation.cancel()
        let error = await task.value
        #expect(error is RemoteDragOutService.DragOutError, "取消后应抛 cancelled：\(String(describing: error))")

        let state = await TransferWait.state(manager, jobID, timeout: 20, is: isTerminal)
        #expect(state == .cancelled, "拖拽取消后任务必须被撤销，实际 \(String(describing: state))")
    }

    @Test func 取消拖出不影响其他来源的任务() async throws {
        let h = try await TransferHarness.make(readDelay: .milliseconds(120))
        defer { Task { await h.shutdown() } }
        let manager = TransferManager(scheduler: TransferScheduler(maxConcurrent: 4),
                                      quarantineStore: InMemoryQuarantineStore())
        defer { Task { await manager.shutdown() } }

        // 另一个来源提交的独立任务（模拟用户在传输中心/另一面板点的下载）
        let other = entry(h, "other.bin", size: 128 * 1024)
        let otherIDs = await manager.enqueueDownload(entries: [other],
                                                     to: h.localRoot.appendingPathComponent("other"),
                                                     session: h.session)
        let otherID = try #require(otherIDs.first)

        let item = entry(h, "drag2.bin", size: 512 * 1024)
        let operation = DragOutOperation(manager: manager)
        let task = Task { @MainActor () -> Error? in
            do {
                _ = try await RemoteDragOutService.shared.materialize(entry: item,
                                                                       session: h.session,
                                                                       operation: operation,
                                                                       manager: manager)
                return nil
            } catch {
                return error
            }
        }
        _ = await TransferWait.until(timeout: 10) { !operation.jobIDs.isEmpty }
        operation.cancel()
        _ = await task.value

        let otherState = await TransferWait.state(manager, otherID, timeout: 60, is: isTerminal)
        #expect(otherState == .done, "拖拽取消只应撤销本次拖拽的任务，实际 \(String(describing: otherState))")
    }

    // MARK: - D-9：目录列举并发

    @Test func 在途列举期间切换目录_新请求不被丢弃() async throws {
        let h = try await TransferHarness.make(listDelay: .milliseconds(250))
        defer { Task { await h.shutdown() } }
        let dirA = h.remoteRoot.appendingPathComponent("A", isDirectory: true)
        let dirB = h.remoteRoot.appendingPathComponent("B", isDirectory: true)
        try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)
        try Data("a".utf8).write(to: dirA.appendingPathComponent("in-a.txt"))
        try Data("b".utf8).write(to: dirB.appendingPathComponent("in-b.txt"))

        h.session.list(dirA.path)
        // 在 A 的列举尚未返回时切到 B
        try? await Task.sleep(for: .milliseconds(60))
        #expect(h.session.listing, "此时 A 的列举应在途")
        h.session.list(dirB.path)

        let settled = await TransferWait.until(timeout: 10) {
            !h.session.listing && h.session.currentPath == dirB.path
        }
        #expect(settled, "切换目录的请求被丢弃了（当前 \(h.session.currentPath)）")
        #expect(h.session.entries.contains { $0.name == "in-b.txt" })
        #expect(!h.session.entries.contains { $0.name == "in-a.txt" }, "旧目录的结果不得落到新目录上")
    }

    @Test func 同目录重复刷新被合并() async throws {
        let h = try await TransferHarness.make(listDelay: .milliseconds(200))
        defer { Task { await h.shutdown() } }
        let dir = h.remoteRoot.appendingPathComponent("C", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("c".utf8).write(to: dir.appendingPathComponent("in-c.txt"))

        // 先等连接时的初始列举落定，否则它可能计入「刷新次数」的差值里
        _ = await TransferWait.until(timeout: 10) { !h.session.listing }
        // TF-SFTP-DIRECTORY-PREFETCH：该目录可能已被「可见区域预加载」读取。
        // 先等预加载收尾再失效缓存，确保本用例测的是**无缓存时**同目录重复刷新合并。
        await DirectoryPrefetchScheduler.shared.drain(timeout: 10)
        RemoteDirectoryCache.shared.invalidate(sessionID: h.session.id, path: dir.path)
        DirectoryPrefetchScheduler.shared.cancel(h.session, path: dir.path)
        let before = h.faults.callCount(.list)
        h.session.list(dir.path)
        h.session.list(dir.path)
        h.session.list(dir.path)
        let settled = await TransferWait.until(timeout: 10) { !h.session.listing }
        #expect(settled)
        let calls = h.faults.callCount(.list) - before
        #expect(calls == 1, "同目录的三次刷新应合并为一次列举，实际 \(calls) 次")
        #expect(h.session.entries.contains { $0.name == "in-c.txt" })
    }

    @Test func 旧请求晚到不覆盖新目录() async throws {
        let h = try await TransferHarness.make(listDelay: .milliseconds(150))
        defer { Task { await h.shutdown() } }
        let dirA = h.remoteRoot.appendingPathComponent("slowA", isDirectory: true)
        let dirB = h.remoteRoot.appendingPathComponent("fastB", isDirectory: true)
        try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)
        try Data("a".utf8).write(to: dirA.appendingPathComponent("only-a.txt"))
        try Data("b".utf8).write(to: dirB.appendingPathComponent("only-b.txt"))

        h.session.list(dirA.path)
        h.session.list(dirB.path)   // 立刻切走
        _ = await TransferWait.until(timeout: 10) { !h.session.listing && h.session.currentPath == dirB.path }
        // 再等一段时间，给 A 的迟到结果机会去覆盖（它不应该）
        try? await Task.sleep(for: .milliseconds(400))
        #expect(h.session.currentPath == dirB.path)
        #expect(h.session.entries.contains { $0.name == "only-b.txt" })
        #expect(!h.session.entries.contains { $0.name == "only-a.txt" })
    }
}
