import Foundation
import Testing
@testable import TermFlow

// MARK: - Phase 7-2 / D-3：目标隔离的生命周期
//
// 需要证明的七件事：
//  1. 超时任务进入隔离，且记录字段完整（目标/服务器/路径/任务/会话/原因）
//  2. 不同目标仍可传输
//  3. 同目标新任务被阻止
//  4. 重连（同一连接）不能解除隔离
//  5. 新连接建立后可以解除，解除后新任务正常
//  6. 不同服务器的同名路径不会互相误隔离
//  7. 重启后隔离仍然生效（不能被无条件遗忘）

@Suite("传输目标隔离（D-3）", .serialized)
@MainActor
struct TransferQuarantineTests {

    private func isTerminal(_ state: TransferJob.State) -> Bool {
        state == .done || state == .cancelled || state == .interrupted || state.isFailed
    }

    private func slowEntry(_ h: TransferHarness, name: String, size: Int) -> RemoteEntry {
        let path = h.remotePath(name)
        try? TransferFixtures.write(TransferFixtures.payload(bytes: size), to: URL(fileURLWithPath: path))
        return RemoteEntry(name: name, longname: name, isDirectory: false, isSymlink: false,
                           size: UInt64(size), permissions: 0o100644,
                           modificationDate: Date(), absolutePath: path)
    }

    /// 制造一次真实的超时：服务端每次 read 停 1s，超时设 0.2s
    private func triggerTimeout(_ manager: TransferManager, harness: TransferHarness,
                                name: String = "slow.bin") async -> UUID? {
        let entry = slowEntry(harness, name: name, size: 256 * 1024)
        let ids = await manager.enqueueDownload(entries: [entry], to: harness.localRoot, session: harness.session)
        guard let id = ids.first else { return nil }
        _ = await TransferWait.state(manager, id, timeout: 40, is: isTerminal)
        return id
    }

    @Test func 超时后生成完整隔离记录() async throws {
        let h = try await TransferHarness.make(readDelay: .milliseconds(1000))
        defer { Task { await h.shutdown() } }
        let manager = TransferManager(scheduler: TransferScheduler(maxConcurrent: 2),
                                      quarantineStore: InMemoryQuarantineStore())
        manager.operationTimeout = 0.2

        guard let id = try await triggerTimeoutAsync(manager, harness: h) else {
            Issue.record("未生成任务"); return
        }

        #expect(manager.quarantines.count == 1, "超时后应产生一条隔离记录")
        guard let record = manager.quarantines.first else { return }
        #expect(record.jobID == id)
        #expect(record.host == "127.0.0.1")
        #expect(record.port == h.port)
        #expect(record.username == "tester")
        #expect(record.path.hasSuffix("slow.bin"))
        #expect(record.reason.contains("无响应"))
        #expect(record.sessionConfigID == h.session.config.id)
        #expect(record.connectionGeneration == h.session.connectionGeneration)
        #expect(record.restoredFromPreviousRun == false)
        // 下载目标在本地，目标键就是本地路径；服务器身份由 host/port/sessionConfigID 承担
        #expect(record.targetKey == h.localRoot.appendingPathComponent("slow.bin").path)
        #expect(manager.isQuarantined(targetKey: record.targetKey))
    }

    @Test func 同目标被阻止_其他目标可继续() async throws {
        let h = try await TransferHarness.make(readDelay: .milliseconds(1000))
        defer { Task { await h.shutdown() } }
        let manager = TransferManager(scheduler: TransferScheduler(maxConcurrent: 2),
                                      quarantineStore: InMemoryQuarantineStore())
        manager.operationTimeout = 0.2

        let timedOut = try await triggerTimeoutAsync(manager, harness: h)
        let record = try #require(manager.quarantines.first)

        // 同目标：立即失败，且不产生新的写入
        let again = await manager.enqueueDownload(entries: [slowEntry(h, name: "slow.bin", size: 1024)],
                                                  to: h.localRoot, session: h.session)
        let retryID = try #require(again.first)
        let state = await TransferWait.state(manager, retryID, timeout: 10, is: isTerminal)
        if case .failed(let message) = state {
            #expect(message.contains("隔离") || message.contains("阻止并发写入"), "实际：\(message)")
        } else {
            Issue.record("同目标应被阻止，实际 \(String(describing: state))")
        }
        #expect(manager.quarantines.count == 1)
        _ = timedOut

        // 不同目标：换一台正常速度的服务器，必须能正常完成
        let fast = try await TransferHarness.make()
        defer { Task { await fast.shutdown() } }
        let fastPath = fast.remotePath("fast.bin")
        try TransferFixtures.write(TransferFixtures.payload(bytes: 64 * 1024), to: URL(fileURLWithPath: fastPath))
        let fastEntry = RemoteEntry(name: "fast.bin", longname: "fast.bin", isDirectory: false,
                                    isSymlink: false, size: 64 * 1024, permissions: 0o100644,
                                    modificationDate: Date(), absolutePath: fastPath)
        let fastIDs = await manager.enqueueDownload(entries: [fastEntry],
                                                    to: fast.localRoot, session: fast.session)
        let fastID = try #require(fastIDs.first)
        #expect(await TransferWait.state(manager, fastID, timeout: 30, is: isTerminal) == .done,
                "隔离一个目标不应影响其他目标的传输")
        #expect(manager.quarantines.count == 1, "只有超时目标被隔离")
        #expect(manager.quarantines.contains { $0.path.hasSuffix("fast.bin") } == false)
        _ = record
    }

    @Test func 同一连接不能解除隔离() async throws {
        let h = try await TransferHarness.make(readDelay: .milliseconds(1000))
        defer { Task { await h.shutdown() } }
        let manager = TransferManager(scheduler: TransferScheduler(maxConcurrent: 2),
                                      quarantineStore: InMemoryQuarantineStore())
        manager.operationTimeout = 0.2
        _ = try await triggerTimeoutAsync(manager, harness: h)
        let record = try #require(manager.quarantines.first)

        // 目标已存在且 connected，但代号没有前进 → 拒绝
        let refusal = manager.releaseQuarantine(record.id, session: h.session)
        #expect(refusal != nil, "没有新连接证据时不得解除")
        #expect(refusal?.contains("仍是触发超时的那条连接") == true, "实际：\(String(describing: refusal))")
        #expect(manager.quarantines.count == 1)
    }

    @Test func 无会话不能解除隔离() async throws {
        let h = try await TransferHarness.make(readDelay: .milliseconds(1000))
        defer { Task { await h.shutdown() } }
        let manager = TransferManager(scheduler: TransferScheduler(maxConcurrent: 2),
                                      quarantineStore: InMemoryQuarantineStore())
        manager.operationTimeout = 0.2
        _ = try await triggerTimeoutAsync(manager, harness: h)
        let record = try #require(manager.quarantines.first)

        #expect(manager.releaseQuarantine(record.id, session: nil) != nil)
        #expect(manager.quarantines.count == 1, "无法确认时保持隔离")
    }

    @Test func 新连接建立后可解除_解除后任务可执行() async throws {
        let h = try await TransferHarness.make()
        defer { Task { await h.shutdown() } }
        let manager = TransferManager(scheduler: TransferScheduler(maxConcurrent: 2),
                                      quarantineStore: InMemoryQuarantineStore())

        // 直接构造一条隔离记录（不必真的等超时，逻辑与上面用例一致）
        let target = h.remotePath("locked.bin")
        try TransferFixtures.write(TransferFixtures.payload(bytes: 1024), to: URL(fileURLWithPath: target))
        let entry = RemoteEntry(name: "locked.bin", longname: "locked.bin", isDirectory: false,
                                isSymlink: false, size: 1024, permissions: 0o100644,
                                modificationDate: Date(), absolutePath: target)
        manager.operationTimeout = 5
        let record = TransferQuarantineRecord(id: UUID(),
                                              targetKey: target,
                                              host: h.session.config.host,
                                              port: h.session.config.port,
                                              username: h.session.config.username,
                                              path: target,
                                              jobID: UUID(),
                                              jobLabel: "locked.bin",
                                              reason: "测试构造",
                                              createdAt: Date(),
                                              sessionConfigID: h.session.config.id,
                                              connectionGeneration: h.session.connectionGeneration)
        manager.injectQuarantineStore(InMemoryQuarantineStore(records: [record]))
        #expect(manager.quarantines.count == 1)
        #expect(manager.isQuarantined(targetKey: target))

        // 旧连接仍在线 → 拒绝
        #expect(manager.releaseQuarantine(record.id, session: h.session) != nil)

        // 模拟重连：同一 configID 的新连接（代号前进），旧连接关闭
        h.session.disconnect()
        let reconnected = try await h.reconnect()
        defer { reconnected.disconnect() }
        #expect(reconnected.connectionGeneration > record.connectionGeneration,
                "同一配置的新连接必须拿到更大的代号")

        #expect(manager.releaseQuarantine(record.id, session: reconnected) == nil, "拿到证据后应允许解除")
        #expect(manager.quarantines.isEmpty)

        // 解除后同目标任务可正常执行
        let ids = await manager.enqueueDownload(entries: [entry], to: h.localRoot, session: reconnected)
        let id = try #require(ids.first)
        #expect(await TransferWait.state(manager, id, timeout: 30, is: isTerminal) == .done)
    }

    @Test func 不同服务器的同名路径不互相隔离() async throws {
        let a = try await TransferHarness.make(readDelay: .milliseconds(1000))
        let b = try await TransferHarness.make()
        defer { Task { await a.shutdown(); await b.shutdown() } }
        let manager = TransferManager(scheduler: TransferScheduler(maxConcurrent: 2),
                                      quarantineStore: InMemoryQuarantineStore())
        manager.operationTimeout = 0.2

        _ = try await triggerTimeoutAsync(manager, harness: a)
        let record = try #require(manager.quarantines.first)

        // B 服务器上的同名文件：目标键不同 → 不受影响
        let sameName = b.remotePath("slow.bin")
        try TransferFixtures.write(TransferFixtures.payload(bytes: 8 * 1024), to: URL(fileURLWithPath: sameName))
        let entry = RemoteEntry(name: "slow.bin", longname: "slow.bin", isDirectory: false,
                                isSymlink: false, size: 8 * 1024, permissions: 0o100644,
                                modificationDate: Date(), absolutePath: sameName)
        let ids = await manager.enqueueDownload(entries: [entry], to: b.localRoot, session: b.session)
        let id = try #require(ids.first)
        #expect(await TransferWait.state(manager, id, timeout: 30, is: isTerminal) == .done,
                "另一台服务器上的同名路径不应被隔离")
        #expect(manager.quarantines.count == 1)
        #expect(manager.quarantines.first?.targetKey == record.targetKey)
    }

    @Test func 重启后隔离仍然生效() async throws {
        let record = TransferQuarantineRecord(id: UUID(),
                                              targetKey: "root@host:22:/tmp/x.lock",
                                              host: "host", port: 22, username: "root",
                                              path: "/tmp/x.lock",
                                              jobID: UUID(), jobLabel: "x.lock",
                                              reason: "写操作无响应",
                                              createdAt: Date(),
                                              sessionConfigID: UUID(),
                                              connectionGeneration: 3)
        // 「上一个进程」写入了这条记录
        let store = InMemoryQuarantineStore(records: [record])

        // 「重启」：新进程 = 新 manager，从同一份存储恢复
        let restarted = TransferManager(scheduler: TransferScheduler(maxConcurrent: 2),
                                        quarantineStore: store)
        #expect(restarted.quarantines.count == 1, "重启不能忘记仍在生效的隔离")
        #expect(restarted.quarantines.first?.restoredFromPreviousRun == true)
        #expect(restarted.isQuarantined(targetKey: record.targetKey))
    }

    @Test func shutdown不清空隔离且可重复调用_关闭后不再接收任务() async throws {
        let h = try await TransferHarness.make(readDelay: .milliseconds(1000))
        defer { Task { await h.shutdown() } }
        let manager = TransferManager(scheduler: TransferScheduler(maxConcurrent: 2),
                                      quarantineStore: InMemoryQuarantineStore())
        manager.operationTimeout = 0.2
        _ = try await triggerTimeoutAsync(manager, harness: h)
        #expect(manager.quarantines.count == 1)

        manager.shutdown()
        manager.shutdown()   // 幂等
        #expect(manager.quarantines.count == 1, "退出不得清空隔离")
        #expect(manager.acceptsNewJobs == false)

        let local = h.localRoot.appendingPathComponent("after-shutdown.bin")
        try TransferFixtures.write(TransferFixtures.payload(bytes: 1024), to: local)
        #expect(await manager.enqueueUpload(local: local, to: h.remoteRoot.path, session: h.session).isEmpty,
                "退出后不应接收新任务")
    }

    // MARK: - 辅助

    /// `triggerTimeout` 的 async 变体（避免在 @Test 里嵌套闭包类型推断过重）
    private func triggerTimeoutAsync(_ manager: TransferManager, harness: TransferHarness) async throws -> UUID? {
        let entry = slowEntry(harness, name: "slow.bin", size: 256 * 1024)
        let ids = await manager.enqueueDownload(entries: [entry], to: harness.localRoot, session: harness.session)
        guard let id = ids.first else { return nil }
        _ = await TransferWait.state(manager, id, timeout: 40, is: isTerminal)
        return id
    }
}
