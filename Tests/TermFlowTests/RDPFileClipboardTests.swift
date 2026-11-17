import Testing
import Foundation
import TermFlowFreeRDP

/// v0.28.40：RDP 双向文件剪贴板 —— 本地列表构造与开关（C 层可测部分）。
///
/// 覆盖：
/// - 单文件 / 多文件 / 目录递归展开（顺序确定：顶层按粘贴板顺序，目录内按名排序）
/// - 服务器可见名格式（`dir\sub\file`，不含 '/'，无 `..` 组件）
/// - 符号链接跳过（不把链接目标内容发给远程）
/// - 超长文件名整体回退（宁可退化纯文本，也不让列表与内容错位）
/// - 条目数上限截断、开关关闭零副作用、文本通告清空文件列表
///
/// 不在本套件内：真实通道协商与内容传输（需真机 Windows；见验收报告实测项）、
/// Win→Mac 的路径校验（FreeRDP 内部 `apple_local_relative_path` 已拒绝
/// `/`、`.`、`..` 组件，属库内实现，本工程不重复实现）。
@Suite(.serialized)  // freerdp 全局初始化非并发安全（同 Phase 2/3/4）
final class RDPFileClipboardTests {

    private func makeEngine(fileClipboard: Bool) -> OpaquePointer? {
        var params = TFRDPConnectionParams()
        return "127.0.0.1".withCString { host in
            "user".withCString { user in
                "pass".withCString { pass in
                    params.host = host
                    params.username = user
                    params.password = pass
                    params.port = 1
                    params.initialWidth = 320
                    params.initialHeight = 200
                    guard let e = tfrdp_engine_create(&params, nil, nil, nil, nil, nil, nil, nil)
                    else { return nil }
                    tfrdp_engine_set_file_clipboard(e, fileClipboard, nil, nil, nil)
                    return e
                }
            }
        }
    }

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("termflow-clip-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func uriLine(_ path: String) -> String {
        "file://" + path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed)!
    }

    private func entryNames(_ engine: OpaquePointer) -> [String] {
        let total = tfrdp_debug_local_entry_count(engine)
        var names: [String] = []
        var buffer = [CChar](repeating: 0, count: 1024)
        for i in 0..<total {
            if tfrdp_debug_local_entry_name(engine, i, &buffer, buffer.count) {
                names.append(String(cString: buffer))
            }
        }
        return names
    }

    @Test("单文件：1 个顶层条目")
    func singleFile() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("a.txt")
        try Data("hello".utf8).write(to: file)

        guard let e = makeEngine(fileClipboard: true) else {
            Issue.record("引擎创建失败")
            return
        }
        defer { tfrdp_engine_destroy(e) }

        let top = tfrdp_debug_build_local_files(e, uriLine(file.path))
        #expect(top == 1)
        #expect(tfrdp_debug_local_entry_count(e) == 1)
        #expect(entryNames(e) == ["a.txt"])
    }

    @Test("多文件：顶层顺序与粘贴板顺序一致")
    func multipleFiles() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let b = dir.appendingPathComponent("b.txt")
        let a = dir.appendingPathComponent("a.txt")
        try Data("b".utf8).write(to: b)
        try Data("a".utf8).write(to: a)

        guard let e = makeEngine(fileClipboard: true) else {
            Issue.record("引擎创建失败")
            return
        }
        defer { tfrdp_engine_destroy(e) }

        let list = uriLine(b.path) + "\r\n" + uriLine(a.path) + "\r\n"
        let top = tfrdp_debug_build_local_files(e, list)
        #expect(top == 2)
        #expect(entryNames(e) == ["b.txt", "a.txt"], "顶层按粘贴板顺序，不做字母重排")
    }

    @Test("文件夹：递归展开为 dir\\sub\\file，目录在子项之前")
    func directoryExpansion() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let sub = dir.appendingPathComponent("docs/sub", isDirectory: true)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        try Data("1".utf8).write(to: dir.appendingPathComponent("docs/b.txt"))
        try Data("2".utf8).write(to: dir.appendingPathComponent("docs/a.txt"))
        try Data("3".utf8).write(to: sub.appendingPathComponent("c.txt"))

        guard let e = makeEngine(fileClipboard: true) else {
            Issue.record("引擎创建失败")
            return
        }
        defer { tfrdp_engine_destroy(e) }

        let top = tfrdp_debug_build_local_files(e, uriLine(dir.appendingPathComponent("docs").path))
        #expect(top == 1, "顶层只有被复制的文件夹本身")
        let names = entryNames(e)
        #expect(names == ["docs", "docs\\a.txt", "docs\\b.txt", "docs\\sub", "docs\\sub\\c.txt"],
                "目录先于子项；同层按名排序（a/b/sub）")
    }

    @Test("相对名不含路径穿越组件")
    func noTraversalComponents() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data("x".utf8).write(to: dir.appendingPathComponent("ok.txt"))

        guard let e = makeEngine(fileClipboard: true) else {
            Issue.record("引擎创建失败")
            return
        }
        defer { tfrdp_engine_destroy(e) }

        _ = tfrdp_debug_build_local_files(e, uriLine(dir.appendingPathComponent("ok.txt").path))
        for name in entryNames(e) {
            for component in name.split(separator: "\\") {
                #expect(component != "." && component != ".." && !component.isEmpty)
            }
        }
    }

    @Test("符号链接：跳过（不发送链接目标内容）")
    func skipsSymlinks() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let target = dir.appendingPathComponent("real.txt")
        try Data("secret".utf8).write(to: target)
        let link = dir.appendingPathComponent("link.txt")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)

        guard let e = makeEngine(fileClipboard: true) else {
            Issue.record("引擎创建失败")
            return
        }
        defer { tfrdp_engine_destroy(e) }

        let top = tfrdp_debug_build_local_files(e, uriLine(link.path))
        #expect(top == 0, "符号链接不进入列表")
        #expect(tfrdp_debug_local_entry_count(e) == 0)
    }

    @Test("超长相对路径：整体回退，不留半份列表")
    func rejectsOverlongName() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        // 单层组件受文件系统 255 字节限制，用多层嵌套让「服务器可见相对名」超过 259
        var deep = dir
        for i in 0..<5 {
            deep = deep.appendingPathComponent(String(repeating: "d\(i)", count: 30),
                                              isDirectory: true)
        }
        try FileManager.default.createDirectory(at: deep, withIntermediateDirectories: true)
        try Data("y".utf8).write(to: deep.appendingPathComponent("leaf.txt"))

        guard let e = makeEngine(fileClipboard: true) else {
            Issue.record("引擎创建失败")
            return
        }
        defer { tfrdp_engine_destroy(e) }

        // 从最外层目录开始展开，相对名 = d0..\d1..\...\leaf.txt（> 259 字符）
        let outer = dir.appendingPathComponent(String(repeating: "d0", count: 30))
        let top = tfrdp_debug_build_local_files(e, uriLine(outer.path))
        #expect(top == 0, "任一名字超出 RDP 260 字符限制 → 整体回退纯文本")
        #expect(tfrdp_debug_local_entry_count(e) == 0)
    }

    @Test("超过条目上限：截断到 8192 且不越界")
    func capsEntryCount() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let bulk = dir.appendingPathComponent("bulk", isDirectory: true)
        try FileManager.default.createDirectory(at: bulk, withIntermediateDirectories: true)
        for i in 0..<9000 {
            FileManager.default.createFile(
                atPath: bulk.appendingPathComponent("f\(i).txt").path, contents: Data("x".utf8))
        }

        guard let e = makeEngine(fileClipboard: true) else {
            Issue.record("引擎创建失败")
            return
        }
        defer { tfrdp_engine_destroy(e) }

        _ = tfrdp_debug_build_local_files(e, uriLine(bulk.path))
        let total = tfrdp_debug_local_entry_count(e)
        #expect(total == 8192, "硬上限保护内存：实际 \(total)")
    }

    @Test("开关关闭：构造返回 0，无副作用")
    func disabledProducesNothing() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("a.txt")
        try Data("x".utf8).write(to: file)

        guard let e = makeEngine(fileClipboard: false) else {
            Issue.record("引擎创建失败")
            return
        }
        defer { tfrdp_engine_destroy(e) }

        #expect(tfrdp_debug_build_local_files(e, uriLine(file.path)) == 0)
        #expect(tfrdp_debug_local_entry_count(e) == 0)
        #expect(tfrdp_engine_remote_file_count(e) == 0)
    }

    @Test("文本通告清空文件列表（不回传旧文件）")
    func textNotifyClearsFiles() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("a.txt")
        try Data("x".utf8).write(to: file)

        guard let e = makeEngine(fileClipboard: true) else {
            Issue.record("引擎创建失败")
            return
        }
        defer { tfrdp_engine_destroy(e) }

        #expect(tfrdp_debug_build_local_files(e, uriLine(file.path)) == 1)
        tfrdp_engine_notify_clipboard_changed(e, true)
        #expect(tfrdp_debug_local_entry_count(e) == 0, "本地复制文本后旧文件列表必须失效")
    }

    @Test("空粘贴板：清空既有列表")
    func emptyListClears() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("a.txt")
        try Data("x".utf8).write(to: file)

        guard let e = makeEngine(fileClipboard: true) else {
            Issue.record("引擎创建失败")
            return
        }
        defer { tfrdp_engine_destroy(e) }

        #expect(tfrdp_debug_build_local_files(e, uriLine(file.path)) == 1)
        #expect(tfrdp_debug_build_local_files(e, nil) == 0)
        #expect(tfrdp_debug_local_entry_count(e) == 0)
    }

    // MARK: - 场景基准（大文件 / 大量小文件）

    @Test("基准：大量小文件（5000 个）列表构造耗时与内存估算")
    func benchmarkManySmallFiles() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let bulk = dir.appendingPathComponent("bulk", isDirectory: true)
        try FileManager.default.createDirectory(at: bulk, withIntermediateDirectories: true)
        for i in 0..<5000 {
            FileManager.default.createFile(
                atPath: bulk.appendingPathComponent("file-\(i).txt").path,
                contents: Data("x".utf8))
        }

        guard let e = makeEngine(fileClipboard: true) else {
            Issue.record("引擎创建失败")
            return
        }
        defer { tfrdp_engine_destroy(e) }

        let start = Date()
        let top = tfrdp_debug_build_local_files(e, uriLine(bulk.path))
        let elapsed = Date().timeIntervalSince(start)
        let entries = tfrdp_debug_local_entry_count(e)
        // 估算：entry(3 指针+bool≈32B) + FILEDESCRIPTORW(592B) 每项
        let estimatedBytes = Int(entries) * (32 + 592)
        print(String(format: "[clipbench] small=5000 top=%u entries=%u build=%.3fs mem≈%.1fMB",
                     top, entries, elapsed, Double(estimatedBytes) / 1_048_576))
        #expect(top == 1)
        #expect(entries == 5001, "bulk 目录自身 + 5000 文件")
        #expect(elapsed < 5.0, "列表构造不做内容读取，5 秒内必须完成")
    }

    @Test("基准：大文件（512MB 稀疏）列表构造只 stat，不读内容")
    func benchmarkLargeFile() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let big = dir.appendingPathComponent("big.bin")
        FileManager.default.createFile(atPath: big.path, contents: nil)
        let fh = try FileHandle(forWritingTo: big)
        try fh.truncate(atOffset: 512 * 1024 * 1024)  // 稀疏文件，不实际占 512MB
        try fh.close()

        guard let e = makeEngine(fileClipboard: true) else {
            Issue.record("引擎创建失败")
            return
        }
        defer { tfrdp_engine_destroy(e) }

        let start = Date()
        let top = tfrdp_debug_build_local_files(e, uriLine(big.path))
        let elapsed = Date().timeIntervalSince(start)
        let attrs = try FileManager.default.attributesOfItem(atPath: big.path)
        let size = (attrs[.size] as? NSNumber)?.intValue ?? 0
        print(String(format: "[clipbench] large=512MB sparse top=%u realSize=%d build=%.3fs",
                     top, size, elapsed))
        #expect(top == 1)
        #expect(elapsed < 0.5, "512MB 文件不应被读取，列表构造应为毫秒级")
    }

    @Test("进度：总字节数按文件大小累计（目录不计）")
    func transferTotalBytes() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let sub = dir.appendingPathComponent("sub", isDirectory: true)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        try Data(repeating: 0x41, count: 5).write(to: dir.appendingPathComponent("a.txt"))
        try Data(repeating: 0x42, count: 7).write(to: sub.appendingPathComponent("c.txt"))

        guard let e = makeEngine(fileClipboard: true) else {
            Issue.record("引擎创建失败")
            return
        }
        defer { tfrdp_engine_destroy(e) }

        #expect(tfrdp_debug_build_local_files(e, uriLine(dir.path)) == 1)
        #expect(tfrdp_debug_local_total_bytes(e) == 12, "5 + 7，目录本身计 0")
        #expect(tfrdp_debug_local_sent_bytes(e) == 0)
    }

    @Test("进度：重复/乱序/越界请求不超计，可重置")
    func transferProgressAccounting() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("a.bin")
        try Data(repeating: 0x43, count: 10).write(to: file)

        guard let e = makeEngine(fileClipboard: true) else {
            Issue.record("引擎创建失败")
            return
        }
        defer { tfrdp_engine_destroy(e) }

        #expect(tfrdp_debug_build_local_files(e, uriLine(file.path)) == 1)
        #expect(tfrdp_debug_local_total_bytes(e) == 10)

        // 前 4 字节 → 4
        #expect(tfrdp_debug_note_file_served(e, 0, 0, 4))
        #expect(tfrdp_debug_local_sent_bytes(e) == 4)
        // 重复请求同一区间：不增加
        #expect(!tfrdp_debug_note_file_served(e, 0, 0, 4))
        #expect(tfrdp_debug_local_sent_bytes(e) == 4)
        // 继续到 10 字节
        #expect(tfrdp_debug_note_file_served(e, 0, 4, 6))
        #expect(tfrdp_debug_local_sent_bytes(e) == 10)
        // 超出文件长度：封顶，不超计
        #expect(!tfrdp_debug_note_file_served(e, 0, 10, 99))
        #expect(tfrdp_debug_local_sent_bytes(e) == 10)
        // 越界索引
        #expect(!tfrdp_debug_note_file_served(e, 99, 0, 1))

        tfrdp_debug_reset_transfer_progress(e)
        #expect(tfrdp_debug_local_sent_bytes(e) == 0)
        #expect(tfrdp_debug_local_total_bytes(e) == 10, "重置批次不清列表")
    }
}