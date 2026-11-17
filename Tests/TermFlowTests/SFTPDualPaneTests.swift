import Testing
import Foundation
@testable import TermFlow

/// v0.13.0 SFTP 双栏：本地浏览器 / 拖拽载荷 / 智能上传策略器
@MainActor
struct SFTPDualPaneTests {

    // MARK: - LocalBrowser

    @Test func 本地浏览器_列目录目录优先排序() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("tf-local-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        try FileManager.default.createDirectory(at: root.appendingPathComponent("zz-dir"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("aa-dir"), withIntermediateDirectories: true)
        try "abc".data(using: .utf8)!.write(to: root.appendingPathComponent("b.txt"))
        try "de".data(using: .utf8)!.write(to: root.appendingPathComponent("a.txt"))

        let browser = LocalBrowser(startAt: root)
        let listed = await waitUntilLocal { !browser.entries.isEmpty }
        #expect(listed, "本地目录应列出条目")

        let names = browser.entries.map(\.name)
        #expect(names == ["aa-dir", "zz-dir", "a.txt", "b.txt"], "目录优先 + 名称排序，实际: \(names)")
        #expect(browser.entries.first { $0.name == "a.txt" }?.size == 2, "文件大小应真实（2 字节）")
    }

    @Test func 本地浏览器_进入与返回上级() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("tf-local-\(UUID().uuidString)", isDirectory: true)
        let child = root.appendingPathComponent("child", isDirectory: true)
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
        try "x".data(using: .utf8)!.write(to: child.appendingPathComponent("inner.txt"))
        defer { try? FileManager.default.removeItem(at: root) }

        let browser = LocalBrowser(startAt: root)
        _ = await waitUntilLocal { !browser.entries.isEmpty }
        guard let dir = browser.entries.first(where: { $0.isDirectory }) else {
            Issue.record("应有子目录")
            return
        }
        browser.enter(dir)
        // macOS 临时目录经 /var 符号链接，contentsOfDirectory 会返回 /private/var 形式，比较需归一
        let entered = await waitUntilLocal {
            browser.currentURL.resolvingSymlinksInPath().path == child.resolvingSymlinksInPath().path
                && !browser.entries.isEmpty
        }
        #expect(entered, "应进入子目录并列出内容")
        browser.goUp()
        let backUp = await waitUntilLocal {
            browser.currentURL.resolvingSymlinksInPath().path == root.resolvingSymlinksInPath().path
        }
        #expect(backUp, "应可返回上级目录")
    }

    // MARK: - RemoteDragPayload

    @Test func 拖拽载荷_JSON往返一致() {
        let payload = RemoteDragPayload(name: "app.log", absolutePath: "/var/log/app.log", isDirectory: false)
        let decoded = RemoteDragPayload.decode(payload.jsonString)
        #expect(decoded == payload, "JSON 往返应无损")
        #expect(RemoteDragPayload.decode("not-json") == nil, "非法载荷应拒绝")
    }

    // MARK: - SFTPUploadPlanner

    @Test func 上传策略_统计与择优() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("tf-plan-\(UUID().uuidString)", isDirectory: true)
        let sub = root.appendingPathComponent("sub", isDirectory: true)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        // 单文件
        try "12345".data(using: .utf8)!.write(to: root.appendingPathComponent("one.bin"))
        let single = SFTPUploadPlanner.statistics(for: root.appendingPathComponent("one.bin"))
        #expect(single == SFTPUploadStatistics(fileCount: 1, totalBytes: 5))
        #expect(SFTPUploadPlanner.decide(stats: single, hasTarGzip: true) == .single)

        // 目录：3 个文件（1 个在子目录）
        try "ab".data(using: .utf8)!.write(to: root.appendingPathComponent("a.txt"))
        try "cde".data(using: .utf8)!.write(to: sub.appendingPathComponent("c.txt"))
        let dirStats = SFTPUploadPlanner.statistics(for: root)
        #expect(dirStats.fileCount == 3, "递归统计应含子目录文件，实际: \(dirStats.fileCount)")
        #expect(dirStats.totalBytes == 10, "总字节应为 5+2+3=10，实际: \(dirStats.totalBytes)")

        // 少量文件 + 有 tar → 并发；无 tar → 并发
        #expect(SFTPUploadPlanner.decide(stats: dirStats, hasTarGzip: true) == .concurrent)
        #expect(SFTPUploadPlanner.decide(stats: dirStats, hasTarGzip: false) == .concurrent)

        // 大量文件 + 有 tar → 压缩；无 tar → 并发
        let many = SFTPUploadStatistics(fileCount: 40, totalBytes: 100_000)
        #expect(SFTPUploadPlanner.decide(stats: many, hasTarGzip: true) == .compress)
        #expect(SFTPUploadPlanner.decide(stats: many, hasTarGzip: false) == .concurrent)
    }

    // MARK: - 工具

    private func waitUntilLocal(timeout: TimeInterval = 5, _ condition: @MainActor () -> Bool) async -> Bool {
        let start = Date()
        while Date().timeIntervalSince(start) < timeout {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(30))
        }
        return condition()
    }
}