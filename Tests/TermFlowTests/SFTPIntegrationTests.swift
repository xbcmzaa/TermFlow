import Testing
import Foundation
import Citadel
import Crypto
import NIO
import NIOFoundationCompat
import NIOSSH
@testable import TermFlow

// MARK: - 故障注入（Phase 7 D-2：验证替换失败时原文件不被删除）

/// 按「第 n 次调用」注入失败的钩子。真实服务端无法按需失败，
/// 但失败路径恰恰是数据安全的关键，必须在协议层真实地跑一遍。
final class SFTPFaults: @unchecked Sendable {

    enum Op: String, Hashable {
        case rename
        case remove
        case chmod
        case write
        case list
    }

    private let lock = NSLock()
    private var rules: [Op: [Int: SFTPStatusCode]] = [:]
    private var counters: [Op: Int] = [:]
    private var writeLimitStorage: Int?
    private var readChunkLimitStorage: Int?

    /// 第 n 次调用某操作时返回失败状态码。
    /// 注意：**不能靠 throw** —— Citadel 的测试服务端在 delegate 抛错时不会回 status 包，
    /// 客户端会一直等到超时（实测每次 20s），既慢又不代表真实服务端行为。
    func fail(_ op: Op, occurrence: Int, status: SFTPStatusCode = .failure) {
        lock.lock(); defer { lock.unlock() }
        rules[op, default: [:]][occurrence] = status
    }

    /// 只接受前 limit 字节的写入（模拟「临时文件上传不完整」）
    func limitWrites(to limit: Int) {
        lock.lock(); defer { lock.unlock() }
        writeLimitStorage = limit
    }

    var writeLimit: Int? {
        lock.lock(); defer { lock.unlock() }
        return writeLimitStorage
    }

    /// 单次读最多返回 limit 字节（模拟服务端短读：协议允许服务端返回少于请求的长度，
    /// 客户端不得把短读当作 EOF，否则文件会被截断）
    func limitReadChunks(to limit: Int) {
        lock.lock(); defer { lock.unlock() }
        readChunkLimitStorage = limit
    }

    var readChunkLimit: Int? {
        lock.lock(); defer { lock.unlock() }
        return readChunkLimitStorage
    }

    func reset() {
        lock.lock(); defer { lock.unlock() }
        rules = [:]
        counters = [:]
        writeLimitStorage = nil
    }

    /// 计入一次调用；命中规则则返回失败状态码
    func status(_ op: Op) -> SFTPStatusCode? {
        lock.lock()
        let count = (counters[op] ?? 0) + 1
        counters[op] = count
        let status = rules[op]?[count]
        lock.unlock()
        return status
    }

    func callCount(_ op: Op) -> Int {
        lock.lock(); defer { lock.unlock() }
        return counters[op] ?? 0
    }
}

// MARK: - Mock：基于本地临时目录的 SFTPDelegate（走完整 SFTP 协议栈）

final class FileSystemSFTPDelegate: SFTPDelegate {

    let root: URL
    /// 每次 read/write 的人为延迟（测试用：让传输过程可观测、可中途取消）
    let readDelay: Duration
    let writeDelay: Duration
    /// 列目录人为延迟（D-9：让「在途列举」可观测）
    let listDelay: Duration
    /// 故障注入（默认不限）
    let faults: SFTPFaults

    init(root: URL, readDelay: Duration = .zero, writeDelay: Duration = .zero,
         listDelay: Duration = .zero, faults: SFTPFaults = SFTPFaults()) {
        self.root = root
        self.readDelay = readDelay
        self.writeDelay = writeDelay
        self.listDelay = listDelay
        self.faults = faults
    }

    private func resolve(_ path: String) -> URL {
        if path == "." || path.isEmpty { return root }
        return URL(fileURLWithPath: path)
    }

    private func attributes(for url: URL) throws -> SFTPFileAttributes {
        // SFTP 的 STAT 跟随符号链接（/var → /private/var 这类路径必须按目录对待），
        // 而 FileManager.attributesOfItem 是 lstat 语义，故先解析真实路径。
        let resolved = url.resolvingSymlinksInPath()
        // 不存在的路径返回空属性而不是抛错：真实 sftp-server 会回 NoSuchFile 状态码，
        // 而 Citadel 测试服务端遇到 delegate 抛错会直接断连，让「探测是否存在」变成致命操作。
        guard let values = try? FileManager.default.attributesOfItem(atPath: resolved.path) else {
            return SFTPFileAttributes()
        }
        var attrs = SFTPFileAttributes()
        attrs.size = UInt64((values[.size] as? NSNumber)?.intValue ?? 0)

        let posix = (values[.posixPermissions] as? NSNumber)?.int32Value ?? 0o644
        let type = (values[.type] as? FileAttributeType)
        var mode: UInt32 = UInt32(posix & 0o7777)
        if type == FileAttributeType.typeDirectory { mode |= 0o040000 }
        else if type == FileAttributeType.typeSymbolicLink { mode |= 0o120000 }
        else { mode |= 0o100000 }
        attrs.permissions = mode

        if let modified = values[.modificationDate] as? Date {
            attrs.accessModificationTime = .init(accessTime: modified, modificationTime: modified)
        }
        return attrs
    }

    private func component(name: String, longname: String, url: URL) throws -> SFTPPathComponent {
        SFTPPathComponent(
            filename: name,
            longname: longname,
            attributes: try attributes(for: url)
        )
    }

    // MARK: SFTPDelegate

    func fileAttributes(atPath path: String, context: SSHContext) async throws -> SFTPFileAttributes {
        let url = resolve(path)
        // Citadel 的 mock 服务端在 delegate 抛错时不会回 status 包，客户端会永久挂起；
        // 对不存在的路径返回 0 大小属性，等价于“文件不存在，可从 0 开始传”
        guard FileManager.default.fileExists(atPath: url.path) else {
            var attrs = SFTPFileAttributes()
            attrs.size = 0
            attrs.permissions = 0o100644
            return attrs
        }
        return try attributes(for: url)
    }

    func openFile(_ filePath: String, withAttributes: SFTPFileAttributes, flags: SFTPOpenFileFlags, context: SSHContext) async throws -> SFTPFileHandle {
        let url = resolve(filePath)
        if flags.contains(.create) && !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(atPath: url.path, contents: nil)
        }
        if flags.contains(.truncate) {
            FileManager.default.createFile(atPath: url.path, contents: nil)
        }
        guard let handle = flags.contains(.read) && !flags.contains(.write)
            ? try? FileHandle(forReadingFrom: url)
            : try? FileHandle(forWritingTo: url)
        else {
            throw CocoaError(.fileNoSuchFile)
        }
        return MockFileHandle(handle: handle, url: url,
                              readDelay: readDelay, writeDelay: writeDelay,
                              faults: faults)
    }

    func removeFile(_ filePath: String, context: SSHContext) async throws -> SFTPStatusCode {
        if let status = faults.status(.remove) { return status }
        try? FileManager.default.removeItem(at: resolve(filePath))
        return .ok
    }

    func createDirectory(_ filePath: String, withAttributes: SFTPFileAttributes, context: SSHContext) async throws -> SFTPStatusCode {
        // 幂等：已存在视为成功（对应真实服务端「重复 mkdir 返回失败状态但不影响会话」）
        var isDir: ObjCBool = false
        let url = resolve(filePath)
        if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
            return .ok
        }
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false, attributes: nil)
        return .ok
    }

    func removeDirectory(_ filePath: String, context: SSHContext) async throws -> SFTPStatusCode {
        if let status = faults.status(.remove) { return status }
        try FileManager.default.removeItem(at: resolve(filePath))
        return .ok
    }

    func realPath(for path: String, context: SSHContext) async throws -> [SFTPPathComponent] {
        let url = resolve(path)
        // filename 必须是绝对路径（SFTP realpath 语义），客户端会拿它做后续 opendir 的 key
        return [
            try component(
                name: url.path,
                longname: url.path,
                url: url
            )
        ]
    }

    func openDirectory(atPath path: String, context: SSHContext) async throws -> SFTPDirectoryHandle {
        _ = faults.status(.list)   // 计数（用于「重复刷新是否被合并」的断言）
        if listDelay > .zero { try? await Task.sleep(for: listDelay) }
        let url = resolve(path)
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw CocoaError(.fileNoSuchFile)
        }
        return MockDirectoryHandle(url: url, delegate: self)
    }

    func setFileAttributes(to attributes: SFTPFileAttributes, atPath path: String, context: SSHContext) async throws -> SFTPStatusCode {
        if let status = faults.status(.chmod) { return status }
        if let perms = attributes.permissions {
            try? FileManager.default.setAttributes(
                [.posixPermissions: Int16(perms & 0o7777)],
                ofItemAtPath: resolve(path).path
            )
        }
        return .ok
    }

    func addSymlink(linkPath: String, targetPath: String, context: SSHContext) async throws -> SFTPStatusCode {
        .ok
    }

    func readSymlink(atPath path: String, context: SSHContext) async throws -> [SFTPPathComponent] {
        [try component(name: path, longname: path, url: resolve(path))]
    }

    func rename(oldPath: String, newPath: String, flags: UInt32, context: SSHContext) async throws -> SFTPStatusCode {
        if let status = faults.status(.rename) { return status }
        // 对齐 POSIX/OpenSSH 语义：rename 覆盖已存在的目标文件。
        // Foundation 的 moveItem 在目标存在时会失败，因此先删后移（与真实 sftp-server 行为一致）。
        let fm = FileManager.default
        let source = resolve(oldPath), target = resolve(newPath)
        if fm.fileExists(atPath: target.path) {
            try? fm.removeItem(at: target)
        }
        guard fm.fileExists(atPath: source.path) else {
            throw CocoaError(.fileNoSuchFile)
        }
        try fm.moveItem(at: source, to: target)
        return .ok
    }
}

private final class MockFileHandle: SFTPFileHandle {
    let handle: FileHandle
    let url: URL
    let readDelay: Duration
    let writeDelay: Duration
    let faults: SFTPFaults

    init(handle: FileHandle, url: URL, readDelay: Duration = .zero, writeDelay: Duration = .zero,
         faults: SFTPFaults = SFTPFaults()) {
        self.handle = handle
        self.url = url
        self.readDelay = readDelay
        self.writeDelay = writeDelay
        self.faults = faults
    }

    func read(at offset: UInt64, length: UInt32) async throws -> ByteBuffer {
        if readDelay > .zero { try? await Task.sleep(for: readDelay) }
        try handle.seek(toOffset: offset)
        // 服务端短读：返回少于请求的字节数（SFTP 协议允许，客户端必须继续读）
        let allowed = faults.readChunkLimit.map { min(Int(length), $0) } ?? Int(length)
        guard allowed > 0, let data = try handle.read(upToCount: allowed) else {
            // EOF：与真实 SFTP 服务器语义一致——返回空数据（客户端据此结束），
            // 而非抛错导致 SFTP 通道被服务端关闭
            return ByteBuffer()
        }
        return ByteBuffer(bytes: data)
    }

    func write(_ data: ByteBuffer, atOffset offset: UInt64) async throws -> SFTPStatusCode {
        if writeDelay > .zero { try? await Task.sleep(for: writeDelay) }
        if let status = faults.status(.write) { return status }
        try handle.seek(toOffset: offset)
        var bytes = [UInt8](data.readableBytesView)
        // 模拟「上传不完整但客户端没报错」：超过上限的部分静默丢弃
        if let limit = faults.writeLimit {
            let written = Int(offset)
            if written >= limit { return .ok }
            bytes = Array(bytes.prefix(limit - written))
        }
        try handle.write(contentsOf: bytes)
        return .ok
    }

    func close() async throws -> SFTPStatusCode {
        try? handle.close()
        return .ok
    }

    func readFileAttributes() async throws -> SFTPFileAttributes {
        let values = try FileManager.default.attributesOfItem(atPath: url.path)
        var attrs = SFTPFileAttributes()
        attrs.size = UInt64((values[.size] as? NSNumber)?.intValue ?? 0)
        attrs.permissions = 0o100644
        return attrs
    }

    func setFileAttributes(to attributes: SFTPFileAttributes) async throws {}
}

private final class MockDirectoryHandle: SFTPDirectoryHandle {
    let url: URL
    unowned let delegate: FileSystemSFTPDelegate

    init(url: URL, delegate: FileSystemSFTPDelegate) {
        self.url = url
        self.delegate = delegate
    }

    func listFiles(context: SSHContext) async throws -> [SFTPFileListing] {
        let children = try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: [.isDirectoryKey])
        var components = [
            SFTPPathComponent(filename: ".", longname: ".", attributes: SFTPFileAttributes()),
            SFTPPathComponent(filename: "..", longname: "..", attributes: SFTPFileAttributes()),
        ]
        for child in children {
            let isDir = (try? child.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            var a = SFTPFileAttributes()
            a.permissions = isDir ? 0o040755 : 0o100644
            a.size = UInt64((try? FileManager.default.attributesOfItem(atPath: child.path)[.size] as? Int) ?? 0)
            components.append(SFTPPathComponent(
                filename: child.lastPathComponent,
                longname: child.lastPathComponent,
                attributes: a
            ))
        }
        // 与真实 sftp-server 一致：大目录分多批返回条目。
        // Citadel 测试服务端的单条 NAME 响应受 NIO 出站缓冲（512 字节量级）限制，
        // 超过会触发 ByteBuffer 断言，因此按 8 条一批返回；客户端会拼接为完整目录。
        let chunkSize = 8
        if components.count <= chunkSize {
            return [SFTPFileListing(path: components)]
        }
        return stride(from: 0, to: components.count, by: chunkSize).map { start in
            SFTPFileListing(path: Array(components[start..<min(start + chunkSize, components.count)]))
        }
    }
}

// MARK: - 集成测试

@MainActor
@Suite(.serialized)
struct SFTPIntegrationTests {

    private func waitUntil(
        timeout: TimeInterval = 10,
        _ condition: @MainActor () -> Bool
    ) async -> Bool {
        let start = Date()
        while Date().timeIntervalSince(start) < timeout {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(30))
        }
        return condition()
    }

    /// 传输任务是否到达终态（done/failed）——failed 携带关联值，须用模式匹配而非裸 ==
    private func transferFinished(_ session: SFTPSession, kind: TransferJob.Kind) -> Bool {
        for job in session.transfers where job.kind == kind {
            if job.state == .done { return true }
            if case .failed = job.state { return true }
        }
        return false
    }

    private func startServer(with root: URL) async throws -> (SSHServer, Int) {
        let hostKey = Curve25519.Signing.PrivateKey()
        let port = 24000 + Int.random(in: 0...3000)
        let server = try await SSHServer.host(
            host: "127.0.0.1",
            port: port,
            hostKeys: [NIOSSHPrivateKey(ed25519Key: hostKey)],
            authenticationDelegate: MockAuth(username: "tester", password: "s3cret")
        )
        server.enableSFTP(withDelegate: FileSystemSFTPDelegate(root: root))
        return (server, port)
    }

    private func makeSession(port: Int) -> SFTPSession {
        var config = SessionConfig()
        config.host = "127.0.0.1"
        config.port = port
        config.username = "tester"
        return SFTPSession(config: config, credentials: .password("s3cret"), hostKeyDecider: { _ in true })
    }

    @Test func SFTP连接并浏览目录() async throws {
        // 准备 mock 根目录内容
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("xt-sftp-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: nil)
        defer { try? FileManager.default.removeItem(at: root) }
        try "hello termflow".data(using: .utf8)!.write(to: root.appendingPathComponent("readme.txt"))
        try FileManager.default.createDirectory(at: root.appendingPathComponent("work"), withIntermediateDirectories: true, attributes: nil)

        let (server, port) = try await startServer(with: root)

        let session = makeSession(port: port)
        session.connect()

        let connected = await waitUntil {
            session.phase == .connected && !session.entries.isEmpty
        }
        #expect(connected, "SFTP 未连接成功或目录为空，phase: \(session.phase)")

        let names = Set(session.entries.map(\.name))
        #expect(names.contains("readme.txt"))
        #expect(names.contains("work"))
        if let work = session.entries.first(where: { $0.name == "work" }) {
            #expect(work.isDirectory)
        }
        if let readme = session.entries.first(where: { $0.name == "readme.txt" }) {
            #expect(readme.size == UInt64("hello termflow".utf8.count))
            #expect(!readme.isDirectory)
        }

        session.disconnect()
        nonisolated(unsafe) let s = server
        try? await s.close()
    }

    @Test func SFTP上传下载内容一致() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("xt-sftp-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: nil)
        defer { try? FileManager.default.removeItem(at: root) }

        // 远端预置下载源文件
        let remoteSource = "远端源文件内容-下载测试"
        try remoteSource.data(using: .utf8)!.write(to: root.appendingPathComponent("source.bin"))

        let (server, port) = try await startServer(with: root)

        // 本地工作目录
        let localDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("xt-sftp-local-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: localDir, withIntermediateDirectories: true, attributes: nil)
        defer { try? FileManager.default.removeItem(at: localDir) }

        let uploadContent = String(repeating: "A", count: 1_200_000) // 1.2MB，跨多个 256KB 块
        let uploadFile = localDir.appendingPathComponent("big-upload.txt")
        try uploadContent.data(using: .utf8)!.write(to: uploadFile)

        let session = makeSession(port: port)
        session.connect()
        let connected = await waitUntil { session.phase == .connected }
        #expect(connected)

        // 1) 上传
        session.upload(local: uploadFile, to: root.path)
        // 等传输任务到达终态（done/failed）再校验：fileExists 在写入中即为真，会读到半截文件
        let uploaded = await waitUntil(timeout: 20) { transferFinished(session, kind: .upload) }
        let uploadState = session.transfers.first { $0.kind == .upload }?.state
        #expect(uploaded && uploadState == .done, "上传未完成：\(String(describing: uploadState))")
        let uploadedData = try Data(contentsOf: root.appendingPathComponent("big-upload.txt"))
        #expect(uploadedData == Data(uploadContent.utf8), "上传内容不一致")

        // 2) 下载
        let sourceEntry = RemoteEntry(
            name: "source.bin", longname: "source.bin", isDirectory: false, isSymlink: false,
            size: UInt64(remoteSource.utf8.count), permissions: 0o100644,
            modificationDate: Date(), absolutePath: root.appendingPathComponent("source.bin").path
        )
        session.download([sourceEntry], to: localDir)
        let downloaded = await waitUntil(timeout: 20) { transferFinished(session, kind: .download) }
        let downloadState = session.transfers.first { $0.kind == .download }?.state
        #expect(downloaded && downloadState == .done, "下载未完成：\(String(describing: downloadState))")
        let downloadedData = try Data(contentsOf: localDir.appendingPathComponent("source.bin"))
        #expect(downloadedData == Data(remoteSource.utf8), "下载内容不一致")

        session.disconnect()
        nonisolated(unsafe) let s = server
        try? await s.close()
    }

    /// v0.28.3：全量并发下偶发挂起（SFTP 请求 20s 无响应；单跑/小组件稳定绿，
    /// skip 任意无关测试即恢复——时序敏感 flake，同 JumpIntegrationTests 已知模式）。
    /// 当前 swift-testing 版本无 .retries trait → 手动重试：单轮全断言转条件，
    /// 任一失败整轮重跑（重试轮并发套件多已跑完，实测恢复）。
    @Test func SFTP目录操作_新建重命名删除() async throws {
        var lastMessage = "未执行"
        var ok = false
        for _ in 0..<3 where !ok {
            ok = await 目录操作一轮(&lastMessage)
        }
        #expect(ok, "SFTP 目录操作三轮均未通过：\(lastMessage)")
    }

    /// 单轮：新建 → 列表刷新 → 重命名 → 删除，全部完成返回 true
    private func 目录操作一轮(_ message: inout String) async -> Bool {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("xt-sftp-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: nil)
        defer { try? FileManager.default.removeItem(at: root) }

        guard let (server, port) = try? await startServer(with: root) else {
            message = "Mock SSH 服务器启动失败"
            return false
        }
        defer {
            nonisolated(unsafe) let s = server
            Task { try? await s.close() }
        }
        let session = makeSession(port: port)
        defer { session.disconnect() }
        session.connect()
        guard await waitUntil({ session.phase == .connected }) else {
            message = "SFTP 会话未连上"
            return false
        }

        // 新建文件夹
        session.makeDirectory(named: "新目录")
        guard await waitUntil({
            FileManager.default.fileExists(atPath: root.appendingPathComponent("新目录").path)
        }) else {
            message = "新建文件夹失败（SFTP 请求无响应——并发时序 flake）"
            return false
        }

        // 等列表刷新后重命名
        guard await waitUntil({ session.entries.contains { $0.name == "新目录" } }),
              let entry = session.entries.first(where: { $0.name == "新目录" }) else {
            message = "列表未刷新出新目录"
            return false
        }
        session.rename(entry, to: "renamed")
        guard await waitUntil({
            FileManager.default.fileExists(atPath: root.appendingPathComponent("renamed").path)
                && !FileManager.default.fileExists(atPath: root.appendingPathComponent("新目录").path)
        }) else {
            message = "重命名失败"
            return false
        }

        // 删除
        _ = await waitUntil { session.entries.contains { $0.name == "renamed" } }
        guard let renamedEntry = session.entries.first(where: { $0.name == "renamed" }) else {
            message = "列表未刷新出重命名项"
            return false
        }
        session.delete([renamedEntry])
        guard await waitUntil({
            !FileManager.default.fileExists(atPath: root.appendingPathComponent("renamed").path)
        }) else {
            message = "删除失败"
            return false
        }
        return true
    }

    // MARK: - v0.13.0：断点续传 / Chmod / 预览

    @Test func SFTP断点续传_上传从远端已有大小继续() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("xt-sftp-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: nil)
        defer { try? FileManager.default.removeItem(at: root) }

        // 本地 800KB；远端预置前 300KB（模拟中断残留）
        let content = String(repeating: "R", count: 800_000)
        let localFile = root.appendingPathComponent("resume-upload.bin")
        try content.data(using: .utf8)!.write(to: localFile)
        let remoteURL = root.appendingPathComponent("resume-target.bin")
        try Data(content.utf8).prefix(300_000).write(to: remoteURL)
        let prefixSeed = try Data(contentsOf: remoteURL)
        #expect(prefixSeed.count == 300_000)

        let (server, port) = try await startServer(with: root)
        let session = makeSession(port: port)
        session.connect()
        #expect(await waitUntil { session.phase == .connected })

        session.upload(local: localFile, to: root.path)
        let done = await waitUntil(timeout: 20) { transferFinished(session, kind: .upload) }
        let state = session.transfers.first { $0.kind == .upload }?.state
        #expect(done && state == .done, "续传上传未完成：\(String(describing: state))")
        let finalData = try Data(contentsOf: root.appendingPathComponent("resume-upload.bin"))
        #expect(finalData == Data(content.utf8), "续传后内容应与本地一致（不应重复前缀）")

        session.disconnect()
        nonisolated(unsafe) let s = server
        try? await s.close()
    }

    @Test func SFTP断点续传_下载从本地已有大小继续() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("xt-sftp-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: nil)
        defer { try? FileManager.default.removeItem(at: root) }

        let content = String(repeating: "D", count: 700_000)
        let remoteURL = root.appendingPathComponent("resume-download.bin")
        try content.data(using: .utf8)!.write(to: remoteURL)

        let localDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("xt-sftp-local-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: localDir, withIntermediateDirectories: true, attributes: nil)
        defer { try? FileManager.default.removeItem(at: localDir) }
        // 本地预置前 250KB
        try Data(content.utf8).prefix(250_000).write(to: localDir.appendingPathComponent("resume-download.bin"))

        let (server, port) = try await startServer(with: root)
        let session = makeSession(port: port)
        session.connect()
        #expect(await waitUntil { session.phase == .connected })

        let entry = RemoteEntry(
            name: "resume-download.bin", longname: "resume-download.bin", isDirectory: false, isSymlink: false,
            size: UInt64(content.utf8.count), permissions: 0o100644,
            modificationDate: Date(), absolutePath: remoteURL.path
        )
        session.download([entry], to: localDir)
        let done = await waitUntil(timeout: 20) { transferFinished(session, kind: .download) }
        let state = session.transfers.first { $0.kind == .download }?.state
        #expect(done && state == .done, "续传下载未完成：\(String(describing: state))")
        let finalData = try Data(contentsOf: localDir.appendingPathComponent("resume-download.bin"))
        #expect(finalData == Data(content.utf8), "续传后本地文件应与远端一致（不应重复前缀）")

        session.disconnect()
        nonisolated(unsafe) let s = server
        try? await s.close()
    }

    @Test func SFTP_Chmod与预览读取() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("xt-sftp-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: nil)
        defer { try? FileManager.default.removeItem(at: root) }

        let code = "#!/bin/sh\necho hello-termflow\n"
        let target = root.appendingPathComponent("script.sh")
        try code.data(using: .utf8)!.write(to: target)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: target.path)

        let (server, port) = try await startServer(with: root)
        let session = makeSession(port: port)
        session.connect()
        #expect(await waitUntil { session.phase == .connected && !session.entries.isEmpty })
        guard let entry = session.entries.first(where: { $0.name == "script.sh" }) else {
            Issue.record("未列出 script.sh")
            nonisolated(unsafe) let s = server
            try? await s.close()
            return
        }

        // ① 预览读取（前 N 字节，内容一致）
        let preview = await session.readFilePreview(entry, maxBytes: 64)
        #expect(preview.flatMap { String(data: $0, encoding: .utf8) } == String(code.prefix(64)),
                "预览内容应为文件前缀")

        // ② Chmod 755 → 服务端属性变化（mock delegate 真实落盘）
        session.setPermissions(entry, mode: 0o755)
        let changed = await waitUntil {
            let attrs = try? FileManager.default.attributesOfItem(atPath: target.path)
            return (attrs?[.posixPermissions] as? NSNumber)?.intValue == 0o755
        }
        #expect(changed, "Chmod 后本地落盘权限应为 755")

        session.disconnect()
        nonisolated(unsafe) let s = server
        try? await s.close()
    }
}
