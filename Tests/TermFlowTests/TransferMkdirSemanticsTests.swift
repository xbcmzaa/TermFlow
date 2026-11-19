import Testing
import Foundation
@testable import TermFlow

// MARK: - 目录创建错误语义专项测试（Phase 3 复核）
//
// 规则：只有「目标已是目录」可以忽略；同名文件、权限不足、服务端错误必须上抛。

@MainActor
@Suite(.serialized)
struct TransferMkdirSemanticsTests {

    @Test func 已存在目录_重复创建幂等且不断连() async throws {
        let h = try await TransferHarness.make()
        defer { Task { await h.shutdown() } }

        let dir = h.remotePath("existing")
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)

        try await h.session.transferEndpointMkdir(path: dir)
        try await h.session.transferEndpointMkdir(path: dir)   // 再来一次：不应抛错/断连

        // 连接仍然可用：再建一个新目录应成功
        let fresh = h.remotePath("fresh")
        try await h.session.transferEndpointMkdir(path: fresh)
        var isDir: ObjCBool = false
        #expect(FileManager.default.fileExists(atPath: fresh, isDirectory: &isDir) && isDir.boolValue)
    }

    @Test func 嵌套路径_创建成功() async throws {
        let h = try await TransferHarness.make()
        defer { Task { await h.shutdown() } }

        let nested = h.remotePath("a/b/c")
        try? FileManager.default.createDirectory(atPath: h.remotePath("a/b"),
                                                 withIntermediateDirectories: true)
        try await h.session.transferEndpointMkdir(path: nested)
        var isDir: ObjCBool = false
        #expect(FileManager.default.fileExists(atPath: nested, isDirectory: &isDir) && isDir.boolValue)
    }

    @Test func 同名文件占位_必须抛错而不是假装成功() async throws {
        let h = try await TransferHarness.make()
        defer { Task { await h.shutdown() } }

        let occupied = h.remotePath("occupied")
        try Data("not a dir".utf8).write(to: URL(fileURLWithPath: occupied))

        var threw = false
        do {
            try await h.session.transferEndpointMkdir(path: occupied)
        } catch {
            threw = true
        }
        #expect(threw, "同名文件存在时不能把 mkdir 当成成功")
        // 原文件不能被破坏
        #expect(try Data(contentsOf: URL(fileURLWithPath: occupied)) == Data("not a dir".utf8))
    }

    @Test func 重复上传同一目标目录_不因重复mkdir失败() async throws {
        let h = try await TransferHarness.make()
        defer { Task { await h.shutdown() } }
        let manager = TransferManager(scheduler: TransferScheduler(maxConcurrent: 2),
                        quarantineStore: InMemoryQuarantineStore())

        let payload = TransferFixtures.payload(bytes: 200_000, seed: 91)
        let local = h.localURL("twice.bin")
        try TransferFixtures.write(payload, to: local)

        for round in 1...2 {
            guard let id = await manager.enqueueUpload(local: local,
                                                 to: h.remoteRoot.path,
                                                 session: h.session).first
            else { Issue.record("第 \(round) 轮任务未生成"); return }
            _ = await TransferWait.until(timeout: 15) {
                manager.job(id)?.state == .done || (manager.job(id)?.state.isFailed ?? false)
            }
            #expect(manager.job(id)?.state == .done,
                    "第 \(round) 轮上传失败：\(String(describing: manager.job(id)?.state))")
            #expect(TransferFixtures.sha256(URL(fileURLWithPath: h.remotePath("twice.bin")))
                    == TransferFixtures.sha256(local))
        }
    }
}
