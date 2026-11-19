import Testing
import Foundation
import Crypto
@testable import TermFlow

// MARK: - 统一传输核心专项测试（TF-FMTS Phase 3）
//
// 覆盖任务独立性、目标冲突、暂停/恢复、取消清理、失败重试、调度器边界。
// 全部使用真实 SFTP-over-SSH 本地服务端，不用桩替代传输链路。

@MainActor
@Suite(.serialized)
struct TransferManagerTests {

    // MARK: - 夹具

    private func makeManager(maxConcurrent: Int = 3) -> TransferManager {
        TransferManager(scheduler: TransferScheduler(maxConcurrent: maxConcurrent),
                        quarantineStore: InMemoryQuarantineStore())
    }

    private func isTerminal(_ state: TransferJob.State) -> Bool {
        state == .done || state == .cancelled || state == .interrupted || state.isFailed
    }

    private func entry(_ name: String, size: UInt64, remotePath: String) -> RemoteEntry {
        RemoteEntry(name: name, longname: name, isDirectory: false, isSymlink: false,
                    size: size, permissions: 0o100644,
                    modificationDate: Date(), absolutePath: remotePath)
    }

    // MARK: - 基础正确性（内容 + SHA-256）

    @Test func 上传_内容与SHA256一致() async throws {
        let h = try await TransferHarness.make()
        defer { Task { await h.shutdown() } }
        let manager = makeManager()

        let payload = TransferFixtures.payload(bytes: 700_000)
        let local = h.localURL("up.bin")
        try TransferFixtures.write(payload, to: local)

        let ids = await manager.enqueueUpload(local: local, to: h.remoteRoot.path, session: h.session)
        #expect(ids.count == 1)
        guard let id = ids.first else { return }

        let state = await TransferWait.state(manager, id, is: isTerminal)
        #expect(state == .done, "上传未完成：\(String(describing: state))")

        let remote = URL(fileURLWithPath: h.remotePath("up.bin"))
        #expect(TransferFixtures.sha256(remote) == TransferFixtures.sha256(local),
                "远端内容与被上传文件不一致")
    }

    @Test func 下载_内容与SHA256一致() async throws {
        let h = try await TransferHarness.make()
        defer { Task { await h.shutdown() } }
        let manager = makeManager()

        let payload = TransferFixtures.payload(bytes: 700_000)
        try TransferFixtures.write(payload, to: URL(fileURLWithPath: h.remotePath("down.bin")))

        let ids = await manager.enqueueDownload(
            entries: [entry("down.bin", size: UInt64(payload.count), remotePath: h.remotePath("down.bin"))],
            to: h.localRoot,
            session: h.session
        )
        guard let id = ids.first else { Issue.record("未生成下载任务"); return }

        let state = await TransferWait.state(manager, id, is: isTerminal)
        #expect(state == .done, "下载未完成：\(String(describing: state))")
        #expect(TransferFixtures.sha256(h.localURL("down.bin"))
                == TransferFixtures.sha256(URL(fileURLWithPath: h.remotePath("down.bin"))),
                "本地内容与远端源不一致")
    }

    @Test func 上传_空文件与目录任务() async throws {
        let h = try await TransferHarness.make()
        defer { Task { await h.shutdown() } }
        let manager = makeManager()

        let empty = h.localURL("empty.bin")
        try TransferFixtures.write(Data(), to: empty)
        let ids = await manager.enqueueUpload(local: empty, to: h.remoteRoot.path, session: h.session)
        guard let emptyID = ids.first else { Issue.record("空文件任务未生成"); return }
        #expect(await TransferWait.state(manager, emptyID, is: isTerminal) == .done)
        #expect(FileManager.default.fileExists(atPath: h.remotePath("empty.bin")))

        // 空目录也应被创建（目录任务只建目录）
        let dir = h.localURL("emptydir")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dirIDs = await manager.enqueueUpload(local: dir, to: h.remoteRoot.path, session: h.session)
        guard let dirID = dirIDs.first else { Issue.record("目录任务未生成"); return }
        #expect(await TransferWait.state(manager, dirID, is: isTerminal) == .done)
        var isDir: ObjCBool = false
        #expect(FileManager.default.fileExists(atPath: h.remotePath("emptydir"), isDirectory: &isDir)
                && isDir.boolValue)
    }

    // MARK: - A. 任务独立性

    @Test func 同一会话两任务_取消其一另一正常完成() async throws {
        let h = try await TransferHarness.make(writeDelay: .milliseconds(6))
        defer { Task { await h.shutdown() } }
        let manager = makeManager()

        let payloadA = TransferFixtures.payload(bytes: 900_000, seed: 11)
        let payloadB = TransferFixtures.payload(bytes: 900_000, seed: 99)
        let fileA = h.localURL("a.bin"), fileB = h.localURL("b.bin")
        try TransferFixtures.write(payloadA, to: fileA)
        try TransferFixtures.write(payloadB, to: fileB)

        guard let idA = await manager.enqueueUpload(local: fileA, to: h.remoteRoot.path, session: h.session).first,
              let idB = await manager.enqueueUpload(local: fileB, to: h.remoteRoot.path, session: h.session).first
        else { Issue.record("任务未生成"); return }

        // 两任务都在跑时取消 A
        _ = await TransferWait.until { manager.job(idA)?.state == .running && manager.job(idB)?.state == .running }
        manager.cancel(idA)

        let stateA = await TransferWait.state(manager, idA, is: isTerminal)
        let stateB = await TransferWait.state(manager, idB, is: isTerminal)
        #expect(stateA == .cancelled, "A 应被取消：\(String(describing: stateA))")
        #expect(stateB == .done, "B 不应受 A 取消影响：\(String(describing: stateB))")
        #expect(TransferFixtures.sha256(URL(fileURLWithPath: h.remotePath("b.bin")))
                == TransferFixtures.sha256(fileB), "B 内容被破坏")
    }

    @Test func 不同会话并发任务_互不影响() async throws {
        let h1 = try await TransferHarness.make(writeDelay: .milliseconds(5))
        let h2 = try await TransferHarness.make(writeDelay: .milliseconds(5))
        defer { Task { await h1.shutdown(); await h2.shutdown() } }
        let manager = makeManager()

        let p1 = TransferFixtures.payload(bytes: 800_000, seed: 3)
        let p2 = TransferFixtures.payload(bytes: 800_000, seed: 5)
        try TransferFixtures.write(p1, to: h1.localURL("x.bin"))
        try TransferFixtures.write(p2, to: h2.localURL("y.bin"))

        guard let id1 = await manager.enqueueUpload(local: h1.localURL("x.bin"), to: h1.remoteRoot.path, session: h1.session).first,
              let id2 = await manager.enqueueUpload(local: h2.localURL("y.bin"), to: h2.remoteRoot.path, session: h2.session).first
        else { Issue.record("任务未生成"); return }

        _ = await TransferWait.until { manager.job(id1)?.state == .running && manager.job(id2)?.state == .running }
        manager.cancel(id1)

        #expect(await TransferWait.state(manager, id1, is: isTerminal) == .cancelled)
        #expect(await TransferWait.state(manager, id2, is: isTerminal) == .done)
        #expect(TransferFixtures.sha256(URL(fileURLWithPath: h2.remotePath("y.bin"))) != nil)
    }

    // MARK: - B. 目标路径冲突

    @Test func 同一目标重复提交_不会并发写同一文件() async throws {
        let h = try await TransferHarness.make(writeDelay: .milliseconds(5))
        defer { Task { await h.shutdown() } }
        let manager = makeManager()

        let payload = TransferFixtures.payload(bytes: 600_000, seed: 21)
        let local = h.localURL("dup.bin")
        try TransferFixtures.write(payload, to: local)

        guard let id1 = await manager.enqueueUpload(local: local, to: h.remoteRoot.path, session: h.session).first,
              let id2 = await manager.enqueueUpload(local: local, to: h.remoteRoot.path, session: h.session).first
        else { Issue.record("任务未生成"); return }

        var overlapped = false
        let deadline = Date().addingTimeInterval(8)
        while Date() < deadline {
            if manager.job(id1)?.state == .running, manager.job(id2)?.state == .running {
                overlapped = true
                break
            }
            if isTerminal(manager.job(id1)?.state ?? .queued),
               isTerminal(manager.job(id2)?.state ?? .queued) { break }
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(!overlapped, "同一目标路径的两个任务不应同时运行（同目标串行失效）")

        #expect(await TransferWait.state(manager, id1, is: isTerminal) == .done)
        #expect(await TransferWait.state(manager, id2, is: isTerminal) == .done)
        #expect(TransferFixtures.sha256(URL(fileURLWithPath: h.remotePath("dup.bin")))
                == TransferFixtures.sha256(local), "重复提交后目标内容不一致")
    }

    @Test func 同目录不同文件_可并行() async throws {
        let h = try await TransferHarness.make(writeDelay: .milliseconds(5))
        defer { Task { await h.shutdown() } }
        let manager = makeManager()

        var ids: [UUID] = []
        for index in 0..<3 {
            let payload = TransferFixtures.payload(bytes: 500_000, seed: UInt8(30 + index))
            let local = h.localURL("parallel-\(index).bin")
            try TransferFixtures.write(payload, to: local)
            if let id = await manager.enqueueUpload(local: local, to: h.remoteRoot.path, session: h.session).first {
                ids.append(id)
            }
        }
        #expect(ids.count == 3)

        var maxActive = 0
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            let active = ids.filter { manager.job($0)?.state == .running }.count
            maxActive = max(maxActive, active)
            if ids.allSatisfy({ isTerminal(manager.job($0)?.state ?? .queued) }) { break }
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(maxActive >= 2, "不同目标应能并行，实测最大并发 \(maxActive)")
        for id in ids { #expect(manager.job(id)?.state == .done) }
    }

    // MARK: - C. 暂停与恢复

    @Test func 暂停恢复_上传_字节与SHA一致() async throws {
        let h = try await TransferHarness.make(writeDelay: .milliseconds(8))
        defer { Task { await h.shutdown() } }
        let manager = makeManager()

        let payload = TransferFixtures.payload(bytes: 1_400_000, seed: 41)
        let local = h.localURL("pause-up.bin")
        try TransferFixtures.write(payload, to: local)

        guard let id = await manager.enqueueUpload(local: local, to: h.remoteRoot.path, session: h.session).first
        else { Issue.record("任务未生成"); return }

        _ = await TransferWait.until { (manager.job(id)?.transferredBytes ?? 0) > 100_000 }
        manager.pause(id)
        let pausedState = await TransferWait.state(manager, id, is: { $0 == .paused })
        #expect(pausedState == .paused, "应进入 paused：\(String(describing: pausedState))")

        guard let pausedJob = manager.job(id) else { return }
        let offset = pausedJob.transferredBytes
        #expect(offset > 0 && offset < UInt64(payload.count), "暂停点异常：\(offset)")

        // 底层写入必须停止：临时文件长度在等待期间不再变化
        let tempPath = pausedJob.tempPath ?? ""
        #expect(!tempPath.isEmpty)
        let size1 = FileManager.default.fileExists(atPath: tempPath)
            ? (try? FileManager.default.attributesOfItem(atPath: tempPath)[.size] as? UInt64) ?? nil : nil
        try? await Task.sleep(for: .milliseconds(250))
        let size2 = FileManager.default.fileExists(atPath: tempPath)
            ? (try? FileManager.default.attributesOfItem(atPath: tempPath)[.size] as? UInt64) ?? nil : nil
        #expect(size1 == size2, "暂停后远端仍在写入：\(String(describing: size1)) → \(String(describing: size2))")

        manager.resume(id)
        #expect(await TransferWait.state(manager, id, is: isTerminal) == .done)
        #expect(manager.job(id)?.resumeOffset ?? 0 > 0, "恢复应基于已传偏移续写")

        let remote = URL(fileURLWithPath: h.remotePath("pause-up.bin"))
        #expect(TransferFixtures.sha256(remote) == TransferFixtures.sha256(local),
                "恢复后内容不一致（可能存在重复或丢失）")
    }

    @Test func 暂停恢复_下载_字节与SHA一致() async throws {
        let h = try await TransferHarness.make(readDelay: .milliseconds(6))
        defer { Task { await h.shutdown() } }
        let manager = makeManager()

        let payload = TransferFixtures.payload(bytes: 1_200_000, seed: 43)
        try TransferFixtures.write(payload, to: URL(fileURLWithPath: h.remotePath("pause-down.bin")))

        guard let id = await manager.enqueueDownload(
            entries: [entry("pause-down.bin", size: UInt64(payload.count),
                            remotePath: h.remotePath("pause-down.bin"))],
            to: h.localRoot, session: h.session).first
        else { Issue.record("任务未生成"); return }

        _ = await TransferWait.until { (manager.job(id)?.transferredBytes ?? 0) > 100_000 }
        manager.pause(id)
        #expect(await TransferWait.state(manager, id, is: { $0 == .paused }) == .paused)
        guard let offset = manager.job(id)?.transferredBytes, offset > 0 else {
            Issue.record("暂停偏移为 0"); return
        }

        manager.resume(id)
        #expect(await TransferWait.state(manager, id, is: isTerminal) == .done)
        #expect(TransferFixtures.sha256(h.localURL("pause-down.bin"))
                == TransferFixtures.sha256(URL(fileURLWithPath: h.remotePath("pause-down.bin"))),
                "恢复后本地内容与远端不一致")
    }

    @Test func 暂停后源文件变化_恢复时从头重传而非拼接() async throws {
        let h = try await TransferHarness.make(writeDelay: .milliseconds(8))
        defer { Task { await h.shutdown() } }
        let manager = makeManager()

        let original = TransferFixtures.payload(bytes: 900_000, seed: 51)
        let local = h.localURL("mutate.bin")
        try TransferFixtures.write(original, to: local)

        guard let id = await manager.enqueueUpload(local: local, to: h.remoteRoot.path, session: h.session).first
        else { Issue.record("任务未生成"); return }

        _ = await TransferWait.until { (manager.job(id)?.transferredBytes ?? 0) > 60_000 }
        manager.pause(id)
        #expect(await TransferWait.state(manager, id, is: { $0 == .paused }) == .paused)

        // 暂停期间修改源文件（大小与 mtime 都变）
        let mutated = TransferFixtures.payload(bytes: 900_000, seed: 52)
        try TransferFixtures.write(mutated, to: local)

        manager.resume(id)
        #expect(await TransferWait.state(manager, id, is: isTerminal) == .done)
        #expect(manager.job(id)?.resumeOffset == 0, "源已变化时必须放弃续传偏移")
        #expect(TransferFixtures.sha256(URL(fileURLWithPath: h.remotePath("mutate.bin")))
                == TransferFixtures.sha256(local), "源变化后重传内容应与新源一致")
    }

    // MARK: - D. 取消

    @Test func 取消_停止传输并清理临时文件() async throws {
        let h = try await TransferHarness.make(writeDelay: .milliseconds(8))
        defer { Task { await h.shutdown() } }
        let manager = makeManager()

        let payload = TransferFixtures.payload(bytes: 1_500_000, seed: 61)
        let local = h.localURL("cancel-up.bin")
        try TransferFixtures.write(payload, to: local)

        guard let id = await manager.enqueueUpload(local: local, to: h.remoteRoot.path, session: h.session).first
        else { Issue.record("任务未生成"); return }

        _ = await TransferWait.until { (manager.job(id)?.transferredBytes ?? 0) > 80_000 }
        let temp = manager.job(id)?.tempPath
        manager.cancel(id)

        #expect(await TransferWait.state(manager, id, is: isTerminal) == .cancelled)
        #expect(manager.job(id)?.transferredBytes ?? .max < UInt64(payload.count), "取消后不应标记为已完成")

        if let temp {
            let gone = await TransferWait.until(timeout: 5) {
                !FileManager.default.fileExists(atPath: temp)
            }
            #expect(gone, "取消后远端临时文件未清理：\(temp)")
        }
        // 目标文件不应出现半截内容
        #expect(!FileManager.default.fileExists(atPath: h.remotePath("cancel-up.bin")))
    }

    /// 排队阶段的取消只改状态、不会 cancel worker（worker 还没开始读块），
    /// 若执行前不复查状态，已取消的任务会在放行后照常跑完并被写成 done。
    @Test func 排队中取消_任务不得继续执行() async throws {
        let h = try await TransferHarness.make(writeDelay: .milliseconds(4))
        defer { Task { await h.shutdown() } }
        let manager = makeManager(maxConcurrent: 1)

        let blocking = TransferFixtures.payload(bytes: 1_200_000, seed: 71)
        let localA = h.localURL("blocking.bin")
        try TransferFixtures.write(blocking, to: localA)
        guard let aID = await manager.enqueueUpload(local: localA, to: h.remoteRoot.path, session: h.session).first
        else { Issue.record("A 未生成"); return }

        let small = TransferFixtures.payload(bytes: 200_000, seed: 72)
        let localB = h.localURL("queued.bin")
        try TransferFixtures.write(small, to: localB)
        guard let bID = await manager.enqueueUpload(local: localB, to: h.remoteRoot.path, session: h.session).first
        else { Issue.record("B 未生成"); return }

        // 并发上限 1，A 在跑 → B 一定还没开始
        #expect(manager.job(bID)?.state == .queued, "B 应处于排队态：\(String(describing: manager.job(bID)?.state))")
        manager.cancel(bID)
        #expect(manager.job(bID)?.state == .cancelled)

        #expect(await TransferWait.state(manager, aID, is: isTerminal) == .done, "A 应正常完成")

        // 给「若被误执行就会落盘」的窗口：B 必须仍是已取消，且不产出目标文件
        try? await Task.sleep(for: .milliseconds(300))
        #expect(manager.job(bID)?.state == .cancelled,
                "排队中取消的任务又被执行了：\(String(describing: manager.job(bID)?.state))")
        #expect(!FileManager.default.fileExists(atPath: h.remotePath("queued.bin")),
                "已取消任务不应产出目标文件")
    }

    @Test func 取消后重试_可正常完成() async throws {
        let h = try await TransferHarness.make(writeDelay: .milliseconds(6))
        defer { Task { await h.shutdown() } }
        let manager = makeManager()

        let payload = TransferFixtures.payload(bytes: 800_000, seed: 63)
        let local = h.localURL("retry.bin")
        try TransferFixtures.write(payload, to: local)

        guard let id = await manager.enqueueUpload(local: local, to: h.remoteRoot.path, session: h.session).first
        else { Issue.record("任务未生成"); return }

        _ = await TransferWait.until { (manager.job(id)?.transferredBytes ?? 0) > 50_000 }
        manager.cancel(id)
        #expect(await TransferWait.state(manager, id, is: isTerminal) == .cancelled)

        manager.retry(id)
        #expect(await TransferWait.state(manager, id, is: isTerminal) == .done)
        #expect(manager.job(id)?.retryCount == 1)
        #expect(TransferFixtures.sha256(URL(fileURLWithPath: h.remotePath("retry.bin")))
                == TransferFixtures.sha256(local))
    }

    @Test func 下载源不存在_进入failed且不留目标文件() async throws {
        let h = try await TransferHarness.make()
        defer { Task { await h.shutdown() } }
        let manager = makeManager()
        // 服务端对缺失路径的处理在不同实现下可能是「返回空属性」或「关连接不响应」，
        // 统一由端点超时兜底（此处调小以便快速验证）
        manager.operationTimeout = 2

        guard let id = await manager.enqueueDownload(
            entries: [entry("nope.bin", size: 1024, remotePath: h.remotePath("nope.bin"))],
            to: h.localRoot, session: h.session).first
        else { Issue.record("任务未生成"); return }

        let state = await TransferWait.state(manager, id, is: isTerminal)
        #expect(state?.isFailed == true, "应为 failed：\(String(describing: state))")
        #expect(!FileManager.default.fileExists(atPath: h.localURL("nope.bin").path),
                "失败后不应留下目标文件")
    }

    // MARK: - 调度器边界

    @Test func 调度器_并发上限与FIFO() async throws {
        let scheduler = TransferScheduler(maxConcurrent: 2)
        let a = UUID(), b = UUID(), c = UUID()

        #expect(await scheduler.acquire(jobID: a, targetKey: "/x/a") == true)
        #expect(await scheduler.acquire(jobID: b, targetKey: "/x/b") == true)
        #expect(await scheduler.waitingCount() == 0)

        async let third = scheduler.acquire(jobID: c, targetKey: "/x/c")
        try? await Task.sleep(for: .milliseconds(80))
        #expect(await scheduler.activeCount() == 2, "并发上限未生效")
        #expect(await scheduler.waitingCount() == 1)

        await scheduler.release(jobID: a)
        #expect(await third == true, "释放许可后等待者应放行")
        await scheduler.release(jobID: b)
        await scheduler.release(jobID: c)
        #expect(await scheduler.activeCount() == 0)
    }

    @Test func 调度器_同目标串行() async throws {
        let scheduler = TransferScheduler(maxConcurrent: 4)
        let a = UUID(), b = UUID()

        #expect(await scheduler.acquire(jobID: a, targetKey: "/same/file") == true)
        async let second = scheduler.acquire(jobID: b, targetKey: "/same/file")
        try? await Task.sleep(for: .milliseconds(120))
        #expect(await scheduler.activeCount() == 1, "同目标不应并发放行")

        await scheduler.release(jobID: a)
        #expect(await second == true)
        await scheduler.release(jobID: b)
    }

    @Test func 调度器_取消排队不泄漏许可() async throws {
        let scheduler = TransferScheduler(maxConcurrent: 1)
        let holder = UUID(), waiter = UUID()
        #expect(await scheduler.acquire(jobID: holder, targetKey: "/d/1") == true)

        let task = Task { await scheduler.acquire(jobID: waiter, targetKey: "/d/2") }
        try? await Task.sleep(for: .milliseconds(80))
        #expect(await scheduler.waitingCount() == 1)
        task.cancel()
        #expect(await task.value == false)
        #expect(await scheduler.waitingCount() == 0, "取消后排队项必须移除")

        await scheduler.release(jobID: holder)
        #expect(await scheduler.activeCount() == 0)
    }

    // MARK: - 生命周期

    @Test func 应用退出_运行中任务标记interrupted并停止写入() async throws {
        let h = try await TransferHarness.make(writeDelay: .milliseconds(8))
        defer { Task { await h.shutdown() } }
        let manager = makeManager()

        let payload = TransferFixtures.payload(bytes: 1_200_000, seed: 71)
        let local = h.localURL("shutdown.bin")
        try TransferFixtures.write(payload, to: local)

        guard let id = await manager.enqueueUpload(local: local, to: h.remoteRoot.path, session: h.session).first
        else { Issue.record("任务未生成"); return }
        _ = await TransferWait.until { (manager.job(id)?.transferredBytes ?? 0) > 60_000 }

        manager.shutdown()
        _ = await TransferWait.until(timeout: 5) { manager.job(id)?.state == .interrupted }
        #expect(manager.job(id)?.state == .interrupted)
        #expect(manager.job(id)?.state != .done)
    }
}
