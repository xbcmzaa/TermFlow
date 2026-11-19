import Foundation
import Testing
import Crypto
@testable import TermFlow

// MARK: - Phase 7-1 指纹口径（D-1）

@Suite("RemoteFileFingerprint（D-1 指纹口径）")
struct RemoteFileFingerprintTests {

    @Test func 全量指纹覆盖整个文件() {
        let a = RemoteFileFingerprint.full(data: Data("hello".utf8))
        let b = RemoteFileFingerprint.full(data: Data("hellp".utf8))
        #expect(a.strategy == .fullSHA256)
        #expect(a.window == 0)
        #expect(a.size == 5)
        #expect(a.digest != b.digest)
        #expect(a.algorithmDescription.contains("全量"))
    }

    @Test func 采样指纹记录算法与范围() {
        let head = Data(repeating: 0x41, count: 8)
        let tail = Data(repeating: 0x42, count: 8)
        let fp = RemoteFileFingerprint.sampled(size: 1000, window: 8, head: head, tail: tail)
        #expect(fp.strategy == .sampledSHA256)
        #expect(fp.window == 8)
        #expect(fp.algorithmDescription.contains("采样"))
        #expect(fp.size == 1000)
    }

    @Test func 采样指纹只看首尾_中间改写不可见() {
        // 这是被 D-1 记录下来的能力边界：采样不能用来做保存决策
        let head = Data(repeating: 0x41, count: 16)
        let tail = Data(repeating: 0x42, count: 16)
        let lhs = RemoteFileFingerprint.sampled(size: 4096, window: 16, head: head, tail: tail)
        let rhs = RemoteFileFingerprint.sampled(size: 4096, window: 16, head: head, tail: tail)
        #expect(lhs == rhs, "首尾一致 + 大小一致 → 采样指纹相同（中间内容未参与计算）")
    }

    @Test func 大小阈值决定策略_仅用于诊断() {
        // 阈值 = 2 × 256KB；编辑会话本身不用它做决策（一律全量）
        #expect(RemoteFileFingerprint.strategy(for: 0) == .fullSHA256)
        #expect(RemoteFileFingerprint.strategy(for: 512 * 1024) == .fullSHA256)
        #expect(RemoteFileFingerprint.strategy(for: 512 * 1024 + 1) == .sampledSHA256)
    }
}

// MARK: - 边界：0B / 1B / 512KB±1 / 1MB / 4MB±1

/// 边界尺寸表（独立常量：直接写在 @Test(arguments:) 里会让宏展开超过类型检查预算）
let fingerprintBoundarySizes: [Int] = [
    0,
    1,
    512 * 1024 - 1,
    512 * 1024,
    512 * 1024 + 1,
    1024 * 1024,
    4 * 1024 * 1024 - 1,
    4 * 1024 * 1024,
]

@Suite("远程编辑 指纹边界（D-1 回归）", .serialized)
@MainActor
struct RemoteEditorFingerprintBoundaryTests {

    private enum Fixture {
        /// 生成纯 ASCII 文本（字节数精确可控，避免多字节字符让 size 对不上）
        static func text(bytes: Int) -> Data {
            guard bytes > 0 else { return Data() }
            var data = Data(capacity: bytes)
            var index = 0
            while data.count < bytes {
                data.append(Data(String(format: "%07d the quick brown fox jumps over 13 lazy dogs\n", index).utf8))
                index += 1
            }
            return Data(data.prefix(bytes))
        }
    }

    private func makeEditor(_ h: TransferHarness, name: String, content: Data) async throws
        -> (RemoteEditorSession, String) {
        let path = h.remotePath(name)
        try TransferFixtures.write(content, to: URL(fileURLWithPath: path))
        let editor = RemoteEditorSession(session: h.session, remotePath: path, fileName: name)
        await editor.load()
        return (editor, path)
    }

    /// D-1 的核心回归：512KB–4MB 的文件在「无人改动」时必须能保存成功。
    /// 修复前这条断言在 512KB+1 / 1MB / 4MB 上恒定失败（误报冲突）。
    @Test(arguments: fingerprintBoundarySizes)
    func 可编辑范围内保存成功(bytes: Int) async throws {
        let h = try await TransferHarness.make()
        defer { Task { await h.shutdown() } }

        let original = Fixture.text(bytes: bytes)
        let (editor, path) = try await makeEditor(h, name: "size-\(bytes).txt", content: original)
        #expect(editor.phase == .editing, "\(bytes) 字节文件应可编辑，实际 \(editor.phase)")

        // 在上限内改写：接近 4MB 时不能追加（会超过编辑上限），改为等长替换尾部
        var expected = original
        if bytes + 5 <= TransferTuning.maxEditableBytes {
            expected.append(Data("tail\n".utf8))
        } else {
            expected = Data(original.dropLast(5)) + Data("tail\n".utf8)
        }
        editor.text = String(decoding: expected, as: UTF8.self)

        let ok = await editor.save()
        #expect(ok, "\(bytes) 字节文件无并发修改时必须能保存，实际相位 \(editor.phase)")

        let onDisk = try Data(contentsOf: URL(fileURLWithPath: path))
        #expect(onDisk == expected, "\(bytes) 字节文件保存后内容不一致")
        #expect(editor.phase == .saved)
    }

    @Test func 超过编辑上限只读() async throws {
        let h = try await TransferHarness.make()
        defer { Task { await h.shutdown() } }

        let content = Fixture.text(bytes: TransferTuning.maxEditableBytes + 1)
        let (editor, _) = try await makeEditor(h, name: "too-big.txt", content: content)
        if case .readOnly = editor.phase {
            // 期望
        } else {
            Issue.record("4MB+1 应只读，实际 \(editor.phase)")
        }
        #expect(await editor.save() == false)
    }

    /// 1MB 文件中间区域被改写（同大小、同秒）：必须检出，不得静默覆盖
    @Test func 大文件中间区域同大小同秒改写被检出() async throws {
        let h = try await TransferHarness.make()
        defer { Task { await h.shutdown() } }

        let size = 1024 * 1024
        var content = Fixture.text(bytes: size)
        let (editor, path) = try await makeEditor(h, name: "middle.txt", content: content)
        editor.text = "本地整体改写\n"

        // 另一客户端改掉正中间的一个字节，并把 mtime 还原（秒级精度 → 仍属同一秒）
        let originalDate = try FileManager.default.attributesOfItem(atPath: path)[.modificationDate] as? Date
        let middle = size / 2
        content[middle] = 0x5A
        try content.write(to: URL(fileURLWithPath: path))
        if let originalDate {
            try FileManager.default.setAttributes([.modificationDate: originalDate], ofItemAtPath: path)
        }

        let saved = await editor.save()
        #expect(!saved, "中间区域改写必须被检出")
        if case .conflict = editor.phase {
            // 期望
        } else {
            Issue.record("期望 conflict，实际 \(editor.phase)")
        }
        let onDisk = try Data(contentsOf: URL(fileURLWithPath: path))
        #expect(onDisk[middle] == 0x5A, "冲突时远端不能被覆盖")
    }

    /// 4MB 文件的大范围改写（中间段）同样要检出
    @Test func 上限文件整体改写被检出() async throws {
        let h = try await TransferHarness.make()
        defer { Task { await h.shutdown() } }

        let size = TransferTuning.maxEditableBytes
        var content = Fixture.text(bytes: size)
        let (editor, path) = try await makeEditor(h, name: "limit.txt", content: content)
        editor.text = "本地版本\n"

        // 中间 1MB 整段改写（保持总大小）
        let start = size / 2
        for offset in 0..<(1024 * 1024) where start + offset < size {
            content[start + offset] = 0x2A
        }
        try content.write(to: URL(fileURLWithPath: path))

        #expect(await editor.save() == false)
        #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == content, "远端不能被覆盖")
    }

    @Test func 远端文件被删除时拒绝保存并保留编辑内容() async throws {
        let h = try await TransferHarness.make()
        defer { Task { await h.shutdown() } }

        let (editor, path) = try await makeEditor(h, name: "gone.txt",
                                                  content: Data("original\n".utf8))
        editor.text = "本地版本\n"
        try FileManager.default.removeItem(atPath: path)

        let saved = await editor.save()
        #expect(!saved, "远端文件已消失，不能当作保存成功")
        #expect(FileManager.default.fileExists(atPath: path) == false, "不得凭空重建远端文件")
        #expect(editor.text == "本地版本\n", "编辑内容必须留在缓冲区")
        // 测试服务端对不存在的路径返回 0 大小属性（无法与空文件区分），
        // 因此这里走到「冲突」而不是「失败」——但结论一致：不写、不丢。
        switch editor.phase {
        case .conflict, .failed:
            break
        default:
            Issue.record("期望 conflict/failed，实际 \(editor.phase)")
        }
    }
}
