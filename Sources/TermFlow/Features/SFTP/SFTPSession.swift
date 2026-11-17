import Foundation
import Combine
import Citadel
import NIO

/// 远程目录条目（Sendable，跨域传输用）
struct RemoteEntry: Identifiable, Hashable, Sendable {
    let name: String
    let longname: String
    let isDirectory: Bool
    let isSymlink: Bool
    let size: UInt64?
    let permissions: UInt32?
    let modificationDate: Date?
    let absolutePath: String

    var id: String { absolutePath }

    /// 人类可读大小
    var sizeLabel: String {
        guard let size, !isDirectory else { return "—" }
        return ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)
    }

    /// rwxr-xr-x 形式
    var permissionLabel: String {
        guard let permissions else { return "—" }
        let perms: [(UInt32, String)] = [
            (0o400, "r"), (0o200, "w"), (0o100, "x"),
            (0o040, "r"), (0o020, "w"), (0o010, "x"),
            (0o004, "r"), (0o002, "w"), (0o001, "x"),
        ]
        let type: String
        if isDirectory { type = "d" } else if isSymlink { type = "l" } else { type = "-" }
        return type + perms.map { (permissions & $0.0) != 0 ? $0.1 : "-" }.joined()
    }

    init?(component: SFTPPathComponent, parentDir: String) {
        guard component.filename != ".", component.filename != ".." else { return nil }
        self.init(
            name: component.filename,
            longname: component.longname,
            isDirectory: (component.attributes.permissions ?? 0) & 0o170000 == 0o040000,
            isSymlink: (component.attributes.permissions ?? 0) & 0o170000 == 0o120000,
            size: component.attributes.size,
            permissions: component.attributes.permissions,
            modificationDate: component.attributes.accessModificationTime?.modificationTime,
            absolutePath: parentDir.hasSuffix("/")
                ? parentDir + component.filename
                : parentDir + "/" + component.filename
        )
    }

    init(
        name: String,
        longname: String,
        isDirectory: Bool,
        isSymlink: Bool,
        size: UInt64?,
        permissions: UInt32?,
        modificationDate: Date?,
        absolutePath: String
    ) {
        self.name = name
        self.longname = longname
        self.isDirectory = isDirectory
        self.isSymlink = isSymlink
        self.size = size
        self.permissions = permissions
        self.modificationDate = modificationDate
        self.absolutePath = absolutePath
    }
}

/// 传输任务（Sendable，跨域传输用）
struct TransferJob: Identifiable, Sendable, Equatable {
    enum Kind: Sendable, Equatable {
        case upload
        case download
    }
    enum State: Sendable, Equatable {
        case queued
        case running
        case done
        case failed(String)
    }

    nonisolated let id = UUID()
    let kind: Kind
    let sourceName: String
    let destination: String
    let totalBytes: UInt64?
    var transferredBytes: UInt64 = 0
    var state: State = .queued
    /// 实时速率（字节/秒；完成/失败后归零，排队为 0）
    var bytesPerSecond: Double = 0
    /// 断点续传重试所需的本地/远端路径
    var localPath: String?
    var remotePath: String?

    var progress: Double {
        guard let totalBytes, totalBytes > 0 else { return 0 }
        return min(Double(transferredBytes) / Double(totalBytes), 1)
    }
}

extension TransferJob.State {
    /// 展示文案（底栏传输队列 / SFTP 浏览器共用）
    var label: String {
        switch self {
        case .queued: return "排队中"
        case .running: return "传输中"
        case .done: return "完成"
        case .failed: return "失败"
        }
    }

    var isFailed: Bool {
        if case .failed = self { return true }
        return false
    }
}

/// 一个 SFTP 文件管理会话（独立 SSH 连接，与终端标签互不干扰）
@MainActor
final class SFTPSession: ObservableObject, Identifiable {

    enum Phase: Equatable {
        case idle
        case connecting
        case connected
        case failed(String)
        case closed
    }

    nonisolated let id = UUID()
    nonisolated let config: SessionConfig
    nonisolated let credentials: TerminalSession.Credentials
    /// 跳板连接计划（v0.7.0；默认直连）
    nonisolated let jumpPlan: SSHJumpPlan

    /// SSHClient / SFTPClient 底层为 NIO channel + eventLoop promise map，
    /// 线程安全；Swift 6 无 Sendable 标注，用 nonisolated(unsafe) 存储避免检查误报
    nonisolated(unsafe) private var sshClient: SSHClient?
    nonisolated(unsafe) private var sftpClient: SFTPClient?
    /// 跳板链（关闭联动；空 = 直连）
    nonisolated(unsafe) private var bastions: [SSHClient] = []

    @Published private(set) var phase: Phase = .idle
    /// 相位变化向 AppState 的转发桥（由 AppState 装配；会话释放自动取消）。
    /// 与 TerminalSession 同规则：观察 AppState 的视图（会话列表在线状态）能感知连接建立/断开
    var phaseForwarding: AnyCancellable?
    @Published private(set) var currentPath = "/"
    @Published private(set) var entries: [RemoteEntry] = []
    @Published private(set) var listing = false
    @Published private(set) var transfers: [TransferJob] = []
    @Published private(set) var statusMessage: String?

    /// 速率采样（jobId → 上次采样时间与字节数）
    private var speedSamples: [UUID: (Date, UInt64)] = [:]
    /// 远端能力缓存（tar+gzip 可用性；智能上传决策用；nil = 未检测）
    private(set) var hasTarGzip: Bool?

    // 交互确认（由 UI 展示 alert）
    @Published var pendingRename: RemoteEntry?
    @Published var pendingDelete: [RemoteEntry] = []

    private var operationTask: Task<Void, Never>?
    private var userClosed = false

    /// 终端标签通过 OSC 7 上报的远程目录（优先作为打开时的起始目录）
    var preferredInitialPath: String?

    /// 工作区恢复的会话：不自动连接，等待用户点击连接
    var isRestored = false

    init(config: SessionConfig, credentials: TerminalSession.Credentials,
         hostKeyDecider: @Sendable @escaping (HostKeyChallenge) async -> Bool,
         jumpPlan: SSHJumpPlan = .direct) {
        self.config = config
        self.credentials = credentials
        self.hostKeyDecider = hostKeyDecider
        self.jumpPlan = jumpPlan
    }

    /// 主机密钥决策（TOFU）：必传
    nonisolated let hostKeyDecider: @Sendable (HostKeyChallenge) async -> Bool

    var isEnded: Bool {
        switch phase {
        case .closed, .failed: return true
        default: return false
        }
    }

    // MARK: - 生命周期

    func connect() {
        guard phase == .idle, !userClosed else { return }
        phase = .connecting
        operationTask = Task {
            do {
                let home = try await performConnect()
                phase = .connected
                await list(preferredInitialPath ?? home)
            } catch {
                phase = .failed(error is HostKeyRejected
                    ? "主机密钥校验失败：连接被拒绝"
                    : error.localizedDescription)
            }
        }
    }

    func disconnect() {
        userClosed = true
        operationTask?.cancel()
        operationTask = nil
        Task { await self.performDisconnectClose() }
        phase = .closed
    }

    /// 关闭动作整体在 nonisolated 域执行，避免 non-Sendable 客户端引用跨域发送
    nonisolated private func performDisconnectClose() async {
        try? await sftpClient?.close()
        try? await sshClient?.close()
        // 跳板链联动（内 → 外）
        for bastion in bastions.reversed() {
            try? await bastion.close()
        }
        bastions = []
    }

    // MARK: - 交互确认入口（UI 右键菜单调用）

    func renamePrompt(_ entry: RemoteEntry) {
        pendingRename = entry
    }

    func requestDeleteConfirmation(_ entries: [RemoteEntry]) {
        pendingDelete = entries
    }

    func confirmDelete() {
        let targets = pendingDelete
        pendingDelete = []
        guard !targets.isEmpty else { return }
        delete(targets)
    }

    // MARK: - 远程目录操作（MainActor 入口 → nonisolated 执行域）

    func list(_ path: String) {
        guard !listing else { return }
        listing = true
        statusMessage = nil
        operationTask = Task {
            do {
                let (resolved, items) = try await performList(path)
                currentPath = resolved
                entries = items
            } catch {
                statusMessage = "读取目录失败：\(error.localizedDescription)"
            }
            listing = false
        }
    }

    func refresh() {
        list(currentPath)
    }

    func enter(_ entry: RemoteEntry) {
        guard entry.isDirectory else { return }
        list(entry.absolutePath)
    }

    func goUp() {
        guard currentPath != "/" else { return }
        let parent = (currentPath as NSString).deletingLastPathComponent
        list(parent.isEmpty ? "/" : parent)
    }

    func makeDirectory(named name: String) {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        let target = joinPath(currentPath, clean)
        operationTask = Task {
            do {
                try await performMkdir(target)
                await refresh()
            } catch {
                statusMessage = "新建文件夹失败：\(error.localizedDescription)"
            }
        }
    }

    func delete(_ entries: [RemoteEntry]) {
        guard !entries.isEmpty else { return }
        operationTask = Task {
            for entry in entries {
                do {
                    try await performDelete(entry)
                } catch {
                    statusMessage = "删除 \(entry.name) 失败：\(error.localizedDescription)"
                }
            }
            await refresh()
        }
    }

    func rename(_ entry: RemoteEntry, to newName: String) {
        let clean = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, clean != entry.name else { return }
        let target = joinPath((entry.absolutePath as NSString).deletingLastPathComponent, clean)
        operationTask = Task {
            do {
                try await performRename(entry.absolutePath, to: target)
                await refresh()
            } catch {
                statusMessage = "重命名失败：\(error.localizedDescription)"
            }
        }
    }

    // MARK: - 传输

    /// 上传本地文件/目录到远程目录
    func upload(local url: URL, to remoteDir: String? = nil) {
        let targetDir = remoteDir ?? currentPath
        operationTask = Task {
            await uploadRecursive(local: url, to: targetDir)
            await refresh()
        }
    }

    /// 下载远程条目到本地目录
    func download(_ entries: [RemoteEntry], to localDir: URL) {
        operationTask = Task {
            for entry in entries {
                await downloadRecursive(entry: entry, into: localDir)
            }
        }
    }

    private func uploadRecursive(local url: URL, to remoteDir: String) async {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else { return }

        if isDir.boolValue {
            let dirName = url.lastPathComponent
            let remoteDirPath = joinPath(remoteDir, dirName)
            try? await performMkdir(remoteDirPath)
            let children = (try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)) ?? []
            for child in children {
                await uploadRecursive(local: child, to: remoteDirPath)
            }
        } else {
            let remotePath = joinPath(remoteDir, url.lastPathComponent)
            await transferFile(
                kind: .upload,
                sourceName: url.lastPathComponent,
                destination: remotePath,
                totalBytes: (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? UInt64) ?? nil,
                localPath: url.path,
                remotePath: remotePath
            ) { jobId in
                try await self.performUpload(local: url, remotePath: remotePath, jobId: jobId)
            }
        }
    }

    private func downloadRecursive(entry: RemoteEntry, into localDir: URL) async {
        if entry.isDirectory {
            let dirURL = localDir.appendingPathComponent(entry.name, isDirectory: true)
            try? FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
            // 递归列目录继续下载
            do {
                let (_, items) = try await performList(entry.absolutePath)
                for item in items {
                    let child = RemoteEntry(
                        name: item.name, longname: item.longname, isDirectory: item.isDirectory,
                        isSymlink: item.isSymlink, size: item.size, permissions: item.permissions,
                        modificationDate: item.modificationDate,
                        absolutePath: joinPath(entry.absolutePath, item.name)
                    )
                    await downloadRecursive(entry: child, into: dirURL)
                }
            } catch {
                statusMessage = "读取 \(entry.name) 失败：\(error.localizedDescription)"
            }
        } else {
            let localURL = localDir.appendingPathComponent(entry.name)
            await transferFile(
                kind: .download,
                sourceName: entry.name,
                destination: localURL.path,
                totalBytes: entry.size,
                localPath: localURL.path,
                remotePath: entry.absolutePath
            ) { jobId in
                try await self.performDownload(remotePath: entry.absolutePath, to: localURL, jobId: jobId)
            }
        }
    }

    /// 注册传输任务并执行，实时回报进度；返回是否成功（供压缩上传等串行流程判断）
    @discardableResult
    private func transferFile(
        kind: TransferJob.Kind,
        sourceName: String,
        destination: String,
        totalBytes: UInt64?,
        localPath: String? = nil,
        remotePath: String? = nil,
        operation: (_ jobId: UUID) async throws -> Void
    ) async -> Bool {
        var job = TransferJob(
            kind: kind, sourceName: sourceName, destination: destination, totalBytes: totalBytes
        )
        job.localPath = localPath
        job.remotePath = remotePath
        job.state = .running
        let jobId = job.id
        transfers.removeAll { $0.state == .done }  // 已完成的滚动清理
        transfers.append(job)
        updateJob(jobId) { $0.transferredBytes = 0 }

        do {
            try await operation(jobId)
            updateJob(jobId) { $0.state = .done; $0.transferredBytes = $0.totalBytes ?? 0; $0.bytesPerSecond = 0 }
            speedSamples[jobId] = nil
            return true
        } catch {
            updateJob(jobId) { $0.state = .failed(error.localizedDescription); $0.bytesPerSecond = 0 }
            speedSamples[jobId] = nil
            return false
        }
    }

    private func updateJob(_ id: UUID, _ mutate: (inout TransferJob) -> Void) {
        guard let idx = transfers.firstIndex(where: { $0.id == id }) else { return }
        mutate(&transfers[idx])
    }

    /// v0.28.9 传输中心「清空历史」：移除已完成/失败任务（排队/传输中的保留）
    func clearFinishedTransfers() {
        transfers.removeAll { job in
            switch job.state {
            case .done, .failed: return true
            default: return false
            }
        }
    }

    /// 供 nonisolated 传输域回报进度（进度是 Sendable 数值）
    nonisolated private func pushProgress(jobId: UUID, bytes: UInt64) async {
        await updateJobOnMain(jobId, bytes)
    }

    private func updateJobOnMain(_ id: UUID, _ bytes: UInt64) {
        let now = Date()
        if let (lastDate, lastBytes) = speedSamples[id] {
            let dt = now.timeIntervalSince(lastDate)
            if dt >= 0.4 {
                let delta = bytes >= lastBytes ? bytes - lastBytes : 0
                updateJob(id) { $0.bytesPerSecond = Double(delta) / dt }
                speedSamples[id] = (now, bytes)
            }
        } else {
            speedSamples[id] = (now, bytes)
        }
        updateJob(id) { $0.transferredBytes = bytes }
    }

    // MARK: - 断点续传 / 常用文件操作（v0.13.0 SFTP 双栏）

    /// 重试失败任务（断点续传：上传从远端已有大小续；下载从本地已有大小续）
    func resumeTransfer(_ jobID: UUID) {
        guard let idx = transfers.firstIndex(where: { $0.id == jobID }),
              transfers[idx].state.isFailed else { return }
        let job = transfers[idx]
        guard let localPath = job.localPath, let remotePath = job.remotePath else { return }
        transfers[idx].state = .running
        operationTask = Task {
            do {
                switch job.kind {
                case .upload:
                    try await performUpload(local: URL(fileURLWithPath: localPath), remotePath: remotePath, jobId: jobID)
                case .download:
                    try await performDownload(remotePath: remotePath, to: URL(fileURLWithPath: localPath), jobId: jobID)
                }
                updateJob(jobID) {
                    $0.state = .done
                    $0.transferredBytes = $0.totalBytes ?? $0.transferredBytes
                    $0.bytesPerSecond = 0
                }
                speedSamples[jobID] = nil
                await refresh()
            } catch {
                updateJob(jobID) { $0.state = .failed(error.localizedDescription); $0.bytesPerSecond = 0 }
                speedSamples[jobID] = nil
            }
        }
    }

    /// 修改权限（Chmod，八进制 mode 如 0o644）
    func setPermissions(_ entry: RemoteEntry, mode: UInt32) {
        operationTask = Task {
            do {
                try await performChmod(entry.absolutePath, mode: mode)
                await refresh()
            } catch {
                statusMessage = "修改权限失败：\(error.localizedDescription)"
            }
        }
    }

    /// 预览：读取远端文件前 maxBytes 字节（文本/图片预览用）
    func readFilePreview(_ entry: RemoteEntry, maxBytes: UInt64 = 256 * 1024) async -> Data? {
        guard !entry.isDirectory else { return nil }
        return try? await performReadFile(entry.absolutePath, maxBytes: maxBytes)
    }

    /// 智能文件夹上传：自动检测远端能力，压缩（≥15 文件且有 tar+gzip）或并发（4 路）择优
    func uploadFolderSmart(local url: URL, to remoteDir: String? = nil) {
        let targetDir = remoteDir ?? currentPath
        operationTask = Task {
            let stats = SFTPUploadPlanner.statistics(for: url)
            let caps = await ensureRemoteCapabilities()
            let mode = SFTPUploadPlanner.decide(stats: stats, hasTarGzip: caps)
            statusMessage = nil
            switch mode {
            case .single:
                await uploadRecursive(local: url, to: targetDir)
            case .concurrent:
                await uploadConcurrent(local: url, to: targetDir)
            case .compress:
                do {
                    try await uploadCompressed(local: url, to: targetDir)
                } catch {
                    statusMessage = "压缩上传失败：\(error.localizedDescription)"
                }
            }
            await refresh()
        }
    }

    /// 远端能力检测（tar+gzip；缓存）
    func ensureRemoteCapabilities() async -> Bool {
        if let hasTarGzip { return hasTarGzip }
        let result = (try? await performExec(
            "if command -v tar >/dev/null 2>&1 && command -v gzip >/dev/null 2>&1; then echo TF_HAS_TAR; fi"
        )) ?? ""
        let has = result.contains("TF_HAS_TAR")
        hasTarGzip = has
        return has
    }

    /// 并发直传（v0.28.65：路数可配置，默认 4）：先建目录结构，再分批并发上传
    private func uploadConcurrent(local url: URL, to remoteDir: String) async {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else { return }
        if !isDir.boolValue {
            await uploadRecursive(local: url, to: remoteDir)
            return
        }
        let maxConcurrent = TerminalSettings.configuredMaxConcurrentUploads()
        let baseDir = joinPath(remoteDir, url.lastPathComponent)
        // 同步收集目录/文件树（DirectoryEnumerator 迭代在 async 上下文不可用）
        let tree = Self.collectTree(at: url)
        var dirs: [String] = [baseDir]
        dirs.append(contentsOf: tree.dirs.map { joinPath(baseDir, $0) })
        let files: [(URL, String)] = tree.files.map { ($0, joinPath(baseDir, $1)) }
        for dir in dirs { try? await performMkdir(dir) }
        var batch: [(URL, String)] = []
        for item in files {
            batch.append(item)
            if batch.count >= maxConcurrent {
                await uploadBatch(batch)
                batch = []
            }
        }
        if !batch.isEmpty { await uploadBatch(batch) }
    }

    private func uploadBatch(_ files: [(URL, String)]) async {
        await withTaskGroup(of: Void.self) { group in
            for (localURL, remotePath) in files {
                group.addTask {
                    await self.transferFile(
                        kind: .upload,
                        sourceName: localURL.lastPathComponent,
                        destination: remotePath,
                        totalBytes: (try? FileManager.default.attributesOfItem(atPath: localURL.path)[.size] as? UInt64) ?? nil,
                        localPath: localURL.path,
                        remotePath: remotePath
                    ) { jobId in
                        try await self.performUpload(local: localURL, remotePath: remotePath, jobId: jobId)
                    }
                }
            }
        }
    }

    /// 压缩上传：本地 tar.gz → 上传单文件 → 远端解包清理
    private func uploadCompressed(local url: URL, to remoteDir: String) async throws {
        let fm = FileManager.default
        let parent = url.deletingLastPathComponent()
        let name = url.lastPathComponent
        let archiveName = "tf-upload-\(UUID().uuidString.prefix(8)).tar.gz"
        let archiveURL = fm.temporaryDirectory.appendingPathComponent(archiveName)
        defer { try? fm.removeItem(at: archiveURL) }

        // 1) 本地打包（后台线程）
        try await Task.detached(priority: .userInitiated) {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
            p.arguments = ["-czf", archiveURL.path, "-C", parent.path, name]
            try p.run()
            p.waitUntilExit()
            if p.terminationStatus != 0 { throw SFTPSessionError.compressFailed }
        }.value

        // 2) 上传归档（进度 = 归档字节）
        let archiveSize = (try? fm.attributesOfItem(atPath: archiveURL.path)[.size] as? UInt64) ?? nil
        let remoteArchive = joinPath(remoteDir, archiveName)
        let ok = await transferFile(
            kind: .upload,
            sourceName: "\(name).tar.gz（压缩模式）",
            destination: remoteArchive,
            totalBytes: archiveSize,
            localPath: archiveURL.path,
            remotePath: remoteArchive
        ) { jobId in
            try await self.performUpload(local: archiveURL, remotePath: remoteArchive, jobId: jobId)
        }
        guard ok else { throw SFTPSessionError.uploadFailed }

        // 3) 远端解包并清理
        _ = try await performExec(
            "cd '\(remoteDir.replacingOccurrences(of: "'", with: "'\\''"))' && tar -xzf '\(archiveName)' && rm -f '\(archiveName)'"
        )
    }

    // MARK: - nonisolated 执行域（全部 SSH/SFTP 网络操作）

    nonisolated private func performConnect() async throws -> String {
        let targetHop = SSHHop(config: config, credentials: credentials, hostKeyDecider: hostKeyDecider)
        let conn = try await SSHConnectionFactory.connect(target: targetHop, plan: jumpPlan)
        let client = conn.client
        let sftp = try await client.openSFTP()
        sshClient = client
        bastions = conn.bastions
        sftpClient = sftp
        // realpath "." = 用户 home
        return try await sftp.getRealPath(atPath: ".")
    }

    nonisolated private func performList(_ path: String) async throws -> (String, [RemoteEntry]) {
        guard let sftpClient else { throw SFTPError.connectionClosed }
        let resolved = try await sftpClient.getRealPath(atPath: path)
        let names = try await sftpClient.listDirectory(atPath: resolved)
        let items = names
            .flatMap(\.components)
            .compactMap { RemoteEntry(component: $0, parentDir: resolved) }
            .sorted { a, b in
                if a.isDirectory != b.isDirectory { return a.isDirectory }
                return a.name.localizedCompare(b.name) == .orderedAscending
            }
        return (resolved, items)
    }

    nonisolated private func performMkdir(_ path: String) async throws {
        guard let sftpClient else { throw SFTPError.connectionClosed }
        try await sftpClient.createDirectory(atPath: path)
    }

    nonisolated private func performDelete(_ entry: RemoteEntry) async throws {
        guard let sftpClient else { throw SFTPError.connectionClosed }
        if entry.isDirectory {
            try await sftpClient.rmdir(at: entry.absolutePath)
        } else {
            try await sftpClient.remove(at: entry.absolutePath)
        }
    }

    nonisolated private func performRename(_ from: String, to: String) async throws {
        guard let sftpClient else { throw SFTPError.connectionClosed }
        try await sftpClient.rename(at: from, to: to)
    }

    nonisolated private func performChmod(_ path: String, mode: UInt32) async throws {
        guard let sftpClient else { throw SFTPError.connectionClosed }
        var attributes = SFTPFileAttributes()
        attributes.permissions = mode
        try await sftpClient.setAttributes(at: path, to: attributes)
    }

    nonisolated private func performReadFile(_ path: String, maxBytes: UInt64) async throws -> Data {
        guard let sftpClient else { throw SFTPError.connectionClosed }
        let attrs = try await sftpClient.getAttributes(at: path)
        let length = UInt32(min(attrs.size ?? maxBytes, maxBytes))
        let file = try await sftpClient.openFile(filePath: path, flags: [.read])
        do {
            let buffer = try await file.read(from: 0, length: length)
            try await file.close()
            return Data(buffer.readableBytesView)
        } catch {
            try? await file.close()
            throw error
        }
    }

    /// 远端命令执行（能力检测/解包等；输出上限 64KB）
    nonisolated private func performExec(_ command: String) async throws -> String {
        guard let sshClient else { throw SFTPError.connectionClosed }
        let buffer = try await sshClient.executeCommand(command, maxResponseSize: 64 * 1024)
        return String(buffer: buffer)
    }

    /// 分块上传，256KB 块，每块回报进度；远端已有同路径文件且小于本地时从末尾续传（断点续传）
    nonisolated private func performUpload(local url: URL, remotePath: String, jobId: UUID) async throws {
        guard let sftpClient else { throw SFTPError.connectionClosed }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }

        let localTotal = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? UInt64) ?? nil
        var offset: UInt64 = 0
        if let existing = try? await sftpClient.getAttributes(at: remotePath),
           let remoteSize = existing.size, remoteSize > 0,
           localTotal.map({ remoteSize < $0 }) ?? true {
            offset = remoteSize   // 续传
        }
        let file: SFTPFile
        if offset > 0 {
            file = try await sftpClient.openFile(filePath: remotePath, flags: [.write])
            try handle.seek(toOffset: offset)
        } else {
            file = try await sftpClient.openFile(filePath: remotePath, flags: [.write, .create, .truncate])
        }
        if offset > 0 { await pushProgress(jobId: jobId, bytes: offset) }

        let chunkSize: UInt64 = 256 * 1024
        do {
            while true {
                guard let chunk = try handle.read(upToCount: Int(chunkSize)), !chunk.isEmpty else { break }
                try await file.write(ByteBuffer(bytes: chunk), at: offset)
                offset += UInt64(chunk.count)
                await pushProgress(jobId: jobId, bytes: offset)
                if let localTotal, offset >= localTotal { break }
            }
            try await file.close()
        } catch {
            try? await file.close()
            throw error
        }
    }

    /// 分块下载；本地已有部分文件且小于远端时从末尾续传（断点续传）
    nonisolated private func performDownload(remotePath: String, to localURL: URL, jobId: UUID) async throws {
        guard let sftpClient else { throw SFTPError.connectionClosed }
        let attrs = try await sftpClient.getAttributes(at: remotePath)
        let total = attrs.size
        let file = try await sftpClient.openFile(filePath: remotePath, flags: [.read])

        var offset: UInt64 = 0
        if FileManager.default.fileExists(atPath: localURL.path),
           let existing = (try? FileManager.default.attributesOfItem(atPath: localURL.path)[.size] as? UInt64) ?? nil,
           let t = total, existing > 0, existing < t {
            offset = existing   // 续传
        }
        if offset == 0 {
            // 本地若存在更大的旧文件，必须截断，否则会残留旧尾部
            try? FileManager.default.removeItem(at: localURL)
            FileManager.default.createFile(atPath: localURL.path, contents: nil)
        }
        let handle: FileHandle
        if offset > 0 {
            handle = try FileHandle(forWritingTo: localURL)
            try handle.seekToEnd()
        } else {
            handle = try FileHandle(forWritingTo: localURL)
        }
        defer { try? handle.close() }
        if offset > 0 { await pushProgress(jobId: jobId, bytes: offset) }

        // 单次读取上限 32KB：OpenSSH sftp-server 默认单包上限约 32KB，
        // 更大的 read 请求会导致服务端响应无法编码（实测 NIO SSH 服务端直接挂起）
        let chunkSize: UInt32 = 32 * 1024
        do {
            while true {
                let length: UInt32 = total.map { UInt32(min(UInt64(chunkSize), $0 - offset)) } ?? chunkSize
                if length == 0 { break }
                let buffer = try await file.read(from: offset, length: length)
                let bytes = [UInt8](buffer.readableBytesView)
                guard !bytes.isEmpty else { break }
                try handle.write(contentsOf: bytes)
                offset += UInt64(bytes.count)
                await pushProgress(jobId: jobId, bytes: offset)
            }
            try await file.close()
        } catch {
            try? await file.close()
            throw error
        }
    }

    /// 同步收集本地目录树（相对路径；跳过隐藏文件）
    private static func collectTree(at root: URL) -> (dirs: [String], files: [(URL, String)]) {
        var dirs: [String] = []
        var files: [(URL, String)] = []
        guard let en = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return (dirs, files) }
        while let item = en.nextObject() {
            guard let url = item as? URL else { continue }
            let rel = url.path.replacingOccurrences(of: root.path + "/", with: "")
            let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? false
            if isDir { dirs.append(rel) } else { files.append((url, rel)) }
        }
        return (dirs, files)
    }

    nonisolated private func joinPath(_ dir: String, _ name: String) -> String {
        dir.hasSuffix("/") ? dir + name : dir + "/" + name
    }
}


// MARK: - 会话级错误（v0.13.0 智能上传）

enum SFTPSessionError: LocalizedError {
    case compressFailed
    case uploadFailed

    var errorDescription: String? {
        switch self {
        case .compressFailed: return "本地压缩失败（tar 退出码非 0）"
        case .uploadFailed: return "归档上传失败"
        }
    }
}
