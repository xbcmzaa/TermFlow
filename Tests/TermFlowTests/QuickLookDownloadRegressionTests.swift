import Foundation
import Testing
@testable import TermFlow

// MARK: - Quick Look 预览整文件下载回归（真机 SSH 报错修复）
//
// 覆盖真实 SFTP 栈（进程内服务端）下三种文件形态：
// 小文件（< 一块）、零字节、大文件（跨多块）。均要求内容完整落盘。

@MainActor
@Suite(.serialized)
struct QuickLookDownloadRegressionTests {

    private func entry(_ h: TransferHarness, _ name: String) -> RemoteEntry {
        RemoteEntry(name: name, longname: name, isDirectory: false, isSymlink: false,
                    size: nil, permissions: 0o100644,
                    modificationDate: nil, absolutePath: h.remotePath(name))
    }

    @Test("整文件下载：小文件 / 零字节 / 跨多块大文件")
    func wholeFileDownloadShapes() async throws {
        let h = try await TransferHarness.make()

        // 小文件（< 256KB）
        let small = Data("#!/bin/sh\necho hi".utf8)
        try TransferFixtures.write(small, to: URL(fileURLWithPath: h.remotePath("bin-upload.sh")))
        let dest1 = FileManager.default.temporaryDirectory.appendingPathComponent("ql-reg-small-\(UUID().uuidString)")
        try await h.session.readFileForPreview(entry(h, "bin-upload.sh"), to: dest1) { _, _ in }
        #expect(try Data(contentsOf: dest1) == small)

        // 零字节：不得报错，落盘空文件
        try TransferFixtures.write(Data(), to: URL(fileURLWithPath: h.remotePath("empty.bin")))
        let dest2 = FileManager.default.temporaryDirectory.appendingPathComponent("ql-reg-zero-\(UUID().uuidString)")
        try await h.session.readFileForPreview(entry(h, "empty.bin"), to: dest2) { _, _ in }
        #expect(try Data(contentsOf: dest2).count == 0)

        // 大文件（700KB：2 个整块 + 1 个不满块），内容逐字节一致
        let big = TransferFixtures.payload(bytes: 700_000)
        try TransferFixtures.write(big, to: URL(fileURLWithPath: h.remotePath("big.dat")))
        let dest3 = FileManager.default.temporaryDirectory.appendingPathComponent("ql-reg-big-\(UUID().uuidString)")
        try await h.session.readFileForPreview(entry(h, "big.dat"), to: dest3) { _, _ in }
        #expect(try Data(contentsOf: dest3) == big)
    }

    @Test("服务端短读：短读不等于 EOF，文件必须完整落盘（不得截断）")
    func shortReadsDoNotTruncate() async throws {
        let h = try await TransferHarness.make()
        let payload = TransferFixtures.payload(bytes: 120_000)
        try TransferFixtures.write(payload, to: URL(fileURLWithPath: h.remotePath("short-read.bin")))
        // 每次 read 最多回 4KB（远小于请求的 32KB）：若把短读当结束，落盘只有 4KB
        h.faults.limitReadChunks(to: 4 * 1024)
        let dest = FileManager.default.temporaryDirectory
            .appendingPathComponent("ql-reg-short-\(UUID().uuidString)")
        try await h.session.readFileForPreview(entry(h, "short-read.bin"), to: dest) { _, _ in }
        #expect(try Data(contentsOf: dest) == payload)
    }
}
