import Testing
import Foundation
@testable import TermFlow

// MARK: - 文件夹智能上传（tar.gz 中转）统一接入测试
//
// 这段路径原来是「第二条通道」：任务只写会话镜像、不进 TransferManager，
// 用户在传输中心根本看不到。测试要证明三件事：
//  1. 一次文件夹智能上传 = **一个** 任务（不是逐文件刷屏，也不是零任务）；
//  2. 远端最终结构与本地完全一致（含空目录、隐藏文件、零字节文件），且目标已有的
//     其它文件不会被删；
//  3. 失败/取消不会留下远端临时产物，任务状态如实（不把失败记成完成）。
//
// 全程使用真实 SFTP + 真实 shell（tar/find/cp），不用桩。

@MainActor
@Suite(.serialized)
struct SmartFolderUploadTests {

    private func makeManager() -> TransferManager {
        TransferManager(scheduler: TransferScheduler(maxConcurrent: 3),
                        quarantineStore: InMemoryQuarantineStore())
    }

    private func isTerminal(_ state: TransferJob.State) -> Bool {
        state == .done || state == .cancelled || state == .interrupted || state.isFailed
    }

    /// 造一个「文件数 ≥ 15」的目录，触发压缩路径，并覆盖：
    /// 子目录、空目录、隐藏文件、零字节文件
    @discardableResult
    private func makeProject(at root: URL) throws -> (files: Int, dirs: Int, rawBytes: UInt64) {
        let fm = FileManager.default
        let project = root.appendingPathComponent("proj", isDirectory: true)
        try fm.createDirectory(at: project, withIntermediateDirectories: true)
        var rawBytes: UInt64 = 0

        // 高度可压缩内容：用来证明走的确实是 tar.gz（归档应显著小于原始字节）
        let line = String(repeating: "termflow-smart-upload-", count: 64) + "\n"
        for index in 0..<18 {
            let data = Data(String(repeating: line, count: 40).utf8)
            try data.write(to: project.appendingPathComponent("file-\(index).log"))
            rawBytes += UInt64(data.count)
        }
        let src = project.appendingPathComponent("src", isDirectory: true)
        try fm.createDirectory(at: src, withIntermediateDirectories: true)
        for name in ["a.txt", "b.txt"] {
            let data = Data("nested-\(name)".utf8)
            try data.write(to: src.appendingPathComponent(name))
            rawBytes += UInt64(data.count)
        }
        try fm.createDirectory(at: project.appendingPathComponent("empty", isDirectory: true),
                               withIntermediateDirectories: true)
        let hidden = Data("SECRET=1\n".utf8)
        try hidden.write(to: project.appendingPathComponent(".env"))
        rawBytes += UInt64(hidden.count)
        try Data().write(to: project.appendingPathComponent("zero.bin"))

        // 20 个普通文件（18 个 log + 2 个嵌套）+ 隐藏 .env + 零字节文件 = 22；目录 2 个
        return (22, 2, rawBytes)
    }

    private func leftovers(in root: URL) -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        return names.filter { $0.hasPrefix("tf-smart-") || $0.hasPrefix(".tf-stage-") }
    }

    @Test func 文件夹上传_单一任务且远端结构与本地一致() async throws {
        let h = try await TransferHarness.make()
        defer { Task { await h.shutdown() } }
        let manager = makeManager()
        let expected = try makeProject(at: h.localRoot)
        let project = h.localURL("proj")
        let origin = TransferOrigin.workspace("ws-smart", label: "本地 ↔ 生产", pane: "right", protocolKind: .sftp)

        let ids = await manager.enqueueSmartFolderUpload(local: project,
                                                         to: h.remoteRoot.path,
                                                         session: h.session,
                                                         origin: origin)
        #expect(ids.count == 1, "一次文件夹智能上传只能产生一个任务，实际 \(ids.count)")
        guard let id = ids.first else { return }

        let state = await TransferWait.state(manager, id, timeout: 60, is: isTerminal)
        #expect(state == .done, "智能上传未完成：\(String(describing: state))")

        // 一个任务，不是每个文件一个任务
        #expect(manager.jobs.count == 1, "不应展开成多个任务，实际 \(manager.jobs.count)")
        let job = try #require(manager.job(id))
        #expect(job.protocolKind == .sftp)
        #expect(job.workspaceID == "ws-smart", "归属必须落在创建时的工作区")
        #expect(job.stage == nil, "终态不应再挂着阶段文案")

        // 归档显著小于原始字节 → 确实走了 tar.gz
        let total = try #require(job.totalBytes)
        #expect(total > 0)
        #expect(total < expected.rawBytes, "压缩后归档应小于原始 \(expected.rawBytes) 字节，实际 \(total)")

        // 远端结构
        let fm = FileManager.default
        let remoteProject = URL(fileURLWithPath: h.remotePath("proj"))
        var isDir: ObjCBool = false
        #expect(fm.fileExists(atPath: remoteProject.path, isDirectory: &isDir) && isDir.boolValue,
                "远端缺少 proj 目录")
        var emptyIsDir: ObjCBool = false
        #expect(fm.fileExists(atPath: remoteProject.appendingPathComponent("empty").path,
                              isDirectory: &emptyIsDir) && emptyIsDir.boolValue,
                "空目录必须保留")
        #expect(fm.fileExists(atPath: remoteProject.appendingPathComponent(".env").path),
                "隐藏文件必须随目录一起上传")
        #expect(fm.fileExists(atPath: remoteProject.appendingPathComponent("zero.bin").path),
                "零字节文件不能丢")
        #expect(TransferFixtures.sha256(remoteProject.appendingPathComponent("src/a.txt"))
                == TransferFixtures.sha256(project.appendingPathComponent("src/a.txt")),
                "嵌套文件内容不一致")
        for index in 0..<18 {
            let name = "file-\(index).log"
            #expect(TransferFixtures.sha256(remoteProject.appendingPathComponent(name))
                    == TransferFixtures.sha256(project.appendingPathComponent(name)),
                    "\(name) 内容不一致")
        }

        // 远端临时产物必须清干净
        #expect(leftovers(in: h.remoteRoot).isEmpty,
                "远端残留临时文件：\(leftovers(in: h.remoteRoot))")
        #expect(!fm.fileExists(atPath: h.remoteRoot.appendingPathComponent(".tf-stage-placeholder").path))
        manager.shutdown()
    }

    @Test func 文件夹上传_目标已存在时合并且不删除其它文件() async throws {
        let h = try await TransferHarness.make()
        defer { Task { await h.shutdown() } }
        let manager = makeManager()
        try makeProject(at: h.localRoot)

        // 目标目录已存在，且里面有一个「本地没有」的文件：合并语义必须保留它
        let existing = URL(fileURLWithPath: h.remotePath("proj"))
        try FileManager.default.createDirectory(at: existing, withIntermediateDirectories: true)
        try Data("keep-me".utf8).write(to: existing.appendingPathComponent("keep.txt"))

        let ids = await manager.enqueueSmartFolderUpload(local: h.localURL("proj"),
                                                         to: h.remoteRoot.path,
                                                         session: h.session)
        guard let id = ids.first else { Issue.record("未生成任务"); return }
        let state = await TransferWait.state(manager, id, timeout: 60, is: isTerminal)
        #expect(state == .done, "智能上传未完成：\(String(describing: state))")
        #expect(FileManager.default.fileExists(atPath: existing.appendingPathComponent("keep.txt").path),
                "目标已有的其它文件不能被删除（不得先删目录再替换）")
        #expect(FileManager.default.fileExists(atPath: existing.appendingPathComponent("file-0.log").path))
        #expect(leftovers(in: h.remoteRoot).isEmpty, "远端残留临时文件：\(leftovers(in: h.remoteRoot))")
        manager.shutdown()
    }

    @Test func 文件夹上传_取消失败都进历史且无残留() async throws {
        let h = try await TransferHarness.make()
        defer { Task { await h.shutdown() } }
        let manager = makeManager()
        try makeProject(at: h.localRoot)

        let ids = await manager.enqueueSmartFolderUpload(local: h.localURL("proj"),
                                                         to: h.remoteRoot.path,
                                                         session: h.session)
        guard let id = ids.first else { Issue.record("未生成任务"); return }
        // 立刻取消（压缩/上传早期），确保取消路径也被覆盖
        manager.cancel(id)

        _ = await TransferWait.until(timeout: 60) {
            guard let job = manager.job(id) else { return false }
            return isTerminal(job.state)
        }
        let state = try #require(manager.job(id)?.state)
        #expect(state == .cancelled || state == .interrupted,
                "取消后必须是已取消/已中断，实际 \(state)")
        #expect(manager.jobs(scope: .history, workspaceID: nil).contains { $0.id == id },
                "已取消任务应进历史")
        #expect(leftovers(in: h.remoteRoot).isEmpty, "远端残留临时文件：\(leftovers(in: h.remoteRoot))")
        #expect(!FileManager.default.fileExists(atPath: h.remotePath("proj")),
                "取消后不应该在远端留下半个目录")
        manager.shutdown()
    }

    @Test func 远端没有tar时回退到逐文件入队() async throws {
        // 远端无 shell 能力 → 不能压缩，必须退回统一的逐文件入队（仍然是同一套任务体系）
        let h = try await TransferHarness.make(enableExec: false)
        defer { Task { await h.shutdown() } }
        let manager = makeManager()
        try makeProject(at: h.localRoot)

        let ids = await manager.enqueueSmartFolderUpload(local: h.localURL("proj"),
                                                         to: h.remoteRoot.path,
                                                         session: h.session)
        // 逐文件路径沿用历史行为：跳过隐藏文件（22 - 1 个 .env = 21）
        // 逐文件路径沿用历史行为：跳过隐藏文件（22 - 1 个 .env = 21 个文件），
        // 另外还有 2 个目录任务（src / empty），合计 23
        #expect(ids.count == 23, "回退路径任务数应为 23（21 个文件 + 2 个目录），实际 \(ids.count)")
        for id in ids {
            let state = await TransferWait.state(manager, id, timeout: 60, is: isTerminal)
            #expect(state == .done, "回退上传未完成：\(String(describing: state))")
        }
        manager.shutdown()
    }

    @Test func 扫描口径与tar一致_含隐藏项() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("tf-expect-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let expected = try makeProject(at: root)
        let measured = TransferManager.folderExpectation(at: root.appendingPathComponent("proj"))
        #expect(measured.files == expected.files, "文件条目数 \(measured.files) / 期望 \(expected.files)")
        #expect(measured.dirs == expected.dirs, "目录数 \(measured.dirs) / 期望 \(expected.dirs)")
        #expect(measured.bytes >= expected.rawBytes, "字节数不应小于已知内容字节")
    }
}
