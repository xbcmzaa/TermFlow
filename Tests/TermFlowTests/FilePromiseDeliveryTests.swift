import Foundation
import Testing
import AppKit
@testable import TermFlow

// MARK: - P8-F 远程多条目交付（NSFilePromiseProvider 端到端）
//
// 用进程内 SFTP 服务端跑真实的「承诺 → 传输队列下载 → 落到目标 URL」整条链路：
// 单文件 / 多文件（互不串位）/ 目录树（空目录、零字节、深层）/ 部分失败 /
// 连接中断 / 同名条目。

@MainActor
@Suite(.serialized)
struct FilePromiseDeliveryTests {

    // MARK: 夹具

    /// 判定**本次拖拽**是否留下暂存容器。
    ///
    /// 为什么不再扫 Caches/TermFlow/drag-out 的全局目录：套件并行运行时，
    /// 别的用例正在同一个根目录下建容器，按「全局快照 + 新增条目」断言必然误报
    /// （实测单跑 13/13 绿、并行回归必红）。这里改为读承诺自己记录的
    /// stagingContainer —— 精确到这一条拖拽，与他人无关。
    private func leftoverStaging(_ item: FileDragItem) -> String? {
        guard let container = item.promise?.lastStagingContainer else {
            return "未记录暂存容器（无法判定是否清理）"
        }
        return FileManager.default.fileExists(atPath: container.path)
            ? container.lastPathComponent : nil
    }

    private func entry(_ h: TransferHarness,
                       _ relative: String,
                       isDirectory: Bool = false) -> RemoteEntry {
        let path = h.remotePath(relative)
        let name = (relative as NSString).lastPathComponent
        var size: UInt64?
        if !isDirectory,
           let values = try? URL(fileURLWithPath: path).resourceValues(forKeys: [.fileSizeKey]),
           let bytes = values.fileSize {
            size = UInt64(bytes)
        }
        return RemoteEntry(name: name,
                           longname: name,
                           isDirectory: isDirectory,
                           isSymlink: false,
                           size: size,
                           permissions: isDirectory ? 0o040755 : 0o100644,
                           modificationDate: Date(),
                           absolutePath: path)
    }

    private func makeDestination() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("promise-dest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// 模拟 Finder：向承诺对象要文件名，再让 AppKit 让源写入目标 URL
    private func deliver(_ item: FileDragItem, into directory: URL) async throws -> URL {
        let promise = try #require(item.promise)
        let provider = try #require(item.writer as? NSFilePromiseProvider)
        let name = promise.filePromiseProvider(provider, fileNameForType: provider.fileType ?? "")
        #expect(name == item.name, "承诺文件名必须与远端条目一致")
        let destination = directory.appendingPathComponent(name)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            promise.filePromiseProvider(provider, writePromiseTo: destination) { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            }
        }
        return destination
    }

    // MARK: 单文件

    @Test("单文件：内容逐字节一致，来源经传输队列")
    func singleFile() async throws {
        let h = try await TransferHarness.make()
        defer { Task { await h.shutdown() } }

        let payload = TransferFixtures.payload(bytes: 96_000, seed: 3)
        try TransferFixtures.write(payload, to: URL(fileURLWithPath: h.remotePath("single.bin")))

        let batch = FileDragBatch(kind: .remotePromise, ids: [h.remotePath("single.bin")])
        let item = RemoteDragProvider.make(entry: entry(h, "single.bin"), session: h.session, batch: batch)
        let dest = try makeDestination()
        let url = try await deliver(item, into: dest)

        #expect(try Data(contentsOf: url) == payload)
        #expect(batch.summary == "拖出完成：1 项")
        let leftover = leftoverStaging(item)
        #expect(leftover == nil, "交付完成后不应留下暂存容器：\(leftover ?? "")")

        // 必须真的进过队列（可取消、可在传输中心看到），而不是绕开调度直连下载
        let jobs = TransferManager.shared.jobs(for: h.session.config.id)
            .filter { $0.sourceName == "single.bin" }
        #expect(!jobs.isEmpty)
        #expect(jobs.allSatisfy { $0.state == .done })
    }

    @Test("零字节文件：交付空文件而不是失败")
    func zeroByteFile() async throws {
        let h = try await TransferHarness.make()
        defer { Task { await h.shutdown() } }
        try TransferFixtures.write(Data(), to: URL(fileURLWithPath: h.remotePath("empty.txt")))

        let item = RemoteDragProvider.make(entry: entry(h, "empty.txt"), session: h.session, batch: nil)
        let url = try await deliver(item, into: try makeDestination())
        #expect(try Data(contentsOf: url).isEmpty)
    }

    @Test("大文件（跨多个 32KB 读块）：不截断")
    func largeFile() async throws {
        let h = try await TransferHarness.make()
        defer { Task { await h.shutdown() } }
        let payload = TransferFixtures.payload(bytes: 900_000, seed: 11)
        try TransferFixtures.write(payload, to: URL(fileURLWithPath: h.remotePath("big.bin")))

        let item = RemoteDragProvider.make(entry: entry(h, "big.bin"), session: h.session, batch: nil)
        let url = try await deliver(item, into: try makeDestination())
        #expect(try Data(contentsOf: url) == payload)
    }

    // MARK: 多文件

    @Test("多文件：每个条目独立交付，内容不串位")
    func multipleFilesDoNotCrossContaminate() async throws {
        let h = try await TransferHarness.make()
        defer { Task { await h.shutdown() } }

        let names = ["one.txt", "two.txt", "three.txt"]
        let payloads = names.enumerated().map { index, _ in
            TransferFixtures.payload(bytes: 5_000 + index * 1_000, seed: UInt8(20 + index))
        }
        for (name, payload) in zip(names, payloads) {
            try TransferFixtures.write(payload, to: URL(fileURLWithPath: h.remotePath(name)))
        }

        let batch = FileDragBatch(kind: .remotePromise, ids: names.map { h.remotePath($0) })
        let items = names.map {
            RemoteDragProvider.make(entry: entry(h, $0), session: h.session, batch: batch)
        }
        // 一次拖拽的 N 个条目 = N 个 pasteboard item
        #expect(items.count == 3)
        #expect(Set(items.map(\.name)) == Set(names))

        let dest = try makeDestination()
        async let first = deliver(items[0], into: dest)
        async let second = deliver(items[1], into: dest)
        async let third = deliver(items[2], into: dest)
        let urls = try await [first, second, third]

        for (index, name) in names.enumerated() {
            #expect(urls[index].lastPathComponent == name)
            #expect(try Data(contentsOf: urls[index]) == payloads[index], "\(name) 内容必须属于它自己")
        }
        #expect(batch.summary == "拖出完成：3 项")
    }

    @Test("同级同名（来自不同远端目录）：各自独立交付，互不覆盖")
    func sameNameFromDifferentDirectories() async throws {
        let h = try await TransferHarness.make()
        defer { Task { await h.shutdown() } }

        let firstPayload = Data("first-version".utf8)
        let secondPayload = Data("second-version-longer".utf8)
        try TransferFixtures.write(firstPayload, to: URL(fileURLWithPath: h.remotePath("a/dup.txt")))
        try TransferFixtures.write(secondPayload, to: URL(fileURLWithPath: h.remotePath("b/dup.txt")))

        let batch = FileDragBatch(kind: .remotePromise,
                                  ids: [h.remotePath("a/dup.txt"), h.remotePath("b/dup.txt")])
        let one = RemoteDragProvider.make(entry: entry(h, "a/dup.txt"), session: h.session, batch: batch)
        let two = RemoteDragProvider.make(entry: entry(h, "b/dup.txt"), session: h.session, batch: batch)
        #expect(one.name == two.name)

        let destA = try makeDestination()
        let destB = try makeDestination()
        async let deliveredA = deliver(one, into: destA)
        async let deliveredB = deliver(two, into: destB)
        let urls = try await [deliveredA, deliveredB]

        #expect(try Data(contentsOf: urls[0]) == firstPayload)
        #expect(try Data(contentsOf: urls[1]) == secondPayload)
    }

    // MARK: 目录

    @Test("目录：递归树完整（空目录、零字节、深层嵌套、同级多文件）")
    func directoryTree() async throws {
        let h = try await TransferHarness.make()
        defer { Task { await h.shutdown() } }

        let root = "tree"
        try TransferFixtures.write(Data("top".utf8), to: URL(fileURLWithPath: h.remotePath("\(root)/top.txt")))
        try TransferFixtures.write(Data("nested".utf8), to: URL(fileURLWithPath: h.remotePath("\(root)/sub/nested.txt")))
        try TransferFixtures.write(TransferFixtures.payload(bytes: 40_000, seed: 5),
                                   to: URL(fileURLWithPath: h.remotePath("\(root)/sub/deep/data.bin")))
        try TransferFixtures.write(Data(), to: URL(fileURLWithPath: h.remotePath("\(root)/sub/empty-file.bin")))
        try TransferFixtures.write(Data("x".utf8), to: URL(fileURLWithPath: h.remotePath("\(root)/a.txt")))
        try TransferFixtures.write(Data("y".utf8), to: URL(fileURLWithPath: h.remotePath("\(root)/b.txt")))
        // 空目录：必须被交付（不是被静默丢掉）
        try FileManager.default.createDirectory(at: URL(fileURLWithPath: h.remotePath("\(root)/empty-folder")),
                                                withIntermediateDirectories: true)

        let item = RemoteDragProvider.make(entry: entry(h, root, isDirectory: true),
                                           session: h.session,
                                           batch: nil)
        #expect(item.isDirectory)
        let url = try await deliver(item, into: try makeDestination())

        let fm = FileManager.default
        var isDir: ObjCBool = false
        #expect(fm.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue)
        #expect(try String(contentsOf: url.appendingPathComponent("top.txt"), encoding: .utf8) == "top")
        #expect(try String(contentsOf: url.appendingPathComponent("sub/nested.txt"), encoding: .utf8) == "nested")
        #expect(try Data(contentsOf: url.appendingPathComponent("sub/deep/data.bin"))
                == TransferFixtures.payload(bytes: 40_000, seed: 5))
        #expect(try Data(contentsOf: url.appendingPathComponent("sub/empty-file.bin")).isEmpty)
        #expect(try String(contentsOf: url.appendingPathComponent("a.txt"), encoding: .utf8) == "x")
        #expect(try String(contentsOf: url.appendingPathComponent("b.txt"), encoding: .utf8) == "y")
        #expect(fm.fileExists(atPath: url.appendingPathComponent("empty-folder").path, isDirectory: &isDir)
                && isDir.boolValue)
        let leftover = leftoverStaging(item)
        #expect(leftover == nil, "交付完成后不应留下暂存容器：\(leftover ?? "")")
    }

    @Test("目录枚举失败：错误文案带上路径与原因（不交付空目录）")
    func directoryEnumerationFailureMessage() {
        let error = RemoteDragOutService.DragOutError.enumerationFailed("/remote/dir", "权限不足")
        #expect(error.localizedDescription.contains("/remote/dir"))
        #expect(error.localizedDescription.contains("权限不足"))
        // 连接断开的文案同样要说清「无法交付」，而不是让用户看到天书
        #expect(RemoteDragOutService.DragOutError.connectionClosed.localizedDescription.contains("连接已断开"))
    }

    // MARK: 失败与断开

    @Test("多文件中单文件失败：成功的仍然交付，失败的有明确错误")
    func partialFailure() async throws {
        let h = try await TransferHarness.make()
        defer { Task { await h.shutdown() } }

        let goodPayload = Data("good".utf8)
        try TransferFixtures.write(goodPayload, to: URL(fileURLWithPath: h.remotePath("good.txt")))

        let batch = FileDragBatch(kind: .remotePromise,
                                  ids: [h.remotePath("good.txt"), h.remotePath("missing.txt")])
        let good = RemoteDragProvider.make(entry: entry(h, "good.txt"), session: h.session, batch: batch)
        // 远端不存在的文件：大小未知
        let missing = RemoteDragProvider.make(
            entry: RemoteEntry(name: "missing.txt", longname: "missing.txt", isDirectory: false,
                               isSymlink: false, size: nil, permissions: 0o100644,
                               modificationDate: nil, absolutePath: h.remotePath("missing.txt")),
            session: h.session,
            batch: batch)

        let dest = try makeDestination()
        let delivered = try await deliver(good, into: dest)
        #expect(try Data(contentsOf: delivered) == goodPayload)

        var failure: Error?
        do {
            _ = try await deliver(missing, into: dest)
        } catch {
            failure = error
        }
        #expect(failure != nil, "缺失文件必须报错，不能静默产出空文件")
        #expect(!FileManager.default.fileExists(atPath: dest.appendingPathComponent("missing.txt").path))
        #expect(batch.summary.contains("成功 1 项"))
        #expect(batch.summary.contains("失败 1 项"))
    }

    @Test("连接已断开：立即明确失败（不无限等待）")
    func connectionClosed() async throws {
        let h = try await TransferHarness.make()
        try TransferFixtures.write(Data("x".utf8), to: URL(fileURLWithPath: h.remotePath("gone.txt")))

        let item = RemoteDragProvider.make(entry: entry(h, "gone.txt"), session: h.session, batch: nil)
        h.session.disconnect()
        defer { Task { await h.shutdown() } }

        var failure: Error?
        do {
            _ = try await deliver(item, into: try makeDestination())
        } catch {
            failure = error
        }
        #expect(failure != nil)
    }

    // MARK: 放弃后的迟到请求

    @Test("放弃拖拽之后迟到的写入请求被拒绝：不会偷偷起一条后台下载")
    func lateWriteAfterAbandonIsRejected() async throws {
        let h = try await TransferHarness.make()
        defer { Task { await h.shutdown() } }
        try TransferFixtures.write(TransferFixtures.payload(bytes: 4_096, seed: 11),
                                   to: URL(fileURLWithPath: h.remotePath("late.bin")))

        let batch = FileDragBatch(kind: .remotePromise, ids: [h.remotePath("late.bin")])
        let item = RemoteDragProvider.make(entry: entry(h, "late.bin"), session: h.session, batch: batch)
        let before = TransferManager.shared.jobs(for: h.session.config.id).count
        batch.markAbandoned()                     // 用户已经按 Esc / 目标拒绝

        let promise = try #require(item.promise)
        let provider = try #require(item.writer as? NSFilePromiseProvider)
        let dest = try makeDestination()
        let target = dest.appendingPathComponent(item.name)

        var rejected = false
        do {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                promise.filePromiseProvider(provider, writePromiseTo: target) { error in
                    if let error { c.resume(throwing: error) } else { c.resume() }
                }
            }
        } catch {
            rejected = true
        }

        #expect(rejected, "放弃之后到达的写入必须失败，而不是照常下载")
        #expect(!FileManager.default.fileExists(atPath: target.path), "不能把内容写到目标位置")
        let after = TransferManager.shared.jobs(for: h.session.config.id).count
        #expect(after == before, "放弃之后不该再往传输队列里加任务")
    }

    // MARK: 系统接收端（真机 Finder 用的同一套 API）

    /// Finder 内部把拖动板上的 file promise 转成 `NSFilePromiseReceiver` 再逐个收货。
    /// 这里把 N 个承诺写进一块 pasteboard，再用系统 API 读回接收器：
    /// 不需要鼠标，验证的是「系统确实把 N 个条目识别成 N 个独立承诺」。
    ///
    /// 注意一个 AppKit 硬限制（实测确认）：`receivePromisedFilesAtDestination:` 只允许在
    /// `-prepareForDragOperation:` / `-performDragOperation:` / `-concludeDragOperation:`
    /// 期间调用，否则直接抛 NSInternalInconsistencyException。
    /// 也就是说「真正把文件收下来」这一步**只能**发生在真实拖放会话里 ——
    /// 这正是 Finder 真机验收无法用单元测试替代的原因，不是我们偷懒。
    @Test("系统接收端：一次多条目拖动里的 N 个承诺都被识别为独立承诺")
    func systemReceiverSeesEveryPromise() async throws {
        let h = try await TransferHarness.make()
        defer { Task { await h.shutdown() } }

        var names: [String] = []
        for index in 1...3 {
            let name = "receiver-\(index).txt"
            try TransferFixtures.write(Data("payload-\(index)".utf8),
                                       to: URL(fileURLWithPath: h.remotePath(name)))
            names.append(name)
        }
        let items = names.map {
            RemoteDragProvider.make(entry: entry(h, $0), session: h.session, batch: nil)
        }

        let pasteboard = NSPasteboard(name: .init("p8f-receiver-\(UUID().uuidString)"))
        pasteboard.clearContents()
        let wrote = pasteboard.writeObjects(items.map(\.writer))
        #expect(wrote, "N 个承诺必须能同时存在于同一块拖动板")

        let receivers = (pasteboard.readObjects(forClasses: [NSFilePromiseReceiver.self], options: nil)
            as? [NSFilePromiseReceiver]) ?? []
        #expect(receivers.count == 3, "系统接收端应看到 3 个独立承诺，实际 \(receivers.count)")
    }

    // MARK: 落盘安全

    @Test("交付写入：替换同名目标、移走暂存文件、目录整棵落地")
    func deliveryReplacesExistingTarget() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("promise-write-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let staged = root.appendingPathComponent("staged.bin")
        try Data("new".utf8).write(to: staged)
        let destination = root.appendingPathComponent("out.bin")
        try Data("old".utf8).write(to: destination)

        try RemoteFilePromise.deliver(staged, to: destination)
        #expect(try Data(contentsOf: destination) == Data("new".utf8))
        #expect(!FileManager.default.fileExists(atPath: staged.path))

        // 目录：整棵搬过去
        let stagedDir = root.appendingPathComponent("staged-dir", isDirectory: true)
        try FileManager.default.createDirectory(at: stagedDir.appendingPathComponent("inner"),
                                                withIntermediateDirectories: true)
        try Data("i".utf8).write(to: stagedDir.appendingPathComponent("inner/x.txt"))
        let dirDestination = root.appendingPathComponent("delivered-dir", isDirectory: true)
        try RemoteFilePromise.deliver(stagedDir, to: dirDestination)
        #expect(try Data(contentsOf: dirDestination.appendingPathComponent("inner/x.txt")) == Data("i".utf8))
    }

    @Test("交付失败时目标已有内容必须原样保留（先删后移会丢用户的文件）")
    func deliveryFailureKeepsExistingTarget() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("promise-keep-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let destination = root.appendingPathComponent("keep.bin")
        try Data("用户的旧文件".utf8).write(to: destination)
        let missing = root.appendingPathComponent("never-staged.bin")

        var failed = false
        do { try RemoteFilePromise.deliver(missing, to: destination) } catch { failed = true }

        #expect(failed)
        #expect(try Data(contentsOf: destination) == Data("用户的旧文件".utf8))
    }
}
