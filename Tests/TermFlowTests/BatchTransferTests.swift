import Testing
import Foundation
import Crypto
@testable import TermFlow

// MARK: - 批量文件操作验收（TF-FMTS Phase 6-B）
//
// 覆盖任务书要求：≥100 个文件、混合大小（含空文件与空目录）、
// 部分失败不影响其他任务、取消单个任务不影响批次、批次统计与真实状态一致。

@MainActor
@Suite(.serialized)
struct BatchTransferTests {

    private func makeManager(maxConcurrent: Int = 4) -> TransferManager {
        TransferManager(scheduler: TransferScheduler(maxConcurrent: maxConcurrent),
                        quarantineStore: InMemoryQuarantineStore())
    }

    private func isTerminal(_ state: TransferJob.State) -> Bool {
        state == .done || state == .cancelled || state == .interrupted || state.isFailed
    }

    @Test func 批量上传100个混合文件() async throws {
        let h = try await TransferHarness.make()
        defer { Task { await h.shutdown() } }
        let manager = makeManager()

        var localURLs: [URL] = []
        var expectedHashes: [String: String] = [:]

        // 100 个文件：0B / 1B / 1KB / 8KB / 32KB+1（跨块边界）混合
        let sizes = [0, 1, 1024, 8192, 32 * 1024 + 1]
        for index in 0..<100 {
            let name = String(format: "batch-%03d.bin", index)
            let size = sizes[index % sizes.count]
            let url = h.localURL(name)
            let data = TransferFixtures.payload(bytes: size, seed: UInt8(index % 251))
            try TransferFixtures.write(data, to: url)
            localURLs.append(url)
            expectedHashes[name] = TransferFixtures.sha256(url)
        }

        var ids: [UUID] = []
        for url in localURLs {
            ids.append(contentsOf: await manager.enqueueUpload(local: url,
                                                          to: h.remoteRoot.path,
                                                          session: h.session))
        }
        #expect(ids.count == 100, "应拆成 100 个独立任务，实际 \(ids.count)")

        for id in ids {
            _ = await TransferWait.state(manager, id, timeout: 120, is: isTerminal)
        }

        let done = ids.compactMap { manager.job($0) }.filter { $0.state == .done }
        #expect(done.count == 100, "完成数 \(done.count)/100")
        #expect(manager.jobs(for: h.session.config.id).count == 100, "批次统计应与任务镜像一致")

        for (name, hash) in expectedHashes {
            let remote = URL(fileURLWithPath: h.remotePath(name))
            #expect(TransferFixtures.sha256(remote) == hash, "\(name) 内容不一致")
        }
    }

    @Test func 批量上传包含空目录与嵌套结构() async throws {
        let h = try await TransferHarness.make()
        defer { Task { await h.shutdown() } }
        let manager = makeManager()

        let root = h.localURL("tree")
        let empty = root.appendingPathComponent("empty-dir", isDirectory: true)
        let nested = root.appendingPathComponent("a/b/c", isDirectory: true)
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try TransferFixtures.write(Data("hello".utf8), to: nested.appendingPathComponent("deep.txt"))

        let ids = await manager.enqueueUpload(local: root, to: h.remoteRoot.path, session: h.session)
        #expect(ids.count >= 4, "目录 + 空目录 + 两级目录 + 1 个文件，应至少 4 个任务")

        for id in ids {
            _ = await TransferWait.state(manager, id, timeout: 60, is: isTerminal)
        }
        let all = ids.compactMap { manager.job($0) }
        #expect(all.allSatisfy { $0.state == .done },
                "存在失败任务：\(all.map { "\($0.sourceName)=\($0.state)" })")

        let fm = FileManager.default
        var isDir: ObjCBool = false
        #expect(fm.fileExists(atPath: h.remotePath("tree/empty-dir"), isDirectory: &isDir) && isDir.boolValue,
                "空目录必须被创建（历史缺陷：空目录丢失）")
        #expect(fm.fileExists(atPath: h.remotePath("tree/a/b/c/deep.txt")))
    }

    @Test func 部分任务失败不影响其他任务() async throws {
        let h = try await TransferHarness.make()
        defer { Task { await h.shutdown() } }
        let manager = makeManager()

        // 3 个真实文件 + 1 个不存在的远端文件
        var entries: [RemoteEntry] = []
        for index in 0..<3 {
            let name = "ok-\(index).txt"
            try TransferFixtures.write(Data("content-\(index)".utf8),
                                       to: URL(fileURLWithPath: h.remotePath(name)))
            entries.append(RemoteEntry(name: name, longname: name, isDirectory: false,
                                       isSymlink: false, size: nil, permissions: 0o100644,
                                       modificationDate: Date(), absolutePath: h.remotePath(name)))
        }
        entries.append(RemoteEntry(name: "missing.txt", longname: "missing.txt", isDirectory: false,
                                   isSymlink: false, size: nil, permissions: 0o100644,
                                   modificationDate: Date(), absolutePath: h.remotePath("missing.txt")))

        let ids = await manager.enqueueDownload(entries: entries, to: h.localRoot, session: h.session)
        for id in ids {
            _ = await TransferWait.state(manager, id, timeout: 60, is: isTerminal)
        }

        let states = ids.compactMap { manager.job($0)?.state }
        let failed = states.filter { $0.isFailed }
        let done = states.filter { $0 == .done }
        #expect(failed.count == 1, "应只有缺失文件失败，实际：\(states)")
        #expect(done.count == 3, "其余 3 个必须成功，实际：\(states)")
    }

    @Test func 取消单个任务不影响同批其他任务() async throws {
        // 写放大延迟，保证有足够时间取消其中一个
        let h = try await TransferHarness.make(writeDelay: .milliseconds(25))
        defer { Task { await h.shutdown() } }
        let manager = makeManager(maxConcurrent: 2)

        var ids: [UUID] = []
        for index in 0..<3 {
            let url = h.localURL("cancel-batch-\(index).bin")
            try TransferFixtures.write(TransferFixtures.payload(bytes: 512 * 1024, seed: UInt8(index + 3)),
                                       to: url)
            ids.append(await manager.enqueueUpload(local: url, to: h.remoteRoot.path, session: h.session).first!)
        }

        // 等第一个真正开始写，再取消它
        _ = await TransferWait.until(timeout: 10) {
            manager.job(ids[0])?.transferredBytes ?? 0 > 0
        }
        manager.cancel(ids[0])

        for id in ids {
            _ = await TransferWait.state(manager, id, timeout: 60, is: isTerminal)
        }
        #expect(manager.job(ids[0])?.state == .cancelled)
        #expect(manager.job(ids[1])?.state == .done, "同批其他任务不得受影响")
        #expect(manager.job(ids[2])?.state == .done, "同批其他任务不得受影响")
    }

    @Test func 批量跨主机复制() async throws {
        let source = try await TransferHarness.make()
        let target = try await TransferHarness.make()
        defer {
            Task {
                await source.shutdown()
                await target.shutdown()
            }
        }
        let manager = makeManager()

        var entries: [RemoteEntry] = []
        for index in 0..<10 {
            let name = "relay-\(index).txt"
            try TransferFixtures.write(Data("relay-\(index)".utf8),
                                       to: URL(fileURLWithPath: source.remotePath(name)))
            entries.append(RemoteEntry(name: name, longname: name, isDirectory: false,
                                       isSymlink: false, size: nil, permissions: 0o100644,
                                       modificationDate: Date(), absolutePath: source.remotePath(name)))
        }

        let ids = await manager.enqueueRemoteToRemote(entries: entries,
                                                      from: source.session,
                                                      to: target.session,
                                                      targetDir: target.remoteRoot.path)
        #expect(ids.count == 10)
        for id in ids {
            _ = await TransferWait.state(manager, id, timeout: 60, is: isTerminal)
        }
        for index in 0..<10 {
            let local = URL(fileURLWithPath: target.remotePath("relay-\(index).txt"))
            #expect(try String(contentsOf: local, encoding: .utf8) == "relay-\(index)")
        }
    }
}

// MARK: - Finder 拖出（TF-FMTS Phase 6-C）

@MainActor
@Suite(.serialized)
struct RemoteDragOutTests {

    @Test func 拖出物化走队列并返回可用文件() async throws {
        let h = try await TransferHarness.make()
        defer { Task { await h.shutdown() } }

        let payload = "拖出内容 hello finder\n"
        try TransferFixtures.write(Data(payload.utf8),
                                   to: URL(fileURLWithPath: h.remotePath("drag.txt")))
        let entry = RemoteEntry(name: "drag.txt", longname: "drag.txt", isDirectory: false,
                                isSymlink: false, size: UInt64(payload.utf8.count),
                                permissions: 0o100644, modificationDate: Date(),
                                absolutePath: h.remotePath("drag.txt"))

        let url = try await RemoteDragOutService.shared.materialize(entry: entry, session: h.session)
        #expect(url.lastPathComponent == "drag.txt")
        #expect(FileManager.default.fileExists(atPath: url.path))
        #expect(try String(contentsOf: url, encoding: .utf8) == payload)

        // 队列必须是真实经手方：传输中心能看到这次任务
        let jobs = TransferManager.shared.jobs(for: h.session.config.id).filter { $0.sourceName == "drag.txt" }
        #expect(!jobs.isEmpty, "拖出必须进入 TransferManager 队列，而不是直连下载")
        #expect(jobs.allSatisfy { $0.state == .done })
    }

    @Test func 拖出目录得到完整目录树() async throws {
        let h = try await TransferHarness.make()
        defer { Task { await h.shutdown() } }

        let dir = URL(fileURLWithPath: h.remotePath("dragdir"), isDirectory: true)
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("sub"),
                                                withIntermediateDirectories: true)
        try TransferFixtures.write(Data("a".utf8), to: dir.appendingPathComponent("a.txt"))
        try TransferFixtures.write(Data("b".utf8), to: dir.appendingPathComponent("sub/b.txt"))

        let entry = RemoteEntry(name: "dragdir", longname: "dragdir", isDirectory: true,
                                isSymlink: false, size: nil, permissions: 0o040755,
                                modificationDate: Date(), absolutePath: dir.path)

        let url = try await RemoteDragOutService.shared.materialize(entry: entry, session: h.session)
        var isDir: ObjCBool = false
        #expect(FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue)
        #expect(FileManager.default.fileExists(atPath: url.appendingPathComponent("a.txt").path))
        #expect(FileManager.default.fileExists(atPath: url.appendingPathComponent("sub/b.txt").path))
    }
}
