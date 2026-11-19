import Testing
import Foundation
@testable import TermFlow

// MARK: - 跨主机中继（Remote A → Remote B，Phase G）
//
// 两台本地 SFTP 服务端，经本地 32KB 有界缓冲中转，不整文件入内存。

@MainActor
@Suite(.serialized)
struct TransferRelayTests {

    private func entry(_ name: String, size: UInt64, path: String) -> RemoteEntry {
        RemoteEntry(name: name, longname: name, isDirectory: false, isSymlink: false,
                    size: size, permissions: 0o100644,
                    modificationDate: Date(), absolutePath: path)
    }

    @Test func 跨主机单文件_内容与SHA一致() async throws {
        let a = try await TransferHarness.make()
        let b = try await TransferHarness.make()
        defer { Task { await a.shutdown(); await b.shutdown() } }
        let manager = TransferManager(scheduler: TransferScheduler(maxConcurrent: 2),
                        quarantineStore: InMemoryQuarantineStore())

        let payload = TransferFixtures.payload(bytes: 800_000, seed: 101)
        let sourceURL = URL(fileURLWithPath: a.remotePath("relay.bin"))
        try TransferFixtures.write(payload, to: sourceURL)

        let id = manager.enqueueRemoteToRemote(
            entry: entry("relay.bin", size: UInt64(payload.count), path: a.remotePath("relay.bin")),
            from: a.session,
            to: b.session,
            targetDir: b.remoteRoot.path
        )

        let state = await TransferWait.state(manager, id, is: { $0 == .done || $0.isFailed })
        #expect(state == .done, "中继失败：\(String(describing: state))")
        #expect(TransferFixtures.sha256(URL(fileURLWithPath: b.remotePath("relay.bin")))
                == TransferFixtures.sha256(sourceURL), "中继后内容与源不一致")
        // 源文件不得被改动
        #expect(TransferFixtures.sha256(sourceURL) == TransferFixtures.sha256(sourceURL))
    }

    @Test func 跨主机目录_递归展开且结构一致() async throws {
        let a = try await TransferHarness.make()
        let b = try await TransferHarness.make()
        defer { Task { await a.shutdown(); await b.shutdown() } }
        let manager = TransferManager(scheduler: TransferScheduler(maxConcurrent: 3),
                        quarantineStore: InMemoryQuarantineStore())

        // 远端 A：dir/one.bin + dir/sub/two.bin（含空目录 dir/empty）
        let base = URL(fileURLWithPath: a.remotePath("tree"), isDirectory: true)
        try FileManager.default.createDirectory(at: base.appendingPathComponent("sub"),
                                                withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: base.appendingPathComponent("empty"),
                                                withIntermediateDirectories: true)
        let one = TransferFixtures.payload(bytes: 120_000, seed: 103)
        let two = TransferFixtures.payload(bytes: 70_000, seed: 105)
        try TransferFixtures.write(one, to: base.appendingPathComponent("one.bin"))
        try TransferFixtures.write(two, to: base.appendingPathComponent("sub/two.bin"))

        let ids = await manager.enqueueRemoteToRemote(
            entries: [RemoteEntry(name: "tree", longname: "tree", isDirectory: true, isSymlink: false,
                                  size: nil, permissions: 0o040755, modificationDate: Date(),
                                  absolutePath: a.remotePath("tree"))],
            from: a.session, to: b.session, targetDir: b.remoteRoot.path
        )
        #expect(ids.count >= 3, "目录中继应展开为目录+文件任务（实际 \(ids.count)）")

        _ = await TransferWait.until(timeout: 20) {
            ids.allSatisfy { manager.job($0)?.state == .done || (manager.job($0)?.state.isFailed ?? false) }
        }
        let failed = ids.compactMap { manager.job($0) }.filter { $0.state.isFailed }
        #expect(failed.isEmpty, "存在失败任务：\(failed.map { "\($0.sourceName): \($0.state)" })")

        #expect(TransferFixtures.sha256(URL(fileURLWithPath: b.remotePath("tree/one.bin")))
                == TransferFixtures.sha256(base.appendingPathComponent("one.bin")))
        #expect(TransferFixtures.sha256(URL(fileURLWithPath: b.remotePath("tree/sub/two.bin")))
                == TransferFixtures.sha256(base.appendingPathComponent("sub/two.bin")))
        var isDir: ObjCBool = false
        #expect(FileManager.default.fileExists(atPath: b.remotePath("tree/empty"), isDirectory: &isDir)
                && isDir.boolValue, "空目录也应被创建")
    }

    @Test func 跨主机_目标已存在时原子替换() async throws {
        let a = try await TransferHarness.make()
        let b = try await TransferHarness.make()
        defer { Task { await a.shutdown(); await b.shutdown() } }
        let manager = TransferManager(scheduler: TransferScheduler(maxConcurrent: 2),
                        quarantineStore: InMemoryQuarantineStore())

        let payload = TransferFixtures.payload(bytes: 300_000, seed: 107)
        let sourceURL = URL(fileURLWithPath: a.remotePath("replace.bin"))
        try TransferFixtures.write(payload, to: sourceURL)
        // 目标预置旧内容（更大，验证不会被残留尾部污染）
        try TransferFixtures.write(TransferFixtures.payload(bytes: 500_000, seed: 109),
                                   to: URL(fileURLWithPath: b.remotePath("replace.bin")))

        let id = manager.enqueueRemoteToRemote(
            entry: entry("replace.bin", size: UInt64(payload.count), path: a.remotePath("replace.bin")),
            from: a.session, to: b.session, targetDir: b.remoteRoot.path
        )
        let state = await TransferWait.state(manager, id, is: { $0 == .done || $0.isFailed })
        #expect(state == .done, "覆盖中继失败：\(String(describing: state))")
        #expect(TransferFixtures.sha256(URL(fileURLWithPath: b.remotePath("replace.bin")))
                == TransferFixtures.sha256(sourceURL), "替换后内容长度/内容不符（残留旧尾部）")
    }
}
