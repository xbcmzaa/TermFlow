import Testing
import Foundation
@testable import TermFlow

// MARK: - 文件夹上传：压缩路径 vs 逐文件路径的性能对比（TF-FMTS-FINAL-02 §4.3）
//
// 任务书要求「不能只根据代码推断性能优势」。这里用同一个真实 SFTP 服务端、
// 同样的数据，分别跑：
//   A. 智能上传（tar.gz 中转）
//   B. 逐文件入队（enqueueUpload，等价于旧 concurrent 路径）
// 记录墙上时间与线路字节（归档字节 / 文件字节和）。
//
// 只打印数据，不做性能断言：机器负载会影响绝对值，断言容易变成 flaky。
// 结论写进验收报告，而不是靠一个不稳定的阈值。

@MainActor
@Suite(.serialized)
struct SmartFolderBenchmarkTests {

    private func makeManager() -> TransferManager {
        TransferManager(scheduler: TransferScheduler(maxConcurrent: 3),
                        quarantineStore: InMemoryQuarantineStore())
    }

    private func isTerminal(_ state: TransferJob.State) -> Bool {
        state == .done || state == .cancelled || state == .interrupted || state.isFailed
    }

    private func makeTree(files: Int, bytesPerFile: Int, at root: URL, name: String) throws -> UInt64 {
        let dir = root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var total: UInt64 = 0
        let payload = Data(repeating: 0x41, count: bytesPerFile)
        for index in 0..<files {
            // 分几个子目录，避免「全在一个平面目录」掩盖目录创建成本
            let bucket = dir.appendingPathComponent("b\(index % 5)", isDirectory: true)
            try FileManager.default.createDirectory(at: bucket, withIntermediateDirectories: true)
            try payload.write(to: bucket.appendingPathComponent("f\(index).bin"))
            total += UInt64(payload.count)
        }
        return total
    }

    private func waitAll(_ manager: TransferManager, _ ids: [UUID]) async -> Bool {
        for id in ids {
            let state = await TransferWait.state(manager, id, timeout: 180, is: isTerminal)
            if state != .done { return false }
        }
        return true
    }

    @Test func 性能对比_大量小文件() async throws {
        let files = 300
        let bytesPerFile = 4 * 1024
        // A：智能（tar.gz）
        do {
            let h = try await TransferHarness.make()
            defer { Task { await h.shutdown() } }
            let manager = makeManager()
            let raw = try makeTree(files: files, bytesPerFile: bytesPerFile, at: h.localRoot, name: "many")
            let started = Date()
            let ids = await manager.enqueueSmartFolderUpload(local: h.localURL("many"),
                                                             to: h.remoteRoot.path,
                                                             session: h.session)
            let ok = await waitAll(manager, ids)
            let elapsed = Date().timeIntervalSince(started)
            let wire = ids.compactMap { manager.job($0)?.totalBytes }.reduce(0, +)
            print("BENCH many-small smart ok=\(ok) 任务=\(ids.count) 用时=\(String(format: "%.2f", elapsed))s 原始=\(raw)B 线路=\(wire)B")
        }
        // B：逐文件
        do {
            let h = try await TransferHarness.make()
            defer { Task { await h.shutdown() } }
            let manager = makeManager()
            let raw = try makeTree(files: files, bytesPerFile: bytesPerFile, at: h.localRoot, name: "many")
            let started = Date()
            let ids = await manager.enqueueUpload(local: h.localURL("many"),
                                                  to: h.remoteRoot.path,
                                                  session: h.session)
            let ok = await waitAll(manager, ids)
            let elapsed = Date().timeIntervalSince(started)
            let wire = ids.compactMap { manager.job($0)?.totalBytes }.reduce(0, +)
            print("BENCH many-small perfile ok=\(ok) 任务=\(ids.count) 用时=\(String(format: "%.2f", elapsed))s 原始=\(raw)B 线路=\(wire)B")
        }
    }

    @Test func 性能对比_少量大文件() async throws {
        let files = 4
        let bytesPerFile = 2 * 1024 * 1024
        do {
            let h = try await TransferHarness.make()
            defer { Task { await h.shutdown() } }
            let manager = makeManager()
            let raw = try makeTree(files: files, bytesPerFile: bytesPerFile, at: h.localRoot, name: "few")
            let started = Date()
            let ids = await manager.enqueueSmartFolderUpload(local: h.localURL("few"),
                                                             to: h.remoteRoot.path,
                                                             session: h.session)
            let ok = await waitAll(manager, ids)
            let elapsed = Date().timeIntervalSince(started)
            let wire = ids.compactMap { manager.job($0)?.totalBytes }.reduce(0, +)
            print("BENCH few-large smart ok=\(ok) 任务=\(ids.count) 用时=\(String(format: "%.2f", elapsed))s 原始=\(raw)B 线路=\(wire)B")
        }
        do {
            let h = try await TransferHarness.make()
            defer { Task { await h.shutdown() } }
            let manager = makeManager()
            let raw = try makeTree(files: files, bytesPerFile: bytesPerFile, at: h.localRoot, name: "few")
            let started = Date()
            let ids = await manager.enqueueUpload(local: h.localURL("few"),
                                                  to: h.remoteRoot.path,
                                                  session: h.session)
            let ok = await waitAll(manager, ids)
            let elapsed = Date().timeIntervalSince(started)
            let wire = ids.compactMap { manager.job($0)?.totalBytes }.reduce(0, +)
            print("BENCH few-large perfile ok=\(ok) 任务=\(ids.count) 用时=\(String(format: "%.2f", elapsed))s 原始=\(raw)B 线路=\(wire)B")
        }
    }
}
