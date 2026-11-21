import Foundation
import Testing

@testable import TermFlow

// MARK: - 原生 Quick Look 预览（TF-FMTS P8-E）
//
// 覆盖：目标列表构造与导航、缓存路径（连接隔离 + 版本键）、
// 缓存复用与失效、过期清理、控制器目标解析（本地 / 远程缓存 / 取消）。
// 面板 UI（QLPreviewPanel）不进单测——由真机验收承担。

@Suite("快速查看 目标列表")
struct QuickLookTargetListTests {

    private func localEntry(_ name: String, isDir: Bool, root: URL) -> LocalEntry {
        LocalEntry(name: name, url: root.appendingPathComponent(name),
                   isDirectory: isDir, size: isDir ? nil : 128, modificationDate: Date())
    }

    private func remoteEntry(_ name: String, isDir: Bool, path: String,
                             size: UInt64?, modified: Date?) -> RemoteEntry {
        RemoteEntry(name: name, longname: name, isDirectory: isDir, isSymlink: false,
                    size: size, permissions: 0o100644,
                    modificationDate: modified, absolutePath: path)
    }

    @Test("本地目标序列：跳过目录、保持展示顺序")
    func planLocalSkipsDirectories() {
        let root = URL(fileURLWithPath: "/tmp/ql-test")
        let entries = [
            localEntry("a.png", isDir: false, root: root),
            localEntry("sub", isDir: true, root: root),
            localEntry("b.pdf", isDir: false, root: root),
        ]
        let targets = QuickLookTargetList.plan(from: entries)
        #expect(targets.count == 2)
        #expect(targets[0].id == root.appendingPathComponent("a.png").path)
        #expect(targets[1].id == root.appendingPathComponent("b.pdf").path)
        #expect(targets[0].displayName == "a.png")
        #expect(!targets[0].isRemote)
    }

    @Test("远程目标序列：跳过目录、携带连接身份")
    func planRemoteSkipsDirectories() {
        let connectionID = UUID()
        let entries = [
            remoteEntry("dir", isDir: true, path: "/srv/dir", size: nil, modified: nil),
            remoteEntry("doc.pdf", isDir: false, path: "/srv/doc.pdf", size: 4096, modified: Date()),
        ]
        let targets = QuickLookTargetList.plan(from: entries, connectionID: connectionID)
        #expect(targets.count == 1)
        #expect(targets[0].isRemote)
        guard case .remote(let id, let entry) = targets[0].origin else {
            Issue.record("应为远程目标"); return
        }
        #expect(id == connectionID)
        #expect(entry.absolutePath == "/srv/doc.pdf")
    }

    @Test("初始索引：命中选择项；未命中或为空从 0 开始")
    func initialIndexPreference() {
        let root = URL(fileURLWithPath: "/tmp/ql-test")
        let targets = QuickLookTargetList.plan(from: [
            localEntry("a.png", isDir: false, root: root),
            localEntry("b.pdf", isDir: false, root: root),
            localEntry("c.txt", isDir: false, root: root),
        ])
        #expect(QuickLookTargetList.initialIndex(in: targets,
                preferredID: root.appendingPathComponent("b.pdf").path) == 1)
        #expect(QuickLookTargetList.initialIndex(in: targets, preferredID: "/elsewhere") == 0)
        #expect(QuickLookTargetList.initialIndex(in: targets, preferredID: nil) == 0)
        #expect(QuickLookTargetList.initialIndex(in: [], preferredID: nil) == 0)
    }

    @Test("方向键导航：越界回绕；空列表原位")
    func neighborWraps() {
        #expect(QuickLookTargetList.neighbor(of: 2, delta: 1, count: 3) == 0)
        #expect(QuickLookTargetList.neighbor(of: 0, delta: -1, count: 3) == 2)
        #expect(QuickLookTargetList.neighbor(of: 1, delta: 1, count: 3) == 2)
        #expect(QuickLookTargetList.neighbor(of: 0, delta: 5, count: 3) == 2)
        #expect(QuickLookTargetList.neighbor(of: 0, delta: 1, count: 0) == 0)
    }
}

@Suite("快速查看 缓存")
struct QuickLookCacheTests {

    private func remoteEntry(_ name: String, size: UInt64?, modified: Date?) -> RemoteEntry {
        RemoteEntry(name: name, longname: name, isDirectory: false, isSymlink: false,
                    size: size, permissions: 0o100644,
                    modificationDate: modified, absolutePath: "/srv/\(name)")
    }

    private func makeRoot() -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ql-cache-tests-\(UUID().uuidString)", isDirectory: true)
        return root
    }

    @Test("连接隔离：不同服务器的同名文件落在不同子目录")
    func connectionIsolation() {
        let entry = remoteEntry("report.pdf", size: 1024, modified: Date(timeIntervalSince1970: 1_700_000_000))
        let root = URL(fileURLWithPath: "/tmp/ql-root")
        let a = QuickLookCache.expectedFile(root: root, connectionID: UUID(), entry: entry)
        let b = QuickLookCache.expectedFile(root: root, connectionID: UUID(), entry: entry)
        #expect(a.path != b.path)
        #expect(a.deletingLastPathComponent().path != b.deletingLastPathComponent().path)
        #expect(a.lastPathComponent.contains("report-"))
        #expect(a.pathExtension == "pdf")
    }

    @Test("缓存文件保留扩展名：Quick Look 靠后缀选预览生成器（无后缀＝未知类型）")
    func keepsFileExtension() {
        let connectionID = UUID()
        let root = URL(fileURLWithPath: "/tmp/ql-root")
        let stamp = Date(timeIntervalSince1970: 1_700_000_000)

        let pdf = QuickLookCache.expectedFile(
            root: root, connectionID: connectionID,
            entry: remoteEntry("invoice.pdf", size: 10, modified: stamp))
        #expect(pdf.pathExtension == "pdf")
        #expect(!pdf.lastPathComponent.hasSuffix(".pdf-10-1700000000"))

        // 多点后缀：只保留最后一段
        let gz = QuickLookCache.expectedFile(
            root: root, connectionID: connectionID,
            entry: remoteEntry("archive.tar.gz", size: 10, modified: stamp))
        #expect(gz.pathExtension == "gz")
        #expect(gz.deletingPathExtension().lastPathComponent.hasSuffix("archive.tar-10-1700000000"))

        // 无后缀：保持无后缀（Quick Look 走兜底页，与 Finder 一致）
        let plain = QuickLookCache.expectedFile(
            root: root, connectionID: connectionID,
            entry: remoteEntry("Makefile", size: 10, modified: stamp))
        #expect(plain.pathExtension.isEmpty)
        #expect(plain.lastPathComponent == "Makefile-10-1700000000")

        // 点开头且无后缀的隐藏文件：不得被当成「扩展名为文件名」
        let hidden = QuickLookCache.expectedFile(
            root: root, connectionID: connectionID,
            entry: remoteEntry(".bashrc", size: 10, modified: stamp))
        #expect(hidden.lastPathComponent.hasPrefix(".bashrc-10-1700000000"))
        #expect(hidden.pathExtension.isEmpty)
    }

    @Test("版本键：size 或 mtime 变化 → 不同缓存文件")
    func versionKeyChanges() {
        let connectionID = UUID()
        let root = URL(fileURLWithPath: "/tmp/ql-root")
        let old = remoteEntry("f.bin", size: 100, modified: Date(timeIntervalSince1970: 1_700_000_000))
        let resized = remoteEntry("f.bin", size: 200, modified: Date(timeIntervalSince1970: 1_700_000_000))
        let retouched = remoteEntry("f.bin", size: 100, modified: Date(timeIntervalSince1970: 1_700_000_100))
        let base = QuickLookCache.expectedFile(root: root, connectionID: connectionID, entry: old).lastPathComponent
        #expect(QuickLookCache.expectedFile(root: root, connectionID: connectionID, entry: resized).lastPathComponent != base)
        #expect(QuickLookCache.expectedFile(root: root, connectionID: connectionID, entry: retouched).lastPathComponent != base)
    }

    @Test("版本标识缺失：路径唯一且不重复（本次必新鲜），且不可复用")
    func unknownVersionNeverReused() {
        let connectionID = UUID()
        let root = URL(fileURLWithPath: "/tmp/ql-root")
        let entry = remoteEntry("noattrs.txt", size: nil, modified: nil)
        let first = QuickLookCache.expectedFile(root: root, connectionID: connectionID, entry: entry)
        let second = QuickLookCache.expectedFile(root: root, connectionID: connectionID, entry: entry)
        #expect(first.lastPathComponent != second.lastPathComponent)
        #expect(QuickLookCache.reusableFile(root: root, connectionID: connectionID, entry: entry) == nil)
    }

    @Test("可复用判定：键命中且文件存在才复用")
    func reusableRequiresExistingFile() throws {
        let connectionID = UUID()
        let root = makeRoot()
        let entry = remoteEntry("cached.png", size: 5, modified: Date(timeIntervalSince1970: 1_700_000_000))
        #expect(QuickLookCache.reusableFile(root: root, connectionID: connectionID, entry: entry) == nil)
        let dir = try QuickLookCache.ensureDir(root: root, connectionID: connectionID)
        let expected = QuickLookCache.expectedFile(root: root, connectionID: connectionID, entry: entry)
        try Data("hello".utf8).write(to: expected)
        #expect(QuickLookCache.reusableFile(root: root, connectionID: connectionID, entry: entry) == expected)
        #expect(dir.path.contains("conn-\(connectionID.uuidString)"))
    }

    @Test("过期清理：只删超龄文件，新文件保留；全量清空目录")
    func staleAndFullCleanup() throws {
        let root = makeRoot()
        let connectionID = UUID()
        let dir = try QuickLookCache.ensureDir(root: root, connectionID: connectionID)
        let stale = dir.appendingPathComponent("old.txt")
        let fresh = dir.appendingPathComponent("new.txt")
        try Data("a".utf8).write(to: stale)
        try Data("b".utf8).write(to: fresh)
        // 手动把 old 的修改时间拨回 30 天前
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-30 * 86_400)],
                                              ofItemAtPath: stale.path)
        let removed = QuickLookCache.cleanStale(root: root, olderThan: 7 * 86_400)
        #expect(removed == 1)
        #expect(!FileManager.default.fileExists(atPath: stale.path))
        #expect(FileManager.default.fileExists(atPath: fresh.path))

        QuickLookCache.cleanAll(root: root)
        #expect(!FileManager.default.fileExists(atPath: root.path))
    }
}

@MainActor
@Suite("快速查看 控制器")
struct QuickLookControllerTests {

    private func makeRoot() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("ql-ctrl-tests-\(UUID().uuidString)", isDirectory: true)
    }

    /// 跨隔离计数的最小箱子（fetch 在全局执行器上运行）
    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func increment() { lock.lock(); value += 1; lock.unlock() }
        var current: Int { lock.withLock { value } }
    }

    @Test("打开守卫：刚打开的 0.35s 内忽略重复 Space 触发（否则面板闪现即关）")
    func openGuardWindow() {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        #expect(QuickLookController.isWithinOpenGuard(openedAt: nil, now: base) == false)
        #expect(QuickLookController.isWithinOpenGuard(openedAt: base, now: base) == true)
        #expect(QuickLookController.isWithinOpenGuard(openedAt: base,
                                                      now: base.addingTimeInterval(0.1)) == true)
        #expect(QuickLookController.isWithinOpenGuard(openedAt: base,
                                                      now: base.addingTimeInterval(0.34)) == true)
        #expect(QuickLookController.isWithinOpenGuard(openedAt: base,
                                                      now: base.addingTimeInterval(0.5)) == false)
    }

    @Test("本地目标：直接解析真实 URL，不产生缓存副本")
    func resolvesLocalWithoutCopy() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ql-local-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("photo.jpg")
        try Data("fake-jpeg".utf8).write(to: file)

        let controller = QuickLookController()
        controller.cacheRoot = makeRoot()
        let url = try await controller.ensureLocalURL(QuickLookTarget(origin: .local(file)))
        #expect(url == file)
    }

    @Test("本地文件缺失：明确报错（不静默）")
    func localMissingFails() async {
        let controller = QuickLookController()
        controller.cacheRoot = makeRoot()
        let missing = URL(fileURLWithPath: "/tmp/ql-missing-\(UUID().uuidString).png")
        do {
            _ = try await controller.ensureLocalURL(QuickLookTarget(origin: .local(missing)))
            Issue.record("缺失文件应抛错")
        } catch {
            #expect(error.localizedDescription.contains("不存在"))
        }
    }

    @Test("远程目标：下载进版本键缓存路径；进度为真实字节；第二次解析复用缓存（fetch 只调一次）")
    func remoteDownloadThenReuse() async throws {
        let controller = QuickLookController()
        let root = makeRoot()
        controller.cacheRoot = root
        let connectionID = UUID()
        let entry = RemoteEntry(name: "doc.pdf", longname: "doc.pdf", isDirectory: false, isSymlink: false,
                                size: 8, permissions: 0o100644,
                                modificationDate: Date(timeIntervalSince1970: 1_700_000_000),
                                absolutePath: "/srv/doc.pdf")
        let target = QuickLookTarget(origin: .remote(connectionID: connectionID, entry: entry))

        let calls = Counter()
        controller.fetch = { _, destination, progress in
            calls.increment()
            try Data("12345678".utf8).write(to: destination)
            progress(4, 8)
            progress(8, 8)
        }
        let url = try await controller.ensureLocalURL(target)
        #expect(calls.current == 1)
        #expect(url.path.contains("conn-\(connectionID.uuidString)"))
        #expect(url.lastPathComponent.contains("doc-"))
        #expect(url.pathExtension == "pdf")
        #expect(String(data: try Data(contentsOf: url), encoding: .utf8) == "12345678")

        // 同版本条目再次解析：命中缓存，fetch 不再被调用
        _ = try await controller.ensureLocalURL(target)
        #expect(calls.current == 1)
    }

    @Test("半截缓存不复用：大小与远端不符即视为无效（否则面板读到坏文件）")
    func partialCacheIsNotReused() throws {
        let connectionID = UUID()
        let root = makeRoot()
        let entry = RemoteEntry(name: "movie.pdf", longname: "movie.pdf", isDirectory: false, isSymlink: false,
                                size: 10, permissions: 0o100644,
                                modificationDate: Date(timeIntervalSince1970: 1_700_000_000),
                                absolutePath: "/srv/movie.pdf")
        let dir = try QuickLookCache.ensureDir(root: root, connectionID: connectionID)
        let expected = QuickLookCache.expectedFile(root: root, connectionID: connectionID, entry: entry)
        #expect(expected.deletingLastPathComponent().path == dir.path)

        try Data("12345".utf8).write(to: expected)          // 半截
        #expect(QuickLookCache.reusableFile(root: root, connectionID: connectionID, entry: entry) == nil)

        try Data("1234567890".utf8).write(to: expected)     // 完整
        #expect(QuickLookCache.reusableFile(root: root, connectionID: connectionID, entry: entry) == expected)
    }

    @Test("下载失败：删除半截落盘文件，不留残余缓存")
    func failedDownloadLeavesNoPartialFile() async throws {
        let controller = QuickLookController()
        let root = makeRoot()
        controller.cacheRoot = root
        let connectionID = UUID()
        let entry = RemoteEntry(name: "doc.pdf", longname: "doc.pdf", isDirectory: false, isSymlink: false,
                                size: 100, permissions: 0o100644,
                                modificationDate: Date(timeIntervalSince1970: 1_700_000_000),
                                absolutePath: "/srv/doc.pdf")
        let destination = QuickLookCache.expectedFile(root: root, connectionID: connectionID, entry: entry)
        _ = try QuickLookCache.ensureDir(root: root, connectionID: connectionID)
        try Data("stale".utf8).write(to: destination)       // 上次中断的残留

        controller.fetch = { _, dest, _ in
            try Data("half".utf8).write(to: dest)
            throw QuickLookError.fetchUnavailable
        }
        do {
            _ = try await controller.ensureLocalURL(.init(origin: .remote(connectionID: connectionID, entry: entry)))
            Issue.record("下载失败应抛错")
        } catch {
            #expect(!FileManager.default.fileExists(atPath: destination.path))
        }
    }

    @Test("远程版本变化：新缓存路径，重新下载")
    func remoteVersionChangeRedownloads() async throws {
        let controller = QuickLookController()
        let root = makeRoot()
        controller.cacheRoot = root
        let connectionID = UUID()
        let v1 = RemoteEntry(name: "f.txt", longname: "f.txt", isDirectory: false, isSymlink: false,
                             size: 3, permissions: 0o100644,
                             modificationDate: Date(timeIntervalSince1970: 1_700_000_000),
                             absolutePath: "/srv/f.txt")
        let v2 = RemoteEntry(name: "f.txt", longname: "f.txt", isDirectory: false, isSymlink: false,
                             size: 3, permissions: 0o100644,
                             modificationDate: Date(timeIntervalSince1970: 1_700_000_500),
                             absolutePath: "/srv/f.txt")
        controller.fetch = { target, destination, _ in
            guard case .remote(_, let entry) = target.origin else { return }
            let content = entry.modificationDate == v1.modificationDate ? "old" : "new"
            try Data(content.utf8).write(to: destination)
        }
        let url1 = try await controller.ensureLocalURL(.init(origin: .remote(connectionID: connectionID, entry: v1)))
        let url2 = try await controller.ensureLocalURL(.init(origin: .remote(connectionID: connectionID, entry: v2)))
        #expect(url1.path != url2.path)
        #expect(String(data: try Data(contentsOf: url2), encoding: .utf8) == "new")
    }

    @Test("下载被取消：传播取消错误，不把半截文件当成功")
    func remoteDownloadCancelled() async throws {
        let controller = QuickLookController()
        controller.cacheRoot = makeRoot()
        let connectionID = UUID()
        let entry = RemoteEntry(name: "big.bin", longname: "big.bin", isDirectory: false, isSymlink: false,
                                size: 999_999, permissions: 0o100644,
                                modificationDate: Date(timeIntervalSince1970: 1_700_000_000),
                                absolutePath: "/srv/big.bin")
        controller.fetch = { _, _, _ in
            try await Task.sleep(for: .seconds(30))
        }
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                do {
                    _ = try await controller.ensureLocalURL(.init(origin: .remote(connectionID: connectionID, entry: entry)))
                    Issue.record("取消后应抛错")
                } catch is CancellationError {
                    // 预期
                } catch {
                    Issue.record("应传播 CancellationError，实际 \(error)")
                }
            }
            // 给下载一点启动时间，然后取消整组
            try? await Task.sleep(for: .milliseconds(100))
            group.cancelAll()
        }
    }

    @Test("进度转发：真实字节与总量（未知总量如实为 nil）")
    func progressForwarded() async throws {
        let controller = QuickLookController()
        controller.cacheRoot = makeRoot()
        let connectionID = UUID()
        let entry = RemoteEntry(name: "g.txt", longname: "g.txt", isDirectory: false, isSymlink: false,
                                size: 4, permissions: 0o100644,
                                modificationDate: Date(timeIntervalSince1970: 1_700_000_000),
                                absolutePath: "/srv/g.txt")
        // 直接调 ensureLocalURL（不走面板）：进度回调为异步 Task，轮询等待最后一次
        // 回执（4 字节）落地；.ready 只在 open/navigate 的 revealCurrent 里设置
        controller.fetch = { _, destination, progress in
            progress(2, nil)
            try Data("abcd".utf8).write(to: destination)
            progress(4, nil)
        }
        let task = Task { try await controller.ensureLocalURL(.init(origin: .remote(connectionID: connectionID, entry: entry))) }
        _ = try await task.value

        var finalPhase: QuickLookController.Phase?
        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline {
            if case .downloading(_, let downloaded, _) = controller.phase, downloaded == 4 {
                finalPhase = controller.phase
                break
            }
            await Task.yield()
        }
        #expect(finalPhase == .downloading(name: "g.txt", downloaded: 4, total: nil))
    }
}
