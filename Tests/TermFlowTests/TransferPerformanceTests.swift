import Testing
import Foundation
import Crypto
@testable import TermFlow

// MARK: - 性能基线与稳定性专项（TF-FMTS Phase 6-E）
//
// 说明：这里的吞吐是本机回环（mock SFTP-over-SSH 服务端 + 本地文件系统）的
// **上限参考值**，用于回答两个问题：
//   1. 32KB 读块在当前实现下是否可用（不是几百 KB/s 的病态值）；
//   2. 改动是否让它退化。
// 它不代表真实网络吞吐——真实链路由带宽/延迟主导，不在单元测试里模拟。

@MainActor
@Suite(.serialized)
struct TransferPerformanceTests {

    private func makeManager(maxConcurrent: Int = 3) -> TransferManager {
        TransferManager(scheduler: TransferScheduler(maxConcurrent: maxConcurrent),
                        quarantineStore: InMemoryQuarantineStore())
    }

    private func isTerminal(_ state: TransferJob.State) -> Bool {
        state == .done || state == .cancelled || state == .interrupted || state.isFailed
    }

    private func measure(_ label: String, _ body: () async -> Void) async -> Double {
        let start = Date()
        await body()
        let elapsed = Date().timeIntervalSince(start)
        NSLog("TFPERF \(label): \(String(format: "%.3f", elapsed))s")
        return elapsed
    }

    private func mbPerSecond(bytes: Int, seconds: Double) -> Double {
        guard seconds > 0 else { return 0 }
        return Double(bytes) / 1024 / 1024 / seconds
    }

    @Test func 基线_单任务上传8MB() async throws {
        let h = try await TransferHarness.make()
        defer { Task { await h.shutdown() } }
        let manager = makeManager()

        let size = 8 * 1024 * 1024
        let payload = TransferFixtures.payload(bytes: size)
        let local = h.localURL("perf-up.bin")
        try TransferFixtures.write(payload, to: local)

        var state: TransferJob.State?
        let elapsed = await measure("upload-8MB") {
            let id = await manager.enqueueUpload(local: local, to: h.remoteRoot.path, session: h.session).first!
            state = await TransferWait.state(manager, id, timeout: 120, is: isTerminal)
        }

        #expect(state == .done, "上传未完成：\(String(describing: state))")
        let remote = URL(fileURLWithPath: h.remotePath("perf-up.bin"))
        #expect(TransferFixtures.sha256(remote) == TransferFixtures.sha256(local))

        let throughput = mbPerSecond(bytes: size, seconds: elapsed)
        NSLog("TFPERF upload-8MB throughput: \(String(format: "%.2f", throughput)) MB/s (chunk=32KB)")
        #expect(throughput > 0.5, "回环上传吞吐异常低：\(throughput) MB/s")
    }

    @Test func 基线_单任务下载8MB() async throws {
        let h = try await TransferHarness.make()
        defer { Task { await h.shutdown() } }
        let manager = makeManager()

        let size = 8 * 1024 * 1024
        let payload = TransferFixtures.payload(bytes: size, seed: 11)
        try TransferFixtures.write(payload, to: URL(fileURLWithPath: h.remotePath("perf-down.bin")))

        let entry = RemoteEntry(name: "perf-down.bin", longname: "perf-down.bin",
                                isDirectory: false, isSymlink: false, size: UInt64(size),
                                permissions: 0o100644, modificationDate: Date(),
                                absolutePath: h.remotePath("perf-down.bin"))

        var state: TransferJob.State?
        let elapsed = await measure("download-8MB") {
            let ids = await manager.enqueueDownload(entries: [entry],
                                                    to: h.localRoot,
                                                    session: h.session)
            state = await TransferWait.state(manager, ids.first!, timeout: 120, is: isTerminal)
        }

        #expect(state == .done, "下载未完成：\(String(describing: state))")
        let local = h.localURL("perf-down.bin")
        #expect(TransferFixtures.sha256(local) == TransferFixtures.sha256(URL(fileURLWithPath: h.remotePath("perf-down.bin"))))

        let throughput = mbPerSecond(bytes: size, seconds: elapsed)
        NSLog("TFPERF download-8MB throughput: \(String(format: "%.2f", throughput)) MB/s (chunk=32KB)")
        #expect(throughput > 0.5, "回环下载吞吐异常低：\(throughput) MB/s")
    }

    @Test func 基线_多任务并发吞吐() async throws {
        let h = try await TransferHarness.make()
        defer { Task { await h.shutdown() } }
        let manager = makeManager(maxConcurrent: 4)

        let perFile = 2 * 1024 * 1024
        var entries: [RemoteEntry] = []
        for index in 0..<4 {
            let name = "multi-\(index).bin"
            let payload = TransferFixtures.payload(bytes: perFile, seed: UInt8(index + 1))
            try TransferFixtures.write(payload, to: URL(fileURLWithPath: h.remotePath(name)))
            entries.append(RemoteEntry(name: name, longname: name, isDirectory: false,
                                       isSymlink: false, size: UInt64(perFile),
                                       permissions: 0o100644, modificationDate: Date(),
                                       absolutePath: h.remotePath(name)))
        }

        var states: [TransferJob.State?] = []
        let elapsed = await measure("download-4x2MB") {
            let ids = await manager.enqueueDownload(entries: entries,
                                                    to: h.localRoot,
                                                    session: h.session)
            for id in ids {
                states.append(await TransferWait.state(manager, id, timeout: 120, is: isTerminal))
            }
        }

        #expect(states.allSatisfy { $0 == .done }, "并发任务未全部完成：\(states)")
        for entry in entries {
            let local = h.localURL(entry.name)
            #expect(TransferFixtures.sha256(local) == TransferFixtures.sha256(URL(fileURLWithPath: entry.absolutePath)))
        }
        let throughput = mbPerSecond(bytes: perFile * entries.count, seconds: elapsed)
        NSLog("TFPERF download-4x2MB throughput: \(String(format: "%.2f", throughput)) MB/s")
        #expect(throughput > 0.5)
    }

    // MARK: - 超时与隔离

    @Test func 超时_许可释放且同目标被隔离() async throws {
        // 服务端每次 read 停 1s → 0.2s 超时必然触发
        let h = try await TransferHarness.make(readDelay: .milliseconds(1000))
        defer { Task { await h.shutdown() } }
        let manager = makeManager()
        manager.operationTimeout = 0.2

        let size = 256 * 1024
        try TransferFixtures.write(TransferFixtures.payload(bytes: size),
                                   to: URL(fileURLWithPath: h.remotePath("slow.bin")))
        let entry = RemoteEntry(name: "slow.bin", longname: "slow.bin", isDirectory: false,
                                isSymlink: false, size: UInt64(size), permissions: 0o100644,
                                modificationDate: Date(), absolutePath: h.remotePath("slow.bin"))

        let ids = await manager.enqueueDownload(entries: [entry], to: h.localRoot, session: h.session)
        guard let id = ids.first else { return }
        let state = await TransferWait.state(manager, id, timeout: 30, is: isTerminal)
        if case .failed(let message) = state {
            #expect(message.contains("超时") || message.lowercased().contains("timeout"),
                    "应报超时，实际：\(message)")
        } else {
            Issue.record("期望超时失败，实际 \(String(describing: state))")
        }

        // 1) 调度许可必须归还，否则整条队列被一个坏目标拖死
        let snapshot = await manager.schedulerSnapshot()
        #expect(snapshot.active == 0, "超时后许可未释放：active=\(snapshot.active)")

        // 2) 同一目标被隔离：再次提交不会真的写（不会与仍在飞的请求交错）
        let targetKey = manager.job(id)?.targetPath ?? ""
        #expect(manager.isQuarantined(targetKey: entry.absolutePath) || manager.isQuarantined(targetKey: targetKey),
                "超时目标必须被隔离")

        let second = await manager.enqueueDownload(entries: [entry], to: h.localRoot, session: h.session)
        guard let secondID = second.first else { return }
        let secondState = await TransferWait.state(manager, secondID, timeout: 10, is: isTerminal)
        if case .failed(let message) = secondState {
            #expect(message.contains("隔离") || message.contains("超时"),
                    "第二次提交应被隔离拦下，实际：\(message)")
        } else {
            Issue.record("隔离失效，第二次任务状态：\(String(describing: secondState))")
        }

        // 3) 没有「新连接」证据时拒绝解除；重连（代号前进）后才允许（D-3）
        let record = try #require(manager.quarantines.first)
        #expect(manager.releaseQuarantine(record.id, session: h.session) != nil,
                "同一条连接不得解除隔离")
        h.session.disconnect()
        let reconnected = try await h.reconnect()
        defer { reconnected.disconnect() }
        #expect(manager.releaseQuarantine(record.id, session: reconnected) == nil)
        #expect(!manager.isQuarantined(targetKey: entry.absolutePath))
    }

    // MARK: - 数据完整性

    @Test func 空文件上传下载往返() async throws {
        let h = try await TransferHarness.make()
        defer { Task { await h.shutdown() } }
        let manager = makeManager()

        let local = h.localURL("empty.txt")
        try TransferFixtures.write(Data(), to: local)

        let upID = await manager.enqueueUpload(local: local, to: h.remoteRoot.path, session: h.session).first!
        let upState = await TransferWait.state(manager, upID, is: isTerminal)
        #expect(upState == .done, "空文件上传失败：\(String(describing: upState))")

        let remoteURL = URL(fileURLWithPath: h.remotePath("empty.txt"))
        #expect(FileManager.default.fileExists(atPath: remoteURL.path))
        #expect((try? Data(contentsOf: remoteURL))?.isEmpty == true)

        let entry = RemoteEntry(name: "empty.txt", longname: "empty.txt", isDirectory: false,
                                isSymlink: false, size: 0, permissions: 0o100644,
                                modificationDate: Date(), absolutePath: remoteURL.path)
        let downIDs = await manager.enqueueDownload(entries: [entry], to: h.localRoot, session: h.session)
        let downState = await TransferWait.state(manager, downIDs.first!, is: isTerminal)
        #expect(downState == .done, "空文件下载失败：\(String(describing: downState))")
        #expect((try? Data(contentsOf: h.localURL("empty.txt")))?.isEmpty == true)
    }

    @Test func 取消后远端不残留临时文件() async throws {
        // 写入放慢，保证能在中途取消
        let h = try await TransferHarness.make(writeDelay: .milliseconds(40))
        defer { Task { await h.shutdown() } }
        let manager = makeManager()

        let size = 2 * 1024 * 1024
        let local = h.localURL("cancel-me.bin")
        try TransferFixtures.write(TransferFixtures.payload(bytes: size), to: local)

        let id = await manager.enqueueUpload(local: local, to: h.remoteRoot.path, session: h.session).first!
        _ = await TransferWait.until(timeout: 10) {
            manager.job(id)?.transferredBytes ?? 0 > 0
        }
        manager.cancel(id)
        let state = await TransferWait.state(manager, id, timeout: 20, is: isTerminal)
        #expect(state == .cancelled, "取消后状态应为 cancelled，实际 \(String(describing: state))")

        // discardTemp 对远端删除是 fire-and-forget Task，删除请求与断言存在竞速：
        // 轮询等待删除落地（上限 10s），而不是假定同步完成
        let cleared = await TransferWait.until(timeout: 10) {
            let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: h.remoteRoot.path))?
                .filter { $0.contains(".termflow-part-") } ?? []
            return leftovers.isEmpty
        }
        let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: h.remoteRoot.path))?
            .filter { $0.contains(".termflow-part-") } ?? []
        #expect(cleared, "取消后不得残留临时文件：\(leftovers)")

        let target = URL(fileURLWithPath: h.remotePath("cancel-me.bin"))
        #expect(!FileManager.default.fileExists(atPath: target.path),
                "取消后不得留下半截目标文件")
    }
}
