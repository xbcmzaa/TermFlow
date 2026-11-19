import Testing
import Foundation
import CryptoKit
import AppKit
import UniformTypeIdentifiers
import Citadel
@testable import TermFlow

// MARK: - TF-FMTS Phase 6 真机验收（真实 OpenSSH / sftp-server）
//
// 与 TransferHarness（进程内 Citadel 服务端）不同，本组测试**必须**连真实服务器：
//   TF_ACCEPT_HOST_A / TF_ACCEPT_HOST_B  两台服务器地址（未设置 → 整组跳过）
//   TF_ACCEPT_USER      默认 root
//   TF_ACCEPT_PORT      默认 22
//   TF_ACCEPT_KEY       默认 ~/.ssh/id_ed25519
//   TF_ACCEPT_BASE      默认 /tmp/tf-acceptance
//
// 验收只读取/写入 TF_ACCEPT_BASE 下的临时目录，结束时清理；不触碰业务路径。
// 所有文件校验一律用 sha256sum（服务端）与 CryptoKit（本地）双向比对，
// 不使用「任务状态 done」当唯一证据。

// MARK: - 环境

struct AcceptanceTarget: Sendable {
    let label: String
    let host: String
    let port: Int
    let user: String
    let keyPath: String
}

enum AcceptanceEnv {

    static func env(_ key: String) -> String? {
        guard let value = ProcessInfo.processInfo.environment[key], !value.isEmpty else { return nil }
        return value
    }

    static var isConfigured: Bool {
        env("TF_ACCEPT_HOST_A") != nil && env("TF_ACCEPT_HOST_B") != nil
    }

    static var base: String { env("TF_ACCEPT_BASE") ?? "/tmp/tf-acceptance" }

    static var targets: (a: AcceptanceTarget, b: AcceptanceTarget)? {
        guard let hostA = env("TF_ACCEPT_HOST_A"), let hostB = env("TF_ACCEPT_HOST_B") else { return nil }
        let user = env("TF_ACCEPT_USER") ?? "root"
        let port = Int(env("TF_ACCEPT_PORT") ?? "22") ?? 22
        let key = (env("TF_ACCEPT_KEY") ?? "~/.ssh/id_ed25519").replacingOccurrences(
            of: "~", with: NSHomeDirectory())
        return (AcceptanceTarget(label: "A", host: hostA, port: port, user: user, keyPath: key),
                AcceptanceTarget(label: "B", host: hostB, port: port, user: user, keyPath: key))
    }

    /// 每个用例独立子目录，避免互相污染
    static func tag() -> String { String(UUID().uuidString.prefix(8)).lowercased() }
}

enum AcceptanceError: LocalizedError {
    case shell(String, Int32, String)
    case notConnected(String)
    case timeout(String)

    var errorDescription: String? {
        switch self {
        case .shell(let cmd, let code, let out): return "远程命令失败(\(code)): \(cmd)\n\(out)"
        case .notConnected(let label): return "会话未连接：\(label)"
        case .timeout(let what): return "等待超时：\(what)"
        }
    }
}

// MARK: - 远程命令（只用于建目录、造数据、独立校验，不参与被测路径）

enum RemoteShell {

    @discardableResult
    static func run(_ target: AcceptanceTarget, _ command: String) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        process.arguments = [
            "-o", "BatchMode=yes",
            "-o", "StrictHostKeyChecking=accept-new",
            "-o", "ConnectTimeout=10",
            "-o", "ServerAliveInterval=15",
            "-p", "\(target.port)",
            "\(target.user)@\(target.host)",
            command,
        ]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        do {
            try process.run()
        } catch {
            throw AcceptanceError.shell(command, -1, error.localizedDescription)
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let output = String(decoding: data, as: UTF8.self)
        guard process.terminationStatus == 0 else {
            throw AcceptanceError.shell(command, process.terminationStatus, output)
        }
        return output
    }

    /// 目录下所有文件 → [相对路径: sha256]
    static func shaMap(_ target: AcceptanceTarget, dir: String) throws -> [String: String] {
        let command = "cd \(shellQuote(dir)) && find . -type f -print0 | sort -z | xargs -0 -r sha256sum"
        let output = try run(target, command)
        var map: [String: String] = [:]
        for line in output.split(separator: "\n") {
            // 形如「<sha>  ./a/b.txt」或「<sha> *./a/b.txt」（文本/二进制模式）
            let text = line.trimmingCharacters(in: .whitespaces)
            guard let space = text.firstIndex(of: " ") else { continue }
            let digest = String(text[text.startIndex..<space])
            var path = text[text.index(after: space)...].trimmingCharacters(in: .whitespaces)
            if path.hasPrefix("*") { path.removeFirst() }
            if path.hasPrefix("./") { path.removeFirst(2) }
            map[path] = digest
        }
        return map
    }

    /// 目录结构快照：目录行以 `d:` 前缀，文件行以 `f:` 前缀
    static func structure(_ target: AcceptanceTarget, dir: String) throws -> [String] {
        let command = "cd \(shellQuote(dir)) && (find . -type d | sed 's/^/d:/'; find . -type f | sed 's/^/f:/') | sort"
        return try run(target, command).split(separator: "\n").map(String.init)
    }

    static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

// MARK: - 本地工具

enum AcceptanceFiles {

    static func sha256(_ url: URL) throws -> String {
        let data = try Data(contentsOf: url)
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func shaMap(_ dir: URL) throws -> [String: String] {
        let base = dir.standardizedFileURL.path
        var map: [String: String] = [:]
        guard let enumerator = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: [.isRegularFileKey]) else {
            return map
        }
        for case let url as URL in enumerator {
            let values = try? url.resourceValues(forKeys: [.isRegularFileKey])
            guard values?.isRegularFile == true else { continue }
            var path = url.standardizedFileURL.path
            if path.hasPrefix(base + "/") { path = String(path.dropFirst(base.count + 1)) }
            map[path] = try sha256(url)
        }
        return map
    }

    /// 确定性内容：同 index/offset 在任何机器上都得到相同字节
    static func bytes(seed: Int, count: Int) -> Data {
        var data = Data(capacity: count)
        for offset in 0..<count {
            data.append(UInt8((seed &* 31 &+ offset &* 17) % 251))
        }
        return data
    }

    static func makeTempDir(_ label: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("tf-acc-\(label)-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static func write(_ data: Data, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try data.write(to: url)
    }
}

// MARK: - 会话辅助

@MainActor
enum AcceptanceSession {

    static func connect(_ target: AcceptanceTarget, initialPath: String? = nil) async throws -> SFTPSession {
        var config = SessionConfig()
        config.name = "acc-\(target.label)"
        config.host = target.host
        config.port = target.port
        config.username = target.user
        config.auth = .key
        config.keyPath = target.keyPath
        config.proto = .ssh
        let session = SFTPSession(config: config,
                                  credentials: .keyFile(target.keyPath, passphrase: nil),
                                  hostKeyDecider: { _ in true })
        session.preferredInitialPath = initialPath
        session.connect()
        let connected = await until(30) { session.phase == .connected }
        guard connected else {
            throw AcceptanceError.notConnected("\(target.label) \(target.host) \(session.phase)")
        }
        // connect() 在 phase 置位后仍会异步列举首选目录；此时 list() 会被
        // 「listing 中直接丢弃」的守卫吞掉，必须先等首轮列举收尾。
        _ = await until(30) { !session.listing }
        return session
    }

    /// 用**同一份配置**重连（configID 不变 → 连接代号前进）。
    /// Phase 7 D-3 的解除条件依赖「同一配置的新连接」，因此不能复用 connect() 的新建配置。
    static func reconnect(_ previous: SFTPSession, initialPath: String? = nil) async throws -> SFTPSession {
        let config = previous.config
        let keyPath = (config.keyPath ?? "~/.ssh/id_ed25519")
            .replacingOccurrences(of: "~", with: NSHomeDirectory())
        let session = SFTPSession(config: config,
                                  credentials: .keyFile(keyPath, passphrase: nil),
                                  hostKeyDecider: { _ in true })
        session.preferredInitialPath = initialPath
        session.connect()
        let connected = await until(30) { session.phase == .connected }
        guard connected else {
            throw AcceptanceError.notConnected("reconnect \(config.host) \(session.phase)")
        }
        _ = await until(30) { !session.listing }
        return session
    }

    static func until(_ timeout: TimeInterval, _ condition: @MainActor () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(40))
        }
        return condition()
    }

    /// 列目录并等到本次列举收尾（允许空目录：部分失败场景目录可能确实为空）
    static func listAndWait(_ session: SFTPSession, _ path: String, timeout: TimeInterval = 30) async throws {
        session.list(path)
        let ready = await until(timeout) {
            !session.listing && session.currentPath == path
        }
        guard ready else { throw AcceptanceError.timeout("列目录 \(path)（当前 \(session.currentPath)）") }
    }

    /// 等某个名字出现在当前目录列表中
    static func waitEntry(_ session: SFTPSession, _ name: String, timeout: TimeInterval = 30) async -> Bool {
        await until(timeout) { session.entries.contains { $0.name == name } }
    }

    static func waitAll(_ ids: [UUID], timeout: TimeInterval = 180) async -> [UUID: TransferJob.State] {
        await waitAll(TransferManager.shared, ids, timeout: timeout)
    }

    static func waitAll(_ manager: TransferManager,
                        _ ids: [UUID],
                        timeout: TimeInterval = 180) async -> [UUID: TransferJob.State] {
        var result: [UUID: TransferJob.State] = [:]
        for id in ids {
            let state = await manager.waitForTerminal(id, timeout: timeout)
            result[id] = state ?? .failed("任务丢失")
        }
        return result
    }

    static func doneCount(_ states: [UUID: TransferJob.State]) -> Int {
        states.values.filter { $0 == .done }.count
    }

    /// 等到调度器归还全部许可（任务的终态迁移先于 release，必须再等一拍）
    static func waitSchedulerIdle(_ timeout: TimeInterval = 15) async -> (active: Int, waiting: Int) {
        var snapshot = await TransferManager.shared.schedulerSnapshot()
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline, snapshot.active != 0 || snapshot.waiting != 0 {
            try? await Task.sleep(for: .milliseconds(50))
            snapshot = await TransferManager.shared.schedulerSnapshot()
        }
        return snapshot
    }
}

// MARK: - 验收套件

@MainActor
@Suite("Phase 6 真机验收（两台真实服务器）", .serialized, .enabled(if: AcceptanceEnv.isConfigured))
struct Phase6AcceptanceTests {

    init() {
        // 验收跑在生产机之外的本机：隔离记录不得写进真实用户目录
        TransferManager.shared.injectQuarantineStore(InMemoryQuarantineStore())
    }

    // MARK: 2. 双远程双栏

    @Test("6-A 双远程：两栏会话独立、目录互不影响")
    func dualRemoteIsolation() async throws {
        let env = try #require(AcceptanceEnv.targets)
        let tag = AcceptanceEnv.tag()
        let dirA = "\(AcceptanceEnv.base)/paneA-\(tag)"
        let dirB = "\(AcceptanceEnv.base)/paneB-\(tag)"
        try RemoteShell.run(env.a, "mkdir -p \(RemoteShell.shellQuote(dirA))/sub1 && echo a > \(RemoteShell.shellQuote(dirA))/a.txt && echo a1 > \(RemoteShell.shellQuote(dirA))/sub1/inner.txt")
        try RemoteShell.run(env.b, "mkdir -p \(RemoteShell.shellQuote(dirB)) && echo b > \(RemoteShell.shellQuote(dirB))/b.txt")
        defer {
            try? RemoteShell.run(env.a, "rm -rf \(RemoteShell.shellQuote(dirA))")
            try? RemoteShell.run(env.b, "rm -rf \(RemoteShell.shellQuote(dirB))")
        }

        let sessionA = try await AcceptanceSession.connect(env.a)
        let sessionB = try await AcceptanceSession.connect(env.b)
        defer { sessionA.disconnect(); sessionB.disconnect() }

        try await AcceptanceSession.listAndWait(sessionA, dirA)
        try await AcceptanceSession.listAndWait(sessionB, dirB)
        #expect(await AcceptanceSession.waitEntry(sessionA, "sub1"))
        #expect(await AcceptanceSession.waitEntry(sessionB, "b.txt"))
        #expect(sessionA.entries.contains { $0.name == "sub1" && $0.isDirectory })

        // 左侧进入子目录：右侧路径与条目不变
        let sub1 = try #require(sessionA.entries.first { $0.name == "sub1" })
        sessionA.enter(sub1)
        #expect(await AcceptanceSession.until(15) { sessionA.currentPath == dirA + "/sub1" })
        #expect(sessionB.currentPath == dirB)
        #expect(sessionB.entries.map(\.name).contains("b.txt"))

        // 右侧切换目录（回到上级）：左侧不受影响
        sessionB.goUp()
        #expect(await AcceptanceSession.until(15) { sessionB.currentPath == AcceptanceEnv.base })
        #expect(sessionA.currentPath == dirA + "/sub1")

        // 左侧刷新：右侧条目快照保持不变
        let snapshotB = sessionB.entries.map(\.absolutePath).sorted()
        sessionA.refresh()
        #expect(await AcceptanceSession.until(15) { !sessionA.listing && sessionA.currentPath == dirA + "/sub1" })
        #expect(sessionB.entries.map(\.absolutePath).sorted() == snapshotB)
    }

    @Test("6-A 跨主机：A→B 与 B→A 双向传输内容一致")
    func relayBothDirections() async throws {
        let env = try #require(AcceptanceEnv.targets)
        let tag = AcceptanceEnv.tag()
        let dirA = "\(AcceptanceEnv.base)/relayA-\(tag)"
        let dirB = "\(AcceptanceEnv.base)/relayB-\(tag)"
        try RemoteShell.run(env.a, "mkdir -p \(RemoteShell.shellQuote(dirA))")
        try RemoteShell.run(env.b, "mkdir -p \(RemoteShell.shellQuote(dirB))/back")
        defer {
            try? RemoteShell.run(env.a, "rm -rf \(RemoteShell.shellQuote(dirA))")
            try? RemoteShell.run(env.b, "rm -rf \(RemoteShell.shellQuote(dirB))")
        }

        let local = try AcceptanceFiles.makeTempDir("relay")
        defer { try? FileManager.default.removeItem(at: local) }
        let payload = AcceptanceFiles.bytes(seed: 7, count: 256 * 1024)
        let sourceFile = local.appendingPathComponent("fwd.bin")
        try AcceptanceFiles.write(payload, to: sourceFile)
        let expected = try AcceptanceFiles.sha256(sourceFile)

        let sessionA = try await AcceptanceSession.connect(env.a)
        let sessionB = try await AcceptanceSession.connect(env.b)
        defer { sessionA.disconnect(); sessionB.disconnect() }

        // 先传到 A
        let uploadIDs = await TransferManager.shared.enqueueUpload(local: sourceFile, to: dirA, session: sessionA)
        let uploadStates = await AcceptanceSession.waitAll(uploadIDs)
        #expect(AcceptanceSession.doneCount(uploadStates) == uploadIDs.count)

        try await AcceptanceSession.listAndWait(sessionA, dirA)
        #expect(await AcceptanceSession.waitEntry(sessionA, "fwd.bin"))
        let entry = try #require(sessionA.entries.first { $0.name == "fwd.bin" })

        // A → B
        let forward = TransferManager.shared.enqueueRemoteToRemote(entry: entry,
                                                                   from: sessionA,
                                                                   to: sessionB,
                                                                   targetDir: dirB)
        let forwardState = await TransferManager.shared.waitForTerminal(forward, timeout: 180)
        #expect(forwardState == TransferJob.State.done)
        #expect(try RemoteShell.shaMap(env.b, dir: dirB)["fwd.bin"] == expected)
        #expect(try RemoteShell.shaMap(env.a, dir: dirA)["fwd.bin"] == expected)

        // B → A（回程）
        try await AcceptanceSession.listAndWait(sessionB, dirB)
        #expect(await AcceptanceSession.waitEntry(sessionB, "fwd.bin"))
        let backEntry = try #require(sessionB.entries.first { $0.name == "fwd.bin" })
        let back = TransferManager.shared.enqueueRemoteToRemote(entry: backEntry,
                                                                from: sessionB,
                                                                to: sessionA,
                                                                targetDir: dirA + "/back")
        let backState = await TransferManager.shared.waitForTerminal(back, timeout: 180)
        #expect(backState == TransferJob.State.done)
        #expect(try RemoteShell.shaMap(env.a, dir: dirA + "/back")["fwd.bin"] == expected)
    }

    @Test("6-A 传输中断开一侧：另一侧会话与任务不被牵连")
    func disconnectOneSideMidTransfer() async throws {
        let env = try #require(AcceptanceEnv.targets)
        let tag = AcceptanceEnv.tag()
        let dirA = "\(AcceptanceEnv.base)/cutA-\(tag)"
        let dirB = "\(AcceptanceEnv.base)/cutB-\(tag)"
        try RemoteShell.run(env.a, "mkdir -p \(RemoteShell.shellQuote(dirA))")
        try RemoteShell.run(env.b, "mkdir -p \(RemoteShell.shellQuote(dirB))")
        defer {
            try? RemoteShell.run(env.a, "rm -rf \(RemoteShell.shellQuote(dirA))")
            try? RemoteShell.run(env.b, "rm -rf \(RemoteShell.shellQuote(dirB))")
        }

        let local = try AcceptanceFiles.makeTempDir("cut")
        defer { try? FileManager.default.removeItem(at: local) }
        // 12MB ≈ 4–6s（实测 2.7MB/s），足够在中途切断
        let bigURL = local.appendingPathComponent("big.bin")
        var big = Data()
        for chunk in 0..<24 { big.append(AcceptanceFiles.bytes(seed: chunk, count: 512 * 1024)) }
        try AcceptanceFiles.write(big, to: bigURL)

        let sessionA = try await AcceptanceSession.connect(env.a)
        let sessionB = try await AcceptanceSession.connect(env.b)
        defer { sessionB.disconnect(); sessionA.disconnect() }

        let uploadIDs = await TransferManager.shared.enqueueUpload(local: bigURL, to: dirA, session: sessionA)
        _ = await AcceptanceSession.waitAll(uploadIDs, timeout: 300)

        try await AcceptanceSession.listAndWait(sessionA, dirA)
        #expect(await AcceptanceSession.waitEntry(sessionA, "big.bin", timeout: 120))
        let entry = try #require(sessionA.entries.first { $0.name == "big.bin" })

        let relay = TransferManager.shared.enqueueRemoteToRemote(entry: entry,
                                                                 from: sessionA,
                                                                 to: sessionB,
                                                                 targetDir: dirB)
        // 等任务真正开始搬运后再断源端
        let started = await AcceptanceSession.until(30) {
            guard let job = TransferManager.shared.job(relay) else { return false }
            return job.state == .running && job.transferredBytes > 0
        }
        #expect(started)
        sessionA.disconnect()

        let state = await TransferManager.shared.waitForTerminal(relay, timeout: 120)
        #expect(state != TransferJob.State.done, "源端断开后跨主机任务不应报告成功：\(String(describing: state))")

        // 另一侧（B）必须仍然健康：能列目录、能继续收文件
        #expect(sessionB.phase == .connected)
        try await AcceptanceSession.listAndWait(sessionB, dirB)
        let probe = local.appendingPathComponent("probe.txt")
        try AcceptanceFiles.write(Data("still-alive\n".utf8), to: probe)
        let probeIDs = await TransferManager.shared.enqueueUpload(local: probe, to: dirB, session: sessionB)
        let probeStates = await AcceptanceSession.waitAll(probeIDs)
        #expect(AcceptanceSession.doneCount(probeStates) == probeIDs.count)
        #expect(try RemoteShell.shaMap(env.b, dir: dirB)["probe.txt"] == (try AcceptanceFiles.sha256(probe)))

        // 重连 A：另一侧状态不丢
        let sessionA2 = try await AcceptanceSession.connect(env.a)
        defer { sessionA2.disconnect() }
        try await AcceptanceSession.listAndWait(sessionA2, dirA)
        #expect(sessionB.phase == .connected)
        #expect(sessionB.currentPath == dirB)
    }

    // MARK: 3. 批量

    @Test("6-B 批量：100 文件上传/下载逐文件 SHA-256 一致")
    func batch100Files() async throws {
        let env = try #require(AcceptanceEnv.targets)
        let tag = AcceptanceEnv.tag()
        let remoteDir = "\(AcceptanceEnv.base)/batch100-\(tag)"
        try RemoteShell.run(env.a, "mkdir -p \(RemoteShell.shellQuote(remoteDir))")
        defer { try? RemoteShell.run(env.a, "rm -rf \(RemoteShell.shellQuote(remoteDir))") }

        let local = try AcceptanceFiles.makeTempDir("batch100")
        defer { try? FileManager.default.removeItem(at: local) }
        let sourceDir = local.appendingPathComponent("src", isDirectory: true)
        var urls: [URL] = []
        for index in 0..<100 {
            let size = index == 0 ? 0 : (index * 137) % 8192 + 1   // 含 1 个空文件
            let url = sourceDir.appendingPathComponent(String(format: "f%03d.bin", index))
            try AcceptanceFiles.write(AcceptanceFiles.bytes(seed: index, count: size), to: url)
            urls.append(url)
        }
        let expected = try AcceptanceFiles.shaMap(sourceDir)
        #expect(expected.count == 100)

        let session = try await AcceptanceSession.connect(env.a)
        defer { session.disconnect() }

        // 每文件一个独立 Job
        var ids: [UUID] = []
        for url in urls {
            ids.append(contentsOf: await TransferManager.shared.enqueueUpload(local: url, to: remoteDir, session: session))
        }
        #expect(ids.count == 100)
        let states = await AcceptanceSession.waitAll(ids, timeout: 600)
        #expect(AcceptanceSession.doneCount(states) == 100, "未全部完成：\(states.filter { $0.value != .done })")
        #expect(Set(ids).count == 100, "每个文件必须是独立任务")

        // 服务端独立校验
        let remoteMap = try RemoteShell.shaMap(env.a, dir: remoteDir)
        #expect(remoteMap.count == 100)
        for (path, digest) in expected {
            #expect(remoteMap[path] == digest, "远端内容不一致：\(path)")
        }

        // 100 文件批量下载回本地
        try await AcceptanceSession.listAndWait(session, remoteDir, timeout: 60)
        #expect(await AcceptanceSession.waitEntry(session, "f000.bin", timeout: 60))
        let downloadDir = local.appendingPathComponent("dl", isDirectory: true)
        try FileManager.default.createDirectory(at: downloadDir, withIntermediateDirectories: true)
        var downloadIDs: [UUID] = []
        for entry in session.entries where !entry.isDirectory {
            downloadIDs.append(contentsOf: await TransferManager.shared.enqueueDownload(entry: entry,
                                                                                        to: downloadDir,
                                                                                        session: session))
        }
        #expect(downloadIDs.count == 100)
        let downloadStates = await AcceptanceSession.waitAll(downloadIDs, timeout: 600)
        #expect(AcceptanceSession.doneCount(downloadStates) == 100)

        let downloaded = try AcceptanceFiles.shaMap(downloadDir)
        #expect(downloaded.count == 100)
        for (path, digest) in expected {
            #expect(downloaded[path] == digest, "下载内容不一致：\(path)")
        }
    }

    @Test("6-B 批量：多层目录、空目录、空文件结构一致")
    func recursiveTreeWithEmptyEntries() async throws {
        let env = try #require(AcceptanceEnv.targets)
        let tag = AcceptanceEnv.tag()
        let remoteDir = "\(AcceptanceEnv.base)/tree-\(tag)"
        try RemoteShell.run(env.a, "mkdir -p \(RemoteShell.shellQuote(remoteDir))")
        defer { try? RemoteShell.run(env.a, "rm -rf \(RemoteShell.shellQuote(remoteDir))") }

        let local = try AcceptanceFiles.makeTempDir("tree")
        defer { try? FileManager.default.removeItem(at: local) }
        let root = local.appendingPathComponent("tree", isDirectory: true)
        try AcceptanceFiles.write(AcceptanceFiles.bytes(seed: 1, count: 1024), to: root.appendingPathComponent("top.txt"))
        try AcceptanceFiles.write(Data(), to: root.appendingPathComponent("empty.bin"))
        try AcceptanceFiles.write(AcceptanceFiles.bytes(seed: 2, count: 2048), to: root.appendingPathComponent("d1/a.txt"))
        try AcceptanceFiles.write(AcceptanceFiles.bytes(seed: 3, count: 64), to: root.appendingPathComponent("d1/d2/deep.txt"))
        try FileManager.default.createDirectory(at: root.appendingPathComponent("d1/emptyDir"),
                                                withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("d1/d2/empty2"),
                                                withIntermediateDirectories: true)

        let session = try await AcceptanceSession.connect(env.a)
        defer { session.disconnect() }

        let ids = await TransferManager.shared.enqueueUpload(local: root, to: remoteDir, session: session)
        #expect(!ids.isEmpty)
        let states = await AcceptanceSession.waitAll(ids, timeout: 300)
        #expect(AcceptanceSession.doneCount(states) == ids.count, "失败：\(states.filter { $0.value != .done })")

        let remoteStructure = try RemoteShell.structure(env.a, dir: remoteDir)
        let expectedDirs = [".", "./tree", "./tree/d1", "./tree/d1/d2", "./tree/d1/d2/empty2", "./tree/d1/emptyDir"]
            .map { "d:" + $0 }
        let expectedFiles = ["./tree/d1/a.txt", "./tree/d1/d2/deep.txt", "./tree/empty.bin", "./tree/top.txt"]
            .map { "f:" + $0 }
        for item in expectedDirs + expectedFiles {
            #expect(remoteStructure.contains(item), "缺少 \(item)，实际：\(remoteStructure)")
        }
        #expect(!remoteStructure.contains { $0.contains(".termflow-part-") }, "残留临时文件：\(remoteStructure)")

        let remoteMap = try RemoteShell.shaMap(env.a, dir: remoteDir)
        let localMap = try AcceptanceFiles.shaMap(root)
        for (path, digest) in localMap {
            #expect(remoteMap["tree/" + path] == digest, "内容不一致：\(path)")
        }
    }

    @Test("6-B 批量：中途取消单个任务不影响其他任务")
    func cancelSingleJobInBatch() async throws {
        let env = try #require(AcceptanceEnv.targets)
        let tag = AcceptanceEnv.tag()
        let remoteDir = "\(AcceptanceEnv.base)/cancel-\(tag)"
        try RemoteShell.run(env.b, "mkdir -p \(RemoteShell.shellQuote(remoteDir))")
        defer { try? RemoteShell.run(env.b, "rm -rf \(RemoteShell.shellQuote(remoteDir))") }

        let local = try AcceptanceFiles.makeTempDir("cancel")
        defer { try? FileManager.default.removeItem(at: local) }
        var urls: [URL] = []
        for index in 0..<6 {
            // 8MB × 6 → 3 路并发下每个任务约 3s，足以命中「运行中取消」
            let url = local.appendingPathComponent(String(format: "c%02d.bin", index))
            var data = Data()
            for chunk in 0..<16 { data.append(AcceptanceFiles.bytes(seed: index * 16 + chunk, count: 512 * 1024)) }
            try AcceptanceFiles.write(data, to: url)
            urls.append(url)
        }

        let session = try await AcceptanceSession.connect(env.b)
        defer { session.disconnect() }

        var ids: [UUID] = []
        for url in urls {
            ids.append(contentsOf: await TransferManager.shared.enqueueUpload(local: url, to: remoteDir, session: session))
        }
        #expect(ids.count == 6)
        // 挑一个已经搬了数据、但远未完成的任务取消
        let running = await AcceptanceSession.until(30) {
            ids.contains { id in
                guard let job = TransferManager.shared.job(id) else { return false }
                return job.state == .running && job.transferredBytes > 64 * 1024
            }
        }
        #expect(running, "没有任务进入运行态，无法验证运行中取消")
        let victim = try #require(ids.first { id in
            guard let job = TransferManager.shared.job(id) else { return false }
            return job.state == .running && job.transferredBytes > 64 * 1024
        })
        TransferManager.shared.cancel(victim)

        let states = await AcceptanceSession.waitAll(ids, timeout: 300)
        #expect(states[victim] == TransferJob.State.cancelled)
        let others = states.filter { $0.key != victim }
        #expect(others.values.allSatisfy { $0 == .done }, "取消单个任务牵连了其他任务：\(others.filter { $0.value != .done })")

        let remoteMap = try RemoteShell.shaMap(env.b, dir: remoteDir)
        #expect(!remoteMap.keys.contains { $0.contains(".termflow-part-") }, "取消后残留分片：\(remoteMap.keys)")
        #expect(remoteMap.count == 5, "应为 5 个成功文件，实际 \(remoteMap.count)")
    }

    @Test("6-B 批量：部分失败（目标不可写）不影响其余任务且释放许可")
    func partialFailure() async throws {
        let env = try #require(AcceptanceEnv.targets)
        let tag = AcceptanceEnv.tag()
        let goodDir = "\(AcceptanceEnv.base)/mixed-\(tag)"
        let badDir = "/proc/tf-acceptance-\(tag)"      // 不可创建
        try RemoteShell.run(env.a, "mkdir -p \(RemoteShell.shellQuote(goodDir))")
        defer { try? RemoteShell.run(env.a, "rm -rf \(RemoteShell.shellQuote(goodDir))") }

        let local = try AcceptanceFiles.makeTempDir("mixed")
        defer { try? FileManager.default.removeItem(at: local) }
        var good: [UUID] = []
        var bad: [UUID] = []
        let session = try await AcceptanceSession.connect(env.a)
        defer { session.disconnect() }

        for index in 0..<4 {
            let url = local.appendingPathComponent("ok\(index).bin")
            try AcceptanceFiles.write(AcceptanceFiles.bytes(seed: index, count: 4096), to: url)
            good.append(contentsOf: await TransferManager.shared.enqueueUpload(local: url, to: goodDir, session: session))
            bad.append(contentsOf: await TransferManager.shared.enqueueUpload(local: url, to: badDir, session: session))
        }
        let goodStates = await AcceptanceSession.waitAll(good)
        let badStates = await AcceptanceSession.waitAll(bad)
        #expect(AcceptanceSession.doneCount(goodStates) == 4)
        #expect(goodStates.values.allSatisfy { $0 == .done })
        #expect(badStates.values.allSatisfy { if case .failed = $0 { return true } else { return false } })

        // 失败任务必须释放调度许可，后续任务仍可跑
        let snapshot = await AcceptanceSession.waitSchedulerIdle()
        #expect(snapshot.active == 0, "许可泄漏：active=\(snapshot.active)")
        let after = local.appendingPathComponent("after.bin")
        try AcceptanceFiles.write(AcceptanceFiles.bytes(seed: 99, count: 1024), to: after)
        let afterIDs = await TransferManager.shared.enqueueUpload(local: after, to: goodDir, session: session)
        let afterStates = await AcceptanceSession.waitAll(afterIDs)
        #expect(AcceptanceSession.doneCount(afterStates) == afterIDs.count)
    }

    @Test("6-B 冲突四策略：覆盖 / 跳过 / 重命名 / 取消 的落地语义")
    func conflictPolicies() async throws {
        let env = try #require(AcceptanceEnv.targets)
        let tag = AcceptanceEnv.tag()
        let remoteDir = "\(AcceptanceEnv.base)/conflict-\(tag)"
        try RemoteShell.run(env.a, "mkdir -p \(RemoteShell.shellQuote(remoteDir))")
        defer { try? RemoteShell.run(env.a, "rm -rf \(RemoteShell.shellQuote(remoteDir))") }

        let local = try AcceptanceFiles.makeTempDir("conflict")
        defer { try? FileManager.default.removeItem(at: local) }
        let v1 = local.appendingPathComponent("v1/dup.txt")
        let v2 = local.appendingPathComponent("v2/dup.txt")
        try AcceptanceFiles.write(Data("version-1\n".utf8), to: v1)
        try AcceptanceFiles.write(Data("version-2-longer\n".utf8), to: v2)

        let session = try await AcceptanceSession.connect(env.a)
        defer { session.disconnect() }

        // 先放一份 v1
        let first = await TransferManager.shared.enqueueUpload(local: v1, to: remoteDir, session: session)
        let firstStates = await AcceptanceSession.waitAll(first)
        #expect(AcceptanceSession.doneCount(firstStates) == 1)
        let digestV1 = try AcceptanceFiles.sha256(v1)

        // 覆盖：同名再传，落点被替换
        let overwrite = await TransferManager.shared.enqueueUpload(local: v2, to: remoteDir, session: session)
        let overwriteStates = await AcceptanceSession.waitAll(overwrite)
        #expect(AcceptanceSession.doneCount(overwriteStates) == 1)
        #expect(try RemoteShell.shaMap(env.a, dir: remoteDir)["dup.txt"] == (try AcceptanceFiles.sha256(v2)))

        // 重命名：不动原文件
        let renamed = await TransferManager.shared.enqueueUpload(local: v1,
                                                           to: remoteDir,
                                                           remoteName: "dup (2).txt",
                                                           session: session)
        let renamedStates = await AcceptanceSession.waitAll(renamed)
        #expect(AcceptanceSession.doneCount(renamedStates) == 1)
        let map = try RemoteShell.shaMap(env.a, dir: remoteDir)
        #expect(map["dup (2).txt"] == digestV1)
        #expect(map["dup.txt"] == (try AcceptanceFiles.sha256(v2)))

        // 跳过 / 取消：计划阶段就不产生传输动作
        let skipPlan = TransferConflictResolver.plan(sourceNames: ["dup.txt"],
                                                     existing: ["dup.txt"],
                                                     policy: .skip)
        #expect(skipPlan.transferCount == 0 && skipPlan.skipCount == 1)
        let cancelPlan = TransferConflictResolver.plan(sourceNames: ["dup.txt"],
                                                       existing: ["dup.txt"],
                                                       policy: .cancel)
        #expect(cancelPlan.transferCount == 0)
        let renamePlan = TransferConflictResolver.plan(sourceNames: ["dup.txt", "dup.txt"],
                                                       existing: ["dup.txt"],
                                                       policy: .rename)
        #expect(renamePlan.actions == [.transfer(name: "dup (2).txt"), .transfer(name: "dup (3).txt")])
    }

    // MARK: 4. 拖出

    @Test("6-C 拖出：目录必须等全部子文件落盘后才交出")
    func dragOutDirectoryWaitsForAllChildren() async throws {
        let env = try #require(AcceptanceEnv.targets)
        let tag = AcceptanceEnv.tag()
        let remoteDir = "\(AcceptanceEnv.base)/drag-\(tag)"
        let inner = "\(remoteDir)/bundle"
        try RemoteShell.run(env.a, "mkdir -p \(RemoteShell.shellQuote(inner)) && for i in 1 2 3 4 5; do head -c \(64 * 1024) /dev/urandom > \(RemoteShell.shellQuote(inner))/p$i.bin; done")
        defer { try? RemoteShell.run(env.a, "rm -rf \(RemoteShell.shellQuote(remoteDir))") }

        let session = try await AcceptanceSession.connect(env.a)
        defer { session.disconnect() }
        try await AcceptanceSession.listAndWait(session, remoteDir)
        let entry = try #require(session.entries.first { $0.name == "bundle" })

        let url = try await RemoteDragOutService.shared.materialize(entry: entry, session: session)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        var isDir: ObjCBool = false
        #expect(FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue)
        let localMap = try AcceptanceFiles.shaMap(url)
        #expect(localMap.count == 5, "拖出目录不完整：\(localMap.keys.sorted())")
        let remoteMap = try RemoteShell.shaMap(env.a, dir: inner)
        for (path, digest) in remoteMap {
            #expect(localMap[path] == digest, "拖出内容不一致：\(path)")
        }
    }

    // MARK: 5. 远程编辑

    @Test("6-D 编辑：正常保存保留 CRLF / 编码 / 权限")
    func editorNormalSave() async throws {
        let (session, path, cleanup) = try await makeEditableFile(name: "normal.txt",
                                                                  bytes: Data("第一行\r\n第二行\r\n".utf8),
                                                                  mode: "600")
        defer { session.disconnect(); cleanup() }

        let editor = RemoteEditorSession(session: session, remotePath: path, fileName: "normal.txt")
        await editor.loadIfNeeded()
        #expect(editor.phase == .editing)
        #expect(editor.encoding == .utf8)
        #expect(editor.lineEnding == .crlf)
        #expect((editor.permissions ?? 0) & 0o777 == 0o600)
        // 内存中统一归一化为 LF，保存时按 CRLF 还原
        #expect(editor.text == "第一行\n第二行\n")

        editor.text = "第一行\n第二行\n第三行\n"
        let saved = await editor.save()
        #expect(saved)

        let env = try #require(AcceptanceEnv.targets)
        let check = try RemoteShell.run(env.a, """
        python3 - <<'PY'
        p = \(RemoteShell.shellQuote(path))
        b = open(p,'rb').read()
        print('crlf=%d lf=%d' % (b.count(b'\\r\\n'), b.count(b'\\n')))
        print('mode=%s' % oct(__import__('os').stat(p).st_mode & 0o777))
        PY
        """)
        #expect(check.contains("crlf=3 lf=3"), "换行被改写：\(check)")
        #expect(check.contains("mode=0o600"), "权限未保留：\(check)")
    }

    @Test("6-D 编辑：并发修改（同大小同秒）必须报冲突且不覆盖")
    func editorDetectsSameSizeSameSecondChange() async throws {
        let (session, path, cleanup) = try await makeEditableFile(name: "race.txt",
                                                                  bytes: Data("abcdefgh\n".utf8),
                                                                  mode: "644")
        defer { session.disconnect(); cleanup() }

        let editor = RemoteEditorSession(session: session, remotePath: path, fileName: "race.txt")
        await editor.loadIfNeeded()
        #expect(editor.phase == .editing)
        editor.text = "本地改动\n"

        // 另一客户端改写：内容不同、大小相同、mtime 强制还原到原值
        let env = try #require(AcceptanceEnv.targets)
        try RemoteShell.run(env.a, """
        f=\(RemoteShell.shellQuote(path)); t=$(stat -c %y "$f"); printf 'ABCDEFGH\\n' > "$f"; touch -d "$t" "$f"
        """)

        let saved = await editor.save()
        #expect(!saved)
        if case .conflict = editor.phase {
            // 期望：冲突
        } else {
            Issue.record("同大小同秒改写未被识别为冲突，实际相位：\(editor.phase)")
        }
        // 远端内容未被本地覆盖
        let content = try RemoteShell.run(env.a, "cat \(RemoteShell.shellQuote(path))")
        #expect(content == "ABCDEFGH\n", "冲突时远端被覆盖：\(content)")
    }

    @Test("6-D 编辑：512KB / 1MB / 4MB 文件无人改动时可正常保存（Phase 7 D-1 修复后）")
    func editorLargeFilesSaveWithoutFalseConflict() async throws {
        // Phase 6 实测缺陷：load 用「全量 SHA-256」建基线，save 前 snapshotRemote()
        // 走采样指纹，两个字符串永不相等 → 恒冲突，大文件实际不可编辑。
        // Phase 7 统一为 RemoteFileFingerprint（可编辑范围内一律全量 SHA-256），
        // 本用例改为正例：无人改动时必须保存成功，且服务端内容与本地一致。
        let env = try #require(AcceptanceEnv.targets)
        let tag = AcceptanceEnv.tag()
        let dir = "\(AcceptanceEnv.base)/big-\(tag)"
        try RemoteShell.run(env.a, "mkdir -p \(RemoteShell.shellQuote(dir))")
        defer { try? RemoteShell.run(env.a, "rm -rf \(RemoteShell.shellQuote(dir))") }

        let local = try AcceptanceFiles.makeTempDir("bigedit")
        defer { try? FileManager.default.removeItem(at: local) }

        let session = try await AcceptanceSession.connect(env.a, initialPath: dir)
        defer { session.disconnect() }

        for size in [512 * 1024, 1024 * 1024, 4 * 1024 * 1024] {
            let name = "big-\(size).txt"
            let path = dir + "/" + name
            let localURL = local.appendingPathComponent(name)
            try AcceptanceFiles.write(Data(repeating: UInt8(ascii: "A"), count: size), to: localURL)

            let uploadIDs = await TransferManager.shared.enqueueUpload(local: localURL, to: dir, session: session)
            let uploadStates = await AcceptanceSession.waitAll(uploadIDs)
            #expect(AcceptanceSession.doneCount(uploadStates) == uploadIDs.count, "\(size) 字节文件上传未完成")

            let editor = RemoteEditorSession(session: session, remotePath: path, fileName: name)
            await editor.loadIfNeeded()
            guard editor.phase == .editing else {
                Issue.record("\(size) 字节文件未进入编辑态：\(editor.phase)")
                continue
            }

            // 等长整体改写：不依赖放宽冲突检测，纯粹验证指纹口径一致
            var edited = Data(repeating: UInt8(ascii: "B"), count: size - 16)
            edited.append(Data("TermFlow-Phase7\n".utf8))
            #expect(edited.count == size)
            editor.text = String(decoding: edited, as: UTF8.self)

            let saved = await editor.save()
            #expect(saved, "\(size) 字节文件在无人改动时保存失败：\(editor.phase)")

            let remoteDigest = try RemoteShell.shaMap(env.a, dir: dir)[name]
            let expectedDigest = SHA256.hash(data: Data(editor.text.utf8))
                .map { String(format: "%02x", $0) }.joined()
            #expect(remoteDigest == expectedDigest, "\(size) 字节文件保存后服务端内容与本地不一致")

            // 保存后不得残留临时文件 / 备份文件
            let listing = try RemoteShell.run(env.a, "ls -1 \(RemoteShell.shellQuote(dir))")
            #expect(!listing.contains("\(name).termflow-part-"), "\(size) 字节文件保存后残留临时文件")
            #expect(!listing.contains("\(name).termflow-bak-"), "\(size) 字节文件保存后残留备份文件")
        }
    }

    @Test("6-D 编辑：超过 4MB 只读，不进入编辑态")
    func editorReadOnlyBeyondLimit() async throws {
        let env = try #require(AcceptanceEnv.targets)
        let tag = AcceptanceEnv.tag()
        let dir = "\(AcceptanceEnv.base)/big5m-\(tag)"
        try RemoteShell.run(env.a, "mkdir -p \(RemoteShell.shellQuote(dir)) && head -c 5242880 /dev/zero | tr '\\0' 'a' > \(RemoteShell.shellQuote(dir))/huge.txt")
        defer { try? RemoteShell.run(env.a, "rm -rf \(RemoteShell.shellQuote(dir))") }

        let session = try await AcceptanceSession.connect(env.a)
        defer { session.disconnect() }
        let editor = RemoteEditorSession(session: session, remotePath: dir + "/huge.txt", fileName: "huge.txt")
        await editor.loadIfNeeded()

        guard case .readOnly(let message) = editor.phase else {
            Issue.record("5MB 文件未进入只读态：\(editor.phase)")
            return
        }
        #expect(message.contains("超过编辑上限"))
        #expect(editor.text.isEmpty)
    }

    @Test("6-D 编辑：保存中断网 → 失败但本地副本保留、远端原文件不变")
    func editorFailureKeepsRecoveryCopy() async throws {
        let original = Data("original-content\n".utf8)
        let (session, path, cleanup) = try await makeEditableFile(name: "fail.txt", bytes: original, mode: "644")
        let env = try #require(AcceptanceEnv.targets)
        defer { cleanup() }

        let editor = RemoteEditorSession(session: session, remotePath: path, fileName: "fail.txt")
        await editor.loadIfNeeded()
        #expect(editor.phase == .editing)
        editor.text = "尚未保存的编辑内容\n"

        session.disconnect()
        _ = await AcceptanceSession.until(10) { session.isEnded }

        let saved = await editor.save()
        #expect(!saved)
        if case .failed = editor.phase {} else { Issue.record("保存失败相位异常：\(editor.phase)") }
        let recovery = try #require(editor.recoveryURL, "保存失败未保留本地副本")
        defer { try? FileManager.default.removeItem(at: recovery) }
        #expect(try String(contentsOf: recovery, encoding: .utf8) == "尚未保存的编辑内容\n")

        // 远端原文件保持不变（用独立通道核对）
        let digest = try RemoteShell.run(env.a, "sha256sum \(RemoteShell.shellQuote(path))")
        let expected = SHA256.hash(data: original).map { String(format: "%02x", $0) }.joined()
        #expect(digest.hasPrefix(expected), "原文件被改动：\(digest)")
        let dir = (path as NSString).deletingLastPathComponent
        let listing = try RemoteShell.run(env.a, "ls -a \(RemoteShell.shellQuote(dir))")
        #expect(!listing.contains(".termflow-edit-"), "残留编辑临时文件：\(listing)")
    }

    // MARK: 6. 超时与隔离

    @Test("6-B 批量：中途断开服务器 → 任务失败但不留半截目标文件，重连后可续")
    func disconnectDuringBatch() async throws {
        let env = try #require(AcceptanceEnv.targets)
        let tag = AcceptanceEnv.tag()
        let remoteDir = "\(AcceptanceEnv.base)/cutbatch-\(tag)"
        try RemoteShell.run(env.b, "mkdir -p \(RemoteShell.shellQuote(remoteDir))")
        defer { try? RemoteShell.run(env.b, "rm -rf \(RemoteShell.shellQuote(remoteDir))") }

        let local = try AcceptanceFiles.makeTempDir("cutbatch")
        defer { try? FileManager.default.removeItem(at: local) }
        var urls: [URL] = []
        for index in 0..<6 {
            let url = local.appendingPathComponent(String(format: "x%02d.bin", index))
            var data = Data()
            for chunk in 0..<8 { data.append(AcceptanceFiles.bytes(seed: index * 8 + chunk, count: 512 * 1024)) }
            try AcceptanceFiles.write(data, to: url)
            urls.append(url)
        }

        let session = try await AcceptanceSession.connect(env.b, initialPath: remoteDir)
        var ids: [UUID] = []
        for url in urls {
            ids.append(contentsOf: await TransferManager.shared.enqueueUpload(local: url, to: remoteDir, session: session))
        }
        let moving = await AcceptanceSession.until(30) {
            ids.contains { id in
                guard let job = TransferManager.shared.job(id) else { return false }
                return job.state == .running && job.transferredBytes > 0
            }
        }
        #expect(moving)
        session.disconnect()

        let states = await AcceptanceSession.waitAll(ids, timeout: 180)
        // 断线瞬间已完成的少数任务可以成功；但必须至少有一个任务被断线打断（否则等于没覆盖断线路径）
        #expect(states.values.contains { $0 != .done }, "断线后所有任务都报告成功，未覆盖断线路径")

        // 目标路径上不得出现「大小与源不符」的半截文件（原子替换的意义）
        let remoteMap = try RemoteShell.shaMap(env.b, dir: remoteDir)
        let localMap = try AcceptanceFiles.shaMap(local)
        for (name, digest) in remoteMap where !name.contains(".termflow-part-") {
            #expect(localMap[name] == digest, "出现半截/错乱目标文件：\(name)")
        }

        // 重连后可继续传完，且内容一致
        let again = try await AcceptanceSession.connect(env.b, initialPath: remoteDir)
        defer { again.disconnect() }
        var retryIDs: [UUID] = []
        for url in urls {
            retryIDs.append(contentsOf: await TransferManager.shared.enqueueUpload(local: url, to: remoteDir, session: again))
        }
        let retryStates = await AcceptanceSession.waitAll(retryIDs, timeout: 300)
        #expect(AcceptanceSession.doneCount(retryStates) == retryIDs.count, "重连后未能补齐：\(retryStates.filter { $0.value != .done })")
        let finalMap = try RemoteShell.shaMap(env.b, dir: remoteDir)
        for (name, digest) in localMap {
            #expect(finalMap[name] == digest, "重连补齐后内容不一致：\(name)")
        }
    }

    @Test("6-F 隔离：超时/失败后许可释放，其他目标仍可写")
    func permitReleaseAfterFailure() async throws {
        let env = try #require(AcceptanceEnv.targets)
        let tag = AcceptanceEnv.tag()
        let goodDir = "\(AcceptanceEnv.base)/permit-\(tag)"
        try RemoteShell.run(env.a, "mkdir -p \(RemoteShell.shellQuote(goodDir))")
        defer { try? RemoteShell.run(env.a, "rm -rf \(RemoteShell.shellQuote(goodDir))") }

        let local = try AcceptanceFiles.makeTempDir("permit")
        defer { try? FileManager.default.removeItem(at: local) }
        let file = local.appendingPathComponent("p.bin")
        try AcceptanceFiles.write(AcceptanceFiles.bytes(seed: 5, count: 8192), to: file)

        let session = try await AcceptanceSession.connect(env.a)
        defer { session.disconnect() }

        let bad = await TransferManager.shared.enqueueUpload(local: file, to: "/proc/nope-\(tag)", session: session)
        _ = await AcceptanceSession.waitAll(bad)
        let snapshot = await AcceptanceSession.waitSchedulerIdle()
        #expect(snapshot.active == 0)

        let ok = await TransferManager.shared.enqueueUpload(local: file, to: goodDir, session: session)
        #expect(AcceptanceSession.doneCount(await AcceptanceSession.waitAll(ok)) == 1)
        #expect(try RemoteShell.shaMap(env.a, dir: goodDir)["p.bin"] == (try AcceptanceFiles.sha256(file)))

        // 非超时失败不得把目标隔离（隔离只用于「底层请求可能仍在飞」的超时）
        #expect(TransferManager.shared.quarantinedTargets.isEmpty,
                "普通失败被误判为超时隔离：\(TransferManager.shared.quarantinedTargets)")
    }

    // MARK: - Phase 7-5：隔离解除与同目标并发（真实服务器）

    @Test("7-F 隔离：同目标被拦截 → 原连接拒绝解除 → 重连后可解除并写入")
    func quarantineBlocksUntilReconnect() async throws {
        let env = try #require(AcceptanceEnv.targets)
        let tag = AcceptanceEnv.tag()
        let dir = "\(AcceptanceEnv.base)/quar-\(tag)"
        try RemoteShell.run(env.a, "mkdir -p \(RemoteShell.shellQuote(dir))")
        defer { try? RemoteShell.run(env.a, "rm -rf \(RemoteShell.shellQuote(dir))") }
        let path = dir + "/guarded.bin"
        // 远端先放一份原始内容：被拦截时必须原样保留
        try RemoteShell.run(env.a, "printf 'ORIGINAL' > \(RemoteShell.shellQuote(path))")

        let session = try await AcceptanceSession.connect(env.a, initialPath: dir)
        defer { session.disconnect() }

        let record = TransferQuarantineRecord(
            id: UUID(),
            targetKey: "\(env.a.user)@\(env.a.host):\(env.a.port):\(path)",
            host: env.a.host,
            port: env.a.port,
            username: env.a.user,
            path: path,
            jobID: UUID(),
            jobLabel: "guarded.bin",
            reason: "写操作在验收窗口内无响应（真实服务器复验隔离语义）",
            createdAt: Date(),
            sessionConfigID: session.config.id,
            connectionGeneration: session.connectionGeneration
        )
        let manager = TransferManager(scheduler: TransferScheduler(maxConcurrent: 2),
                                      quarantineStore: InMemoryQuarantineStore())
        defer { Task { await manager.shutdown() } }
        // 运行时注入：不标记为「上次运行遗留」，因此解除仍须连接代号前进
        manager.injectQuarantine(record)
        #expect(manager.quarantinedTargets.contains(record.targetKey), "隔离记录未生效")

        let local = try AcceptanceFiles.makeTempDir("quar")
        defer { try? FileManager.default.removeItem(at: local) }
        let localURL = local.appendingPathComponent("guarded.bin")
        try AcceptanceFiles.write(Data("SHOULD NOT LAND".utf8), to: localURL)

        let blockedIDs = await manager.enqueueUpload(local: localURL, to: dir, session: session)
        let blocked = await AcceptanceSession.waitAll(manager, blockedIDs)
        #expect(blocked.values.allSatisfy { state in
            if case .failed = state { return true }
            return false
        }, "被隔离目标的写入应直接失败：\(blocked)")
        #expect(try RemoteShell.run(env.a, "cat \(RemoteShell.shellQuote(path))") == "ORIGINAL",
                "被隔离时远端原文件被改写")

        // 同一条连接不能解除（旧请求可能仍在飞）
        let refused = manager.releaseQuarantine(record.id, session: session)
        #expect(refused != nil, "同一条连接不应被允许解除隔离")
        #expect(manager.quarantinedTargets.contains(record.targetKey))

        // 同配置重连 → 连接代号前进 → 允许解除
        session.disconnect()
        let reconnected = try await AcceptanceSession.reconnect(session, initialPath: dir)
        defer { reconnected.disconnect() }
        let releaseError = manager.releaseQuarantine(record.id, session: reconnected)
        #expect(releaseError == nil, "重连后应可解除隔离：\(releaseError ?? "")")

        let ids = await manager.enqueueUpload(local: localURL, to: dir, session: reconnected)
        let states = await AcceptanceSession.waitAll(manager, ids)
        #expect(AcceptanceSession.doneCount(states) == ids.count, "解除隔离后写入未完成：\(states)")
        #expect(try RemoteShell.shaMap(env.a, dir: dir)["guarded.bin"] == (try AcceptanceFiles.sha256(localURL)))
    }

    @Test("7-F 并发：同一目标两条上传并发，最终文件必须是完整的一份")
    func concurrentSameTargetIsSerialized() async throws {
        let env = try #require(AcceptanceEnv.targets)
        let tag = AcceptanceEnv.tag()
        let dir = "\(AcceptanceEnv.base)/race-\(tag)"
        try RemoteShell.run(env.a, "mkdir -p \(RemoteShell.shellQuote(dir))")
        defer { try? RemoteShell.run(env.a, "rm -rf \(RemoteShell.shellQuote(dir))") }

        let payloadA = AcceptanceFiles.bytes(seed: 11, count: 2 * 1024 * 1024)
        let payloadB = AcceptanceFiles.bytes(seed: 29, count: 2 * 1024 * 1024)
        let localA = try AcceptanceFiles.makeTempDir("raceA")
        let localB = try AcceptanceFiles.makeTempDir("raceB")
        defer {
            try? FileManager.default.removeItem(at: localA)
            try? FileManager.default.removeItem(at: localB)
        }
        let urlA = localA.appendingPathComponent("same.bin")
        let urlB = localB.appendingPathComponent("same.bin")
        try AcceptanceFiles.write(payloadA, to: urlA)
        try AcceptanceFiles.write(payloadB, to: urlB)

        let session = try await AcceptanceSession.connect(env.a, initialPath: dir)
        defer { session.disconnect() }
        let manager = TransferManager(scheduler: TransferScheduler(maxConcurrent: 4),
                                      quarantineStore: InMemoryQuarantineStore())
        defer { Task { await manager.shutdown() } }

        async let first = manager.enqueueUpload(local: urlA, to: dir, session: session)
        async let second = manager.enqueueUpload(local: urlB, to: dir, session: session)
        let ids = await first + second
        #expect(ids.count == 2)

        let states = await AcceptanceSession.waitAll(manager, ids)
        #expect(AcceptanceSession.doneCount(states) == ids.count, "同目标并发写入未全部完成：\(states)")

        // 关键：最终内容必须**完整等于其中一份**，不能是两次写入交错后的混合体
        let finalDigest = try #require(try RemoteShell.shaMap(env.a, dir: dir)["same.bin"])
        let digestA = SHA256.hash(data: payloadA).map { String(format: "%02x", $0) }.joined()
        let digestB = SHA256.hash(data: payloadB).map { String(format: "%02x", $0) }.joined()
        #expect(finalDigest == digestA || finalDigest == digestB,
                "同目标并发写产生了混合内容（既不是 A 也不是 B）")

        // 不留临时文件
        let listing = try RemoteShell.run(env.a, "ls -1 \(RemoteShell.shellQuote(dir))")
        #expect(!listing.contains(".termflow-part-"), "并发写入后残留临时文件：\(listing)")
    }

    // MARK: 辅助

    /// 在 A 的独立目录里造一个文件，返回 (会话, 远端绝对路径, 清理闭包)
    private func makeEditableFile(name: String,
                                  bytes: Data,
                                  mode: String) async throws -> (SFTPSession, String, () -> Void) {
        let env = try #require(AcceptanceEnv.targets)
        let tag = AcceptanceEnv.tag()
        let dir = "\(AcceptanceEnv.base)/edit-\(tag)"
        let local = try AcceptanceFiles.makeTempDir("edit")
        let localURL = local.appendingPathComponent(name)
        try AcceptanceFiles.write(bytes, to: localURL)
        try RemoteShell.run(env.a, "mkdir -p \(RemoteShell.shellQuote(dir))")

        let session = try await AcceptanceSession.connect(env.a)
        let ids = await TransferManager.shared.enqueueUpload(local: localURL, to: dir, session: session)
        _ = await AcceptanceSession.waitAll(ids)
        try RemoteShell.run(env.a, "chmod \(mode) \(RemoteShell.shellQuote(dir + "/" + name))")
        // 上传后 mtime 由服务端决定；此处只需要一个稳定基线
        let cleanup: () -> Void = {
            try? RemoteShell.run(env.a, "rm -rf \(RemoteShell.shellQuote(dir))")
            try? FileManager.default.removeItem(at: local)
        }
        return (session, dir + "/" + name, cleanup)
    }
}
