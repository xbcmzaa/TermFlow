import Foundation
import Testing
import Crypto
@testable import TermFlow

// MARK: - Phase 7-1 / D-2：远程替换的数据安全（失败注入）
//
// 每个用例都检查四样东西：
//   1. 远端原文件（内容与 SHA-256）
//   2. 临时文件（新内容是否还在）
//   3. 备份文件（原内容是否还在）
//   4. 本地恢复副本（用户输入是否还在）
//
// 铁律：任何失败路径都不允许出现「原文件没了、新文件也没就位」。

@Suite("RemoteReplacement 安全替换（D-2）", .serialized)
@MainActor
struct RemoteReplacementSafetyTests {

    private let originalText = "original-version\n"
    private let newText = "new-version-longer\n"

    private func sha(_ path: String) -> String? {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return nil }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func files(_ root: URL) -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: root.path))?.sorted() ?? []
    }

    private func editor(_ h: TransferHarness, name: String) async throws -> (RemoteEditorSession, String) {
        let path = h.remotePath(name)
        try TransferFixtures.write(Data(originalText.utf8), to: URL(fileURLWithPath: path))
        let editor = RemoteEditorSession(session: h.session, remotePath: path, fileName: name)
        await editor.load()
        #expect(editor.phase == .editing)
        editor.text = newText
        return (editor, path)
    }

    // MARK: 正常路径

    @Test func 正常保存走原子替换() async throws {
        let h = try await TransferHarness.make()
        defer { Task { await h.shutdown() } }
        let (editor, path) = try await editor(h, name: "normal.txt")

        #expect(await editor.save())
        #expect(try String(contentsOfFile: path, encoding: .utf8) == newText)
        let leftovers = files(h.remoteRoot).filter {
            $0.contains(".termflow-edit-") || $0.contains(".termflow-bak-") || $0.contains(".termflow-journal")
        }
        #expect(leftovers.isEmpty, "成功后不得残留临时/备份/日志：\(leftovers)")
        #expect(h.faults.callCount(.rename) == 1, "正常路径只需一次 rename（原子覆盖）")
    }

    // MARK: 场景 1：临时文件上传失败

    @Test func 临时文件写入失败_原文件不变且保留本地副本() async throws {
        let h = try await TransferHarness.make()
        defer { Task { await h.shutdown() } }
        let (editor, path) = try await editor(h, name: "write-fail.txt")
        let before = sha(path)

        h.faults.fail(.write, occurrence: 1)
        #expect(await editor.save() == false)

        #expect(sha(path) == before, "原文件不得改变")
        #expect(h.faults.callCount(.rename) == 0, "写入阶段失败时不应触碰 rename")
        #expect(editor.recoveryURL != nil, "必须保留本地恢复副本")
        if let recovery = editor.recoveryURL {
            #expect(try String(contentsOf: recovery, encoding: .utf8) == newText)
        }
        #expect(files(h.remoteRoot).contains { $0.contains(".termflow-edit-") } == false,
                "写入失败的临时文件应被清理")
    }

    // MARK: 场景 2：大小校验失败（上传不完整）

    @Test func 大小校验失败_原文件不变_临时文件保留() async throws {
        let h = try await TransferHarness.make()
        defer { Task { await h.shutdown() } }
        let (editor, path) = try await editor(h, name: "short.txt")
        let before = sha(path)

        h.faults.limitWrites(to: 3)
        #expect(await editor.save() == false)
        h.faults.reset()

        #expect(sha(path) == before, "大小不符时绝不能替换原文件")
        #expect(h.faults.callCount(.rename) == 0)
        let temp = files(h.remoteRoot).first { $0.contains(".termflow-edit-") }
        #expect(temp != nil, "临时文件在确认保存成功前不得清理")
        #expect(editor.recoveryURL != nil)
    }

    // MARK: 场景 3：权限恢复失败

    @Test func 权限恢复失败_内容仍然保存成功() async throws {
        let h = try await TransferHarness.make()
        defer { Task { await h.shutdown() } }
        let (editor, path) = try await editor(h, name: "chmod.txt")

        h.faults.fail(.chmod, occurrence: 1)
        #expect(await editor.save(), "权限失败不应阻断内容保存")
        #expect(try String(contentsOfFile: path, encoding: .utf8) == newText)
        #expect(editor.statusMessage?.contains("权限") == true)
    }

    // MARK: 场景 4：第一次 rename 失败 → 备份式替换成功

    @Test func 原子覆盖不支持时用备份式替换完成() async throws {
        let h = try await TransferHarness.make()
        defer { Task { await h.shutdown() } }
        let (editor, path) = try await editor(h, name: "no-overwrite.txt")

        h.faults.fail(.rename, occurrence: 1)
        #expect(await editor.save(), "备份式替换应能完成保存")
        #expect(try String(contentsOfFile: path, encoding: .utf8) == newText)
        #expect(editor.statusMessage?.contains("备份式替换") == true)

        let leftovers = files(h.remoteRoot).filter {
            $0.contains(".termflow-bak-") || $0.contains(".termflow-journal") || $0.contains(".termflow-edit-")
        }
        #expect(leftovers.isEmpty, "替换完成后不留残留：\(leftovers)")
    }

    // MARK: 场景 5：备份 rename 失败 → 原文件原样保留

    @Test func 备份失败_原文件不动且拒绝保存() async throws {
        let h = try await TransferHarness.make()
        defer { Task { await h.shutdown() } }
        let (editor, path) = try await editor(h, name: "backup-fail.txt")
        let before = sha(path)

        h.faults.fail(.rename, occurrence: 1)
        h.faults.fail(.rename, occurrence: 2)
        #expect(await editor.save() == false)

        #expect(sha(path) == before, "备份失败时原文件必须原样保留")
        #expect(try String(contentsOfFile: path, encoding: .utf8) == originalText)
        #expect(files(h.remoteRoot).contains { $0.contains(".termflow-edit-") }, "新内容不得被清理")
        #expect(files(h.remoteRoot).contains { $0.contains(".termflow-journal") } == false,
                "原文件未动时日志应清理")
        #expect(editor.recoveryURL != nil)
    }

    // MARK: 场景 6：最终 rename 失败 → 回滚成功

    @Test func 最终替换失败_回滚后原文件恢复() async throws {
        let h = try await TransferHarness.make()
        defer { Task { await h.shutdown() } }
        let (editor, path) = try await editor(h, name: "final-fail.txt")

        h.faults.fail(.rename, occurrence: 1)
        h.faults.fail(.rename, occurrence: 3)
        #expect(await editor.save() == false)

        #expect(try String(contentsOfFile: path, encoding: .utf8) == originalText,
                "回滚后原文件内容必须完整")
        #expect(files(h.remoteRoot).contains { $0.contains(".termflow-edit-") }, "新内容保留在临时文件")
        #expect(files(h.remoteRoot).contains { $0.contains(".termflow-bak-") } == false, "回滚后备份已归位")
        #expect(editor.recoveryURL != nil)
    }

    // MARK: 场景 7：最终 rename + 回滚都失败（等价于替换过程中断网）

    @Test func 回滚也失败_备份与临时文件都在_可恢复() async throws {
        let h = try await TransferHarness.make()
        defer { Task { await h.shutdown() } }
        let (editor, path) = try await editor(h, name: "rollback-fail.txt")

        h.faults.fail(.rename, occurrence: 1)
        h.faults.fail(.rename, occurrence: 3)
        h.faults.fail(.rename, occurrence: 4)
        #expect(await editor.save() == false)

        // 目标缺失，但原内容在 backup、新内容在 temp —— 一个字节都没丢
        #expect(FileManager.default.fileExists(atPath: path) == false)
        let names = files(h.remoteRoot)
        let backup = names.first { $0.contains(".termflow-bak-") }
        let temp = names.first { $0.contains(".termflow-edit-") }
        #expect(backup != nil && temp != nil, "备份与临时文件都必须保留：\(names)")
        if let backup {
            #expect(try String(contentsOfFile: h.remotePath(backup), encoding: .utf8) == originalText)
        }
        if let temp {
            #expect(try String(contentsOfFile: h.remotePath(temp), encoding: .utf8) == newText)
        }
        #expect(names.contains { $0.contains(".termflow-journal") }, "日志必须保留，供下次恢复")
        #expect(editor.recoveryURL != nil)
    }

    // MARK: 场景 8：替换中断后重连（新的会话）→ 自动恢复原文件

    @Test func 断网后重连_下次打开自动恢复原文件() async throws {
        let h = try await TransferHarness.make()
        defer { Task { await h.shutdown() } }
        let (editor, path) = try await editor(h, name: "recover.txt")

        h.faults.fail(.rename, occurrence: 1)
        h.faults.fail(.rename, occurrence: 3)
        h.faults.fail(.rename, occurrence: 4)
        #expect(await editor.save() == false)
        h.faults.reset()

        // 模拟断线重连：全新会话（旧连接已关闭）
        let fresh = try await h.newSession()
        defer { fresh.disconnect() }

        let reopened = RemoteEditorSession(session: fresh, remotePath: path, fileName: "recover.txt")
        await reopened.load()

        #expect(reopened.text == originalText, "应恢复到原文件内容，实际：\(reopened.text)")
        #expect(reopened.statusMessage?.contains("已从备份恢复") == true,
                "必须明确告知用户发生了恢复，实际：\(String(describing: reopened.statusMessage))")
        #expect(try String(contentsOfFile: path, encoding: .utf8) == originalText)
        #expect(files(h.remoteRoot).contains { $0.contains(".termflow-journal") } == false,
                "恢复后日志应清理")
    }

    // MARK: 场景 9：应用在替换过程中退出（重启后由日志收尾）

    @Test func 应用退出后重启_按日志完成收尾() async throws {
        let h = try await TransferHarness.make()
        defer { Task { await h.shutdown() } }

        let target = h.remotePath("crash.txt")
        let temp = target + ".termflow-edit-deadbeef"
        let backup = target + ".termflow-bak-deadbeef"
        let journal = target + ".termflow-journal"

        // 构造「移动原文件后、落新文件前进程被杀」的现场
        try TransferFixtures.write(Data(originalText.utf8), to: URL(fileURLWithPath: backup))
        try TransferFixtures.write(Data(newText.utf8), to: URL(fileURLWithPath: temp))
        let newDigest = SHA256.hash(data: Data(newText.utf8)).map { String(format: "%02x", $0) }.joined()
        let record = RemoteReplacementJournal(target: target,
                                              temp: temp,
                                              backup: backup,
                                              newSize: UInt64(newText.utf8.count),
                                              newDigest: newDigest)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(record).write(to: URL(fileURLWithPath: journal))

        let fresh = try await h.newSession()
        defer { fresh.disconnect() }
        let replacement = RemoteReplacement(session: fresh, timeout: 20)
        let recovery = await replacement.recoverIfNeeded(target: target)

        #expect(recovery != nil)
        #expect(try String(contentsOfFile: target, encoding: .utf8) == originalText,
                "目标缺失时必须把备份搬回原位")
        #expect(FileManager.default.fileExists(atPath: journal) == false, "日志应清理")
    }

    @Test func 替换已完成但日志残留_判定为新内容并清理备份() async throws {
        let h = try await TransferHarness.make()
        defer { Task { await h.shutdown() } }

        let target = h.remotePath("done.txt")
        let backup = target + ".termflow-bak-cafe"
        let journal = target + ".termflow-journal"
        let newDigest = SHA256.hash(data: Data(newText.utf8)).map { String(format: "%02x", $0) }.joined()

        try TransferFixtures.write(Data(newText.utf8), to: URL(fileURLWithPath: target))
        try TransferFixtures.write(Data(originalText.utf8), to: URL(fileURLWithPath: backup))
        let record = RemoteReplacementJournal(target: target,
                                              temp: target + ".termflow-edit-cafe",
                                              backup: backup,
                                              newSize: UInt64(newText.utf8.count),
                                              newDigest: newDigest)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(record).write(to: URL(fileURLWithPath: journal))

        let replacement = RemoteReplacement(session: h.session, timeout: 20)
        let recovery = await replacement.recoverIfNeeded(target: target)
        guard case .completedPreviously(_, let backupRemoved) = recovery?.outcome else {
            Issue.record("期望判定为「替换已完成」，实际 \(String(describing: recovery?.outcome))")
            return
        }
        #expect(backupRemoved, "新内容已在位，残留备份应清理")
        #expect(try String(contentsOfFile: target, encoding: .utf8) == newText)
    }

    // MARK: 场景 10：日志写入失败（还没动原文件）

    @Test func 日志写入失败_放弃替换且原文件不动() async throws {
        let h = try await TransferHarness.make()
        defer { Task { await h.shutdown() } }
        let (editor, path) = try await editor(h, name: "journal-fail.txt")
        let before = sha(path)

        h.faults.fail(.rename, occurrence: 1)
        h.faults.fail(.write, occurrence: 2)
        #expect(await editor.save() == false)

        #expect(sha(path) == before)
        #expect(h.faults.callCount(.rename) == 1, "日志写不了时不得继续搬移原文件")
        #expect(editor.recoveryURL != nil)
    }
}
