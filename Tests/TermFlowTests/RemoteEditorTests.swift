import Foundation
import Testing
@testable import TermFlow

// MARK: - 文本编解码（纯逻辑）

@Suite("RemoteTextCodec")
struct RemoteTextCodecTests {

    @Test func 识别UTF8无BOM() throws {
        let data = Data("# 标题\n正文".utf8)
        let document = try #require(RemoteTextCodec.decode(data))
        #expect(document.encoding == .utf8)
        #expect(document.lineEnding == .lf)
        #expect(document.text == "# 标题\n正文")
    }

    @Test func 识别UTF8带BOM并保留() throws {
        var data = Data([0xEF, 0xBB, 0xBF])
        data.append(Data("hello".utf8))
        let document = try #require(RemoteTextCodec.decode(data))
        #expect(document.encoding == .utf8BOM)
        #expect(document.text == "hello", "BOM 不应进入编辑缓冲区")

        let encoded = try #require(RemoteTextCodec.encode(document.text,
                                                          encoding: document.encoding,
                                                          lineEnding: document.lineEnding))
        #expect(encoded.starts(with: [0xEF, 0xBB, 0xBF]), "保存必须写回 BOM")
        #expect(encoded.dropFirst(3) == Data("hello".utf8))
    }

    @Test func 识别CRLF并原样保存() throws {
        let data = Data("a\r\nb\r\nc".utf8)
        let document = try #require(RemoteTextCodec.decode(data))
        #expect(document.lineEnding == .crlf)
        #expect(document.text == "a\nb\nc", "内存中归一化为 LF，便于 TextEditor 处理")

        let encoded = try #require(RemoteTextCodec.encode(document.text,
                                                          encoding: .utf8,
                                                          lineEnding: .crlf))
        #expect(String(decoding: encoded, as: UTF8.self) == "a\r\nb\r\nc")
    }

    @Test func 识别CR并原样保存() throws {
        let document = try #require(RemoteTextCodec.decode(Data("x\ry".utf8)))
        #expect(document.lineEnding == .cr)
        let encoded = try #require(RemoteTextCodec.encode(document.text,
                                                          encoding: .utf8,
                                                          lineEnding: .cr))
        #expect(String(decoding: encoded, as: UTF8.self) == "x\ry")
    }

    @Test func 混合换行标记为mixed并保存为LF() throws {
        let document = try #require(RemoteTextCodec.decode(Data("a\r\nb\nc".utf8)))
        #expect(document.lineEnding == .mixed)
        #expect(document.lineEnding.separator == "\n")
    }

    @Test func 单行无换行不误判() throws {
        let document = try #require(RemoteTextCodec.decode(Data("one line".utf8)))
        #expect(document.lineEnding == .lf)
        #expect(document.endsWithNewline == false)
    }

    @Test func UTF16LE带BOM可读写() throws {
        var data = Data([0xFF, 0xFE])
        data.append("中文内容".data(using: .utf16LittleEndian) ?? Data())
        let document = try #require(RemoteTextCodec.decode(data))
        #expect(document.encoding == .utf16LE)
        #expect(document.text == "中文内容")

        let encoded = try #require(RemoteTextCodec.encode("改过了",
                                                          encoding: .utf16LE,
                                                          lineEnding: .lf))
        #expect(encoded.starts(with: [0xFF, 0xFE]))
        let roundTrip = try #require(String(data: encoded.dropFirst(2), encoding: .utf16LittleEndian))
        #expect(roundTrip == "改过了")
    }

    @Test func 二进制文件被拒绝() {
        // PNG 头 + 大量 NUL
        var data = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        data.append(Data(repeating: 0x00, count: 512))
        #expect(RemoteTextCodec.looksBinary(data))
        #expect(RemoteTextCodec.decode(data) == nil)
    }

    @Test func 控制字符比例高的文件按二进制处理() {
        var data = Data()
        data.append(contentsOf: [0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07])
        data.append(Data(repeating: 0x41, count: 10))
        #expect(RemoteTextCodec.looksBinary(data))
    }

    @Test func 空文件按空文本处理() throws {
        let document = try #require(RemoteTextCodec.decode(Data()))
        #expect(document.text.isEmpty)
        #expect(document.encoding == .utf8)
    }

    @Test func 编码幂等不叠加换行() throws {
        let once = try #require(RemoteTextCodec.encode("a\nb", encoding: .utf8, lineEnding: .crlf))
        let text = String(decoding: once, as: UTF8.self)
        let twice = try #require(RemoteTextCodec.encode(text, encoding: .utf8, lineEnding: .crlf))
        #expect(once == twice, "重复编码不能把 \\r\\n 变成 \\r\\r\\n")
    }

    @Test func 文件身份比较含指纹与时间容差() {
        let now = Date()
        let a = RemoteFileFingerprint.full(data: Data("hello".utf8))
        let b = RemoteFileFingerprint.full(data: Data("world".utf8))
        let base = RemoteFileSnapshot(size: 10, modified: now, fingerprint: a)
        #expect(base.matches(RemoteFileSnapshot(size: 10, modified: now.addingTimeInterval(0.4), fingerprint: a)))
        #expect(!base.matches(RemoteFileSnapshot(size: 10, modified: now, fingerprint: b)),
                "大小相同但内容不同必须判定为变化")
        #expect(!base.matches(RemoteFileSnapshot(size: 11, modified: now, fingerprint: a)))
    }

    @Test func 不同算法指纹永不相等() {
        let data = Data(repeating: 0x41, count: 1024)
        let full = RemoteFileFingerprint.full(data: data)
        let sampled = RemoteFileFingerprint.sampled(size: UInt64(data.count),
                                                    window: 512,
                                                    head: Data(data.prefix(512)),
                                                    tail: Data(data.suffix(512)))
        let now = Date()
        // 历史缺陷：两者曾是同一个 String 字段的不同格式，比较结果毫无意义
        #expect(!RemoteFileSnapshot(size: UInt64(data.count), modified: now, fingerprint: full)
            .matches(RemoteFileSnapshot(size: UInt64(data.count), modified: now, fingerprint: sampled)))
    }
}

// MARK: - 编辑会话（真实 SFTP 协议栈 + 文件系统服务端）

@Suite("RemoteEditorSession", .serialized)
@MainActor
struct RemoteEditorSessionTests {

    private func writeRemote(_ text: String, to h: TransferHarness, name: String) throws -> String {
        let path = h.remotePath(name)
        try TransferFixtures.write(Data(text.utf8), to: URL(fileURLWithPath: path))
        return path
    }

    @Test func 打开编辑保存_内容正确且无残留临时文件() async throws {
        let h = try await TransferHarness.make()
        defer { Task { await h.shutdown() } }

        let path = try writeRemote("第一行\n第二行\n", to: h, name: "notes.txt")
        let editor = RemoteEditorSession(session: h.session, remotePath: path, fileName: "notes.txt")
        await editor.load()

        #expect(editor.phase == .editing)
        #expect(editor.text == "第一行\n第二行\n")
        #expect(editor.encoding == .utf8)

        editor.text = "第一行\n第二行\n第三行\n"
        #expect(editor.hasUnsavedChanges)

        let ok = await editor.save()
        #expect(ok, "保存应成功")
        #expect(editor.phase == .saved)

        let onDisk = try String(contentsOfFile: path, encoding: .utf8)
        #expect(onDisk == "第一行\n第二行\n第三行\n")

        let leftovers = try FileManager.default.contentsOfDirectory(atPath: h.remoteRoot.path)
            .filter { $0.contains(".termflow-edit-") }
        #expect(leftovers.isEmpty, "保存成功后不得留下临时文件：\(leftovers)")
    }

    @Test func 保存保留CRLF与BOM() async throws {
        let h = try await TransferHarness.make()
        defer { Task { await h.shutdown() } }

        var original = Data([0xEF, 0xBB, 0xBF])
        original.append(Data("a\r\nb\r\n".utf8))
        let path = h.remotePath("win.ini")
        try TransferFixtures.write(original, to: URL(fileURLWithPath: path))

        let editor = RemoteEditorSession(session: h.session, remotePath: path, fileName: "win.ini")
        await editor.load()
        #expect(editor.encoding == .utf8BOM)
        #expect(editor.lineEnding == .crlf)
        #expect(editor.text == "a\nb\n")

        editor.text = "a\nB\n"
        #expect(await editor.save())

        let saved = try Data(contentsOf: URL(fileURLWithPath: path))
        #expect(saved.starts(with: [0xEF, 0xBB, 0xBF]), "BOM 必须保留")
        #expect(String(decoding: saved.dropFirst(3), as: UTF8.self) == "a\r\nB\r\n",
                "换行符必须保留为 CRLF")
    }

    @Test func 远端被外部修改时拒绝保存并进入冲突() async throws {
        let h = try await TransferHarness.make()
        defer { Task { await h.shutdown() } }

        let path = try writeRemote("version 1", to: h, name: "conflict.txt")
        let editor = RemoteEditorSession(session: h.session, remotePath: path, fileName: "conflict.txt")
        await editor.load()
        editor.text = "version 2 (mine)"

        // 外部改写：内容不同、大小也可能相同（这里刻意保持等长以验证指纹生效）
        try TransferFixtures.write(Data("VERSION 1".utf8), to: URL(fileURLWithPath: path))

        let ok = await editor.save()
        #expect(ok == false, "冲突时必须拒绝静默覆盖")
        if case .conflict = editor.phase {} else {
            Issue.record("期望进入 conflict 状态，实际 \(editor.phase)")
        }

        let onDisk = try String(contentsOfFile: path, encoding: .utf8)
        #expect(onDisk == "VERSION 1", "对方的内容不能被覆盖")
        #expect(editor.text == "version 2 (mine)", "本地编辑内容必须保留")
    }

    @Test func 冲突后选择覆盖才写入() async throws {
        let h = try await TransferHarness.make()
        defer { Task { await h.shutdown() } }

        let path = try writeRemote("v1", to: h, name: "overwrite.txt")
        let editor = RemoteEditorSession(session: h.session, remotePath: path, fileName: "overwrite.txt")
        await editor.load()
        editor.text = "v2"
        try TransferFixtures.write(Data("v1-changed".utf8), to: URL(fileURLWithPath: path))

        #expect(await editor.save() == false)
        #expect(await editor.overwriteResolvingConflict())
        #expect(try String(contentsOfFile: path, encoding: .utf8) == "v2")
    }

    @Test func 二进制文件进入只读不进入编辑() async throws {
        let h = try await TransferHarness.make()
        defer { Task { await h.shutdown() } }

        var binary = Data([0x89, 0x50, 0x4E, 0x47])
        binary.append(Data(repeating: 0x00, count: 256))
        let path = h.remotePath("image.png")
        try TransferFixtures.write(binary, to: URL(fileURLWithPath: path))

        let editor = RemoteEditorSession(session: h.session, remotePath: path, fileName: "image.png")
        await editor.load()
        if case .readOnly = editor.phase {} else {
            Issue.record("二进制应进入 readOnly，实际 \(editor.phase)")
        }
    }

    @Test func 超过编辑上限只读() async throws {
        let h = try await TransferHarness.make()
        defer { Task { await h.shutdown() } }

        let big = TransferFixtures.payload(bytes: TransferTuning.maxEditableBytes + 1024)
        let path = h.remotePath("big.log")
        try TransferFixtures.write(big, to: URL(fileURLWithPath: path))

        let editor = RemoteEditorSession(session: h.session, remotePath: path, fileName: "big.log")
        await editor.load()
        if case .readOnly = editor.phase {} else {
            Issue.record("超限文件应只读，实际 \(editor.phase)")
        }
    }

    @Test func 保存后刷新基线可再次保存() async throws {
        let h = try await TransferHarness.make()
        defer { Task { await h.shutdown() } }

        let path = try writeRemote("1", to: h, name: "twice.txt")
        let editor = RemoteEditorSession(session: h.session, remotePath: path, fileName: "twice.txt")
        await editor.load()
        editor.text = "2"
        #expect(await editor.save())
        editor.text = "3"
        #expect(await editor.save(), "保存后基线必须更新，否则第二次保存会误报冲突")
        #expect(try String(contentsOfFile: path, encoding: .utf8) == "3")
    }

    @Test func 权限位在保存后保持() async throws {
        let h = try await TransferHarness.make()
        defer { Task { await h.shutdown() } }

        let path = try writeRemote("#!/bin/sh\necho hi\n", to: h, name: "run.sh")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)

        let editor = RemoteEditorSession(session: h.session, remotePath: path, fileName: "run.sh")
        await editor.load()
        editor.text = "#!/bin/sh\necho hello\n"
        #expect(await editor.save())

        let attributes = try FileManager.default.attributesOfItem(atPath: path)
        let mode = (attributes[.posixPermissions] as? NSNumber)?.uint32Value ?? 0
        #expect(mode & 0o777 == 0o755, "保存不得丢失可执行位，实际 \(String(mode & 0o777, radix: 8))")
    }
}
