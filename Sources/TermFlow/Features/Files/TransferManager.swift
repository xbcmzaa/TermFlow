import Foundation
import Combine

// MARK: - 统一传输管理器（TF-FMTS）
//
// 唯一任务权威（ADR-001）。所有传输必须经此入队；UI 只读取 `jobs` 并调用
// pause/resume/cancel/retry，不直接触碰 Worker。
//
// 关键保证：
//  - 每个任务独占自己的 `Task` 句柄（修复旧实现 operationTask 被 10 处覆盖的问题）；
//  - 取消/暂停在块边界生效（ADR-002），状态如实展示 cancelling/pausing；
//  - 写入临时文件，成功后原子替换（ADR-003），失败不破坏原目标；
//  - 恢复必须通过四项校验（ADR-004），不满足则重传而不是拼接；
//  - 进度 UI ≤12.5Hz、落库 ≤1Hz（ADR-010）。

@MainActor
final class TransferManager: ObservableObject {

    static let shared = TransferManager()

    // MARK: 对外状态

    /// UI 快照（节流发布）
    @Published private(set) var jobs: [TransferJob] = []
    /// 目标隔离：某任务在该目标上发生「操作超时」后，底层 NIO 请求可能仍在飞。
    /// 调度许可会被释放（否则整条队列陪葬），但同一目标在隔离解除前不得再写入，
    /// 否则两次写会交错覆盖——这是比「任务失败」严重得多的数据风险。
    ///
    /// D-3：隔离现在是**带身份、可持久化、可解释**的记录（见 TransferQuarantine.swift），
    /// 不再是一个匿名的 String 集合。
    @Published private(set) var quarantines: [TransferQuarantineRecord] = []
    /// 历史（终态，新→旧）
    @Published private(set) var history: [TransferJob] = []
    /// 入队前目录扫描活动（P8-D6）：瞬态、不落库；扫描中断不产生任务，无需持久化
    @Published private(set) var scans: [TransferScanActivity] = []

    /// 被隔离的目标键（保留给调度/UI 的只读查询）
    var quarantinedTargets: Set<String> {
        Set(quarantines.map(\.targetKey))
    }

    // MARK: 内部状态

    private var allJobs: [TransferJob] = []
    private var workers: [UUID: Task<Void, Never>] = [:]
    private var pauseRequests: Set<UUID> = []
    private var sessions: [UUID: SFTPSession] = [:]
    private var targetSessions: [UUID: SFTPSession] = [:]
    private var lastPublish = Date.distantPast
    private var lastPersist: [UUID: Date] = [:]
    /// 外部协议任务（RDP 剪贴板等）的取消回调：由协议引擎注册，
    /// 取消时必须由引擎真正停止传输并发出终态，不能只改 UI 状态。
    private var externalCancelHandlers: [UUID: () -> Void] = [:]

    private let scheduler: TransferScheduler
    private var repository: TransferRepository?
    private var didBootstrap = false
    /// 隔离记录持久化（D-3）：重启后仍然生效，直到用户确认解除
    private var quarantineStore: TransferQuarantineStoring
    /// 应用退出中：取消导致的落点记为 interrupted（可恢复），而不是 cancelled
    private var isShuttingDown = false

    /// 由 AppState 注入：按 configID 取（或建）文件会话；跨主机任务用同一入口
    var sessionProvider: ((UUID) async -> SFTPSession?)?

    /// 单次端点操作空闲超时（秒）。服务端无响应时任务转为 failed 而不是永久 running。
    /// 测试可调小以快速验证超时路径。
    var operationTimeout: TimeInterval = 30

    /// 历史保留上限（TF-CODE-QUALITY Phase 3）：内存终态任务与数据库历史采用**同一**规则，
    /// 超限后内存裁掉最旧终态任务并同步触发 DB trim——内存长期运行有界；
    /// 活跃（非终态）任务不参与裁剪，绝不因历史裁剪丢失。0 = 不裁剪（测试用）。
    var historyRetentionLimit: Int = 500

    init(scheduler: TransferScheduler = TransferScheduler(maxConcurrent: 3),
         quarantineStore: TransferQuarantineStoring = FileQuarantineStore()) {
        self.scheduler = scheduler
        self.quarantineStore = quarantineStore
        // 上一次运行遗留的隔离：先恢复成生效状态，等用户显式确认解除。
        // 进程重启会关闭旧连接，但「关闭」与「旧请求确定不会再落盘」之间需要证据，
        // 因此不能在这里自动清空。
        let restored = quarantineStore.load().map { record -> TransferQuarantineRecord in
            var copy = record
            copy.restoredFromPreviousRun = true
            return copy
        }
        self.quarantines = restored
    }

    // MARK: - 启动 / 退出

    /// 首次使用时初始化：**只建立内存态，绝不打开数据库**。
    /// 生产启动由 AppState 显式调用 `bootstrap(repository:)` 注入仓储；
    /// 测试/预览进程因此不会触碰真实用户数据库（历史缺陷：此处曾回落到共享库）。
    func ensureBootstrap() {
        guard !didBootstrap else { return }
        bootstrap(repository: nil)
    }

    /// 加载历史与非终态任务；上次运行未收尾的任务标记 interrupted。
    /// `repository == nil` 表示纯内存模式（无持久化），不会隐式打开任何数据库。
    func bootstrap(repository: TransferRepository?) {
        guard !didBootstrap else { return }
        didBootstrap = true
        self.repository = repository
        guard let repository else { return }   // 纯内存模式（测试/预览），不写库也不打日志
        let interrupted = repository.markUnfinishedAsInterrupted()
        allJobs = (interrupted + repository.history(limit: 200))
            .sorted { $0.createdAt > $1.createdAt }
        publish(force: true)
        refreshHistory()
        repository.trimHistory()
    }

    /// 应用退出：运行中任务落库为 interrupted（下次启动可识别）。
    /// 隔离记录**不清空**（D-3）：退出时仍在飞的请求没有任何证据表明它已经结束。
    func shutdown() {
        guard !isShuttingDown else { return }   // 可重复调用
        isShuttingDown = true
        persistQuarantines()
        for id in workers.keys {
            pauseRequests.insert(id)
            workers[id]?.cancel()
        }
        workers.removeAll()
        for index in allJobs.indices where allJobs[index].state == .running || allJobs[index].state == .cancelling {
            allJobs[index].state = .interrupted
            allJobs[index].bytesPerSecond = 0
            repository?.upsert(allJobs[index])
        }
        publish(force: true)
    }

    /// 退出后是否还能接收新任务（供 UI/测试断言）
    var acceptsNewJobs: Bool { !isShuttingDown }

    /// 应用「最大并发上传数」设置（1…8）。
    /// 修复：此前 `TransferScheduler.setMaxConcurrent` 没有任何调用点，设置页的
    /// `sftpMaxConcurrentUploads` 完全不生效，调度器恒为 3。
    @discardableResult
    func applyMaxConcurrentUploads(_ value: Int) -> Task<Void, Never> {
        let clamped = max(1, min(value, 8))
        return Task { await scheduler.setMaxConcurrent(clamped) }
    }

    /// 当前生效的并发上限（诊断/测试用）
    func currentMaxConcurrentUploads() async -> Int {
        await scheduler.currentMaxConcurrent()
    }

    // MARK: - 入队

    /// 上传本地文件/目录。
    ///
    /// D-6：目录枚举（可能上万次 stat）**不得在 MainActor 上同步执行**，因此本方法是
    /// async，并把枚举放到 detached 任务里；枚举期间可被取消（`Task.isCancelled`），
    /// 取消后不产生任何任务。
    @discardableResult
    func enqueueUpload(local url: URL,
                       to remoteDir: String,
                       remoteName: String? = nil,
                       session: SFTPSession,
                       origin: TransferOrigin = .unattributed) async -> [UUID] {
        ensureBootstrap()
        guard acceptsNewJobs else { return [] }   // 退出中：不再接收新任务
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else { return [] }
        var created: [UUID] = []
        DiagnosticLog.info(.transfer, event: "transfer_enqueue_requested",
                           message: "Upload enqueue requested",
                           correlation: session.id,
                           fields: [.publicValue("kind", "upload"),
                                    .publicValue("is_directory", isDir.boolValue ? "true" : "false")])

        if isDir.boolValue {
            // D-7：目录重命名必须作用于**实际目标根目录**，子项相对路径都基于它
            let base = join(remoteDir, remoteName ?? url.lastPathComponent)
            // P8-D6：整树枚举期间队列里没有任何任务，必须用扫描活动如实呈现进度
            let scanID = UUID()
            beginScan(TransferScanActivity(id: scanID,
                                           phaseLabel: "正在扫描目录",
                                           rootName: url.lastPathComponent,
                                           kindLabel: "上传",
                                           scannedFiles: 0,
                                           scannedDirectories: 0,
                                           discoveredBytes: 0,
                                           startedAt: Date()))
            let enumeration = await Task.detached(priority: .userInitiated) {
                TransferManager.collectTree(at: url) { progress in
                    Task { @MainActor [weak self] in
                        self?.updateScan(id: scanID) {
                            $0.scannedFiles = progress.files
                            $0.scannedDirectories = progress.directories
                            $0.discoveredBytes = progress.bytes
                        }
                    }
                }
            }.value
            endScan(id: scanID)
            guard !Task.isCancelled else { return [] }
            let tree = enumeration
            // 目录任务：只建目录（空目录也能创建），不产生文件传输
            if tree.files.isEmpty {
                var job = makeJob(kind: .upload,
                                  sourceName: url.lastPathComponent,
                                  sourcePath: url.path,
                                  targetPath: base,
                                  total: nil,
                                  session: session)
                job.isDirectory = true
                register(job, session: session)
                created.append(job.id)
                enqueueWorker(job.id)
                return created
            }
            // 子目录任务：保证空目录与嵌套结构在远端一致（文件父目录也会被 mkdir -p 兜底）
            for relative in tree.dirs {
                var dirJob = makeJob(kind: .upload,
                                     sourceName: relative,
                                     sourcePath: join(url.path, relative),
                                     targetPath: join(base, relative),
                                     total: nil,
                                     session: session)
                dirJob.isDirectory = true
                register(dirJob, session: session)
                created.append(dirJob.id)
                enqueueWorker(dirJob.id)
            }
            for (fileURL, relative) in tree.files {
                let remotePath = join(base, relative)
                var job = makeJob(kind: .upload,
                                  sourceName: fileURL.lastPathComponent,
                                  sourcePath: fileURL.path,
                                  targetPath: remotePath,
                                  total: LocalTransferHandle.size(at: fileURL),
                                  session: session)
                job.sourceName = relative
                register(job, session: session)
                created.append(job.id)
                enqueueWorker(job.id)
            }
        } else {
            let finalName = remoteName ?? url.lastPathComponent
            let remotePath = join(remoteDir, finalName)
            var job = makeJob(kind: .upload,
                              sourceName: finalName,
                              sourcePath: url.path,
                              targetPath: remotePath,
                              total: LocalTransferHandle.size(at: url),
                              session: session)
            job.sourceLabel = url.path
            job.targetLabel = "\(session.config.username)@\(session.config.host):\(remotePath)"
            register(job, session: session)
            created.append(job.id)
            enqueueWorker(job.id)
        }
        return created
    }

    /// 下载：目录递归展开为文件任务（先建本地目录结构，再逐文件入队）
    @discardableResult
    func enqueueDownload(entries: [RemoteEntry],
                         to localDir: URL,
                         session: SFTPSession,
                         origin: TransferOrigin = .unattributed) async -> [UUID] {
        ensureBootstrap()
        guard acceptsNewJobs else { return [] }
        var created: [UUID] = []
        DiagnosticLog.info(.transfer, event: "transfer_enqueue_requested",
                           message: "Download enqueue requested",
                           correlation: session.id,
                           fields: [.publicValue("kind", "download"),
                                    .count("items", entries.count)])
        for entry in entries {
            created.append(contentsOf: await expandDownload(entry, into: localDir,
                                                            session: session, origin: origin))
        }
        return created
    }

    /// 单条目下载（可指定本地落盘名；冲突策略「重命名」用）
    @discardableResult
    func enqueueDownload(entry: RemoteEntry,
                         to localDir: URL,
                         localName: String? = nil,
                         session: SFTPSession,
                         origin: TransferOrigin = .unattributed) async -> [UUID] {
        ensureBootstrap()
        return await expandDownload(entry, into: localDir, localName: localName,
                                    session: session, origin: origin)
    }

    /// 服务端可控的条目名 → 单一安全文件组件。
    ///
    /// SFTP 服务端（低信任方）可以返回 `../../Library/LaunchAgents/x.plist`
    /// 这类名字；若直接 `appendingPathComponent` 会写到下载目录之外。这里只取
    /// 最后一段并拒绝 `.` / `..`，保证永远落在用户选择的目录内。
    nonisolated static func safeLocalComponent(_ raw: String, fallback: String = "download") -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let last = (trimmed as NSString).lastPathComponent
        let cleaned = last.replacingOccurrences(of: "\u{0}", with: "")
        if cleaned.isEmpty || cleaned == "." || cleaned == ".." {
            return fallback
        }
        return cleaned
    }

    private func expandDownload(_ entry: RemoteEntry,
                                into localDir: URL,
                                localName: String? = nil,
                                session: SFTPSession,
                                origin: TransferOrigin) async -> [UUID] {
        if entry.isDirectory {
            let dirName = Self.safeLocalComponent(entry.name, fallback: "untitled-folder")
            let dirURL = localDir.appendingPathComponent(dirName, isDirectory: true)
            try? FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
            var ids: [UUID] = []
            if !Task.isCancelled,
               let children = try? await session.transferEndpointList(path: entry.absolutePath) {
                for child in children {
                    if Task.isCancelled { break }
                    ids.append(contentsOf: await expandDownload(child, into: dirURL,
                                                                session: session, origin: origin))
                }
            }
            return ids
        }
        let finalName = Self.safeLocalComponent(localName ?? entry.name)
        let target = localDir.appendingPathComponent(finalName)
        let job = makeJob(kind: .download,
                          sourceName: finalName,
                          sourcePath: entry.absolutePath,
                          targetPath: target.path,
                          total: entry.size,
                          session: session,
                          origin: origin)
        register(job, session: session)
        enqueueWorker(job.id)
        return [job.id]
    }

    /// 跨主机：远端 A → 远端 B（经本地中继，32KB 有界缓冲，不整文件入内存）。
    /// 目录会递归展开：每个文件一个任务，另加一个目录任务保证空目录也被创建。
    @discardableResult
    func enqueueRemoteToRemote(entry: RemoteEntry,
                               from source: SFTPSession,
                               to target: SFTPSession,
                               targetDir: String,
                               targetName: String? = nil,
                               origin: TransferOrigin = .unattributed) -> UUID {
        ensureBootstrap()
        DiagnosticLog.info(.transfer, event: "transfer_enqueue_requested",
                           message: "Remote-to-remote enqueue requested",
                           correlation: source.id,
                           fields: [.publicValue("kind", "remote_to_remote")])
        let finalName = targetName ?? Self.safeLocalComponent(entry.name)
        let targetPath = join(targetDir, finalName)
        var job = makeJob(kind: .remoteToRemote,
                          sourceName: finalName,
                          sourcePath: entry.absolutePath,
                          targetPath: targetPath,
                          total: entry.size,
                          session: source,
                          origin: origin)
        job.targetConnectionID = target.config.id
        job.targetLabel = "\(target.config.username)@\(target.config.host):\(targetPath)"
        job.isDirectory = entry.isDirectory
        if !acceptsNewJobs {
            // 退出中：任务如实登记为已取消，不启动 Worker（调用方不会看到它「在跑」）
            job.state = .cancelled
            job.finishedAt = Date()
            allJobs.append(job)
            publish(force: true)
            return job.id
        }
        register(job, session: source)
        targetSessions[job.id] = target
        enqueueWorker(job.id)
        return job.id
    }

    /// 跨主机批量（含目录递归）
    @discardableResult
    func enqueueRemoteToRemote(entries: [RemoteEntry],
                               from source: SFTPSession,
                               to target: SFTPSession,
                               targetDir: String,
                               targetNames: [String?]? = nil,
                               origin: TransferOrigin = .unattributed) async -> [UUID] {
        ensureBootstrap()
        var created: [UUID] = []
        for (offset, entry) in entries.enumerated() {
            let name = targetNames.flatMap { $0.count > offset ? $0[offset] : nil }
            created.append(enqueueRemoteToRemote(entry: entry,
                                                 from: source,
                                                 to: target,
                                                 targetDir: targetDir,
                                                 targetName: name,
                                                 origin: origin))
            if entry.isDirectory {
                created.append(contentsOf: await expandRelay(entry,
                                                             source: source,
                                                             target: target,
                                                             targetDir: join(targetDir,
                                                                             Self.safeLocalComponent(entry.name,
                                                                                                     fallback: "untitled-folder")),
                                                             origin: origin))
            }
        }
        return created
    }

    private func expandRelay(_ entry: RemoteEntry,
                             source: SFTPSession,
                             target: SFTPSession,
                             targetDir: String,
                             origin: TransferOrigin) async -> [UUID] {
        guard !Task.isCancelled,
              let children = try? await source.transferEndpointList(path: entry.absolutePath) else {
            return []
        }
        var ids: [UUID] = []
        for child in children {
            if Task.isCancelled { break }
            ids.append(contentsOf: await enqueueRemoteToRemote(entries: [child],
                                                               from: source,
                                                               to: target,
                                                               targetDir: targetDir,
                                                               origin: origin))
        }
        return ids
    }

    // MARK: 本地跨栏复制（P8-C4）

    /// 本地 A → 本地 B：目录后台递归展开（与上传同一模式），文件任务走 `.localCopy`。
    /// `targetNames` 为冲突策略解析后的最终名（与 sourceNames 一一对应；nil = 原名）。
    /// 调用方需先做 `LocalFileCopier.validate` 防护；此处对每项再校验一次。
    @discardableResult
    func enqueueLocalCopy(urls: [URL],
                          to destinationDirectory: URL,
                          targetNames: [String?]? = nil,
                          origin: TransferOrigin = .unattributed) async -> [UUID] {
        ensureBootstrap()
        guard acceptsNewJobs else { return [] }
        var created: [UUID] = []
        DiagnosticLog.info(.transfer, event: "transfer_enqueue_requested",
                           message: "Local copy enqueue requested",
                           fields: [.publicValue("kind", "local_copy"),
                                    .count("items", urls.count)])

        for (offset, url) in urls.enumerated() {
            let name = targetNames.flatMap { $0.count > offset ? $0[offset] : nil }
            // 双保险：即使 UI 层已校验，这里再拦一次（失败静默跳过并在任务中心如实登记）
            do {
                try LocalFileCopier.validate(source: url,
                                             destinationDirectory: destinationDirectory,
                                             targetName: name)
            } catch {
                var job = TransferJob(kind: .localCopy,
                                      sourceName: url.lastPathComponent,
                                      destination: destinationDirectory.path,
                                      totalBytes: nil)
                job.state = .failed(error.localizedDescription)
                job.finishedAt = Date()
                job.sourceLabel = url.path
                job.targetLabel = destinationDirectory.path
                job.applyOrigin(origin, fallback: .local)
                allJobs.append(job)
                publish(force: true)
                created.append(job.id)   // 防护拦截也如实登记 ID，UI/测试可追踪
                continue
            }

            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else { continue }

            let targetRoot = destinationDirectory.appendingPathComponent(name ?? url.lastPathComponent)

            if isDir.boolValue {
                let root = url
                let base = targetRoot.path
                // P8-D6：本机复制目录的整树扫描同样用活动如实呈现（数字来自真实枚举）
                let scanID = UUID()
                beginScan(TransferScanActivity(id: scanID,
                                               phaseLabel: "正在扫描目录",
                                               rootName: url.lastPathComponent,
                                               kindLabel: "本机复制",
                                               scannedFiles: 0,
                                               scannedDirectories: 0,
                                               discoveredBytes: 0,
                                               startedAt: Date()))
                let tree = await Task.detached(priority: .userInitiated) {
                    (try? LocalFileCopier.scan(source: root, targetName: nil) { progress in
                        Task { @MainActor [weak self] in
                            self?.updateScan(id: scanID) {
                                $0.scannedFiles = progress.files
                                $0.scannedDirectories = progress.directories
                                $0.discoveredBytes = progress.bytes
                            }
                        }
                    }) ?? LocalFileCopier.ScanResult()
                }.value
                endScan(id: scanID)

                if tree.files.isEmpty {
                    var dirJob = TransferJob(kind: .localCopy,
                                             sourceName: url.lastPathComponent,
                                             destination: base,
                                             totalBytes: nil)
                    dirJob.isDirectory = true
                    dirJob.sourcePath = url.path
                    dirJob.targetPath = base
                    dirJob.sourceLabel = url.path
                    dirJob.targetLabel = base
                    dirJob.state = acceptsNewJobs ? .queued : .cancelled
                    if !acceptsNewJobs { dirJob.finishedAt = Date() }
                    dirJob.applyOrigin(origin, fallback: .local)
                    allJobs.append(dirJob)
                    publish(force: true)
                    if acceptsNewJobs { enqueueWorker(dirJob.id) }
                    created.append(dirJob.id)
                    continue
                }
                // 子目录任务：保证空目录与嵌套结构一致
                for relative in tree.directories {
                    var dirJob = TransferJob(kind: .localCopy,
                                             sourceName: relative,
                                             destination: join(base, relative),
                                             totalBytes: nil)
                    dirJob.isDirectory = true
                    dirJob.sourcePath = join(url.path, relative)
                    dirJob.targetPath = join(base, relative)
                    dirJob.sourceLabel = dirJob.sourcePath ?? ""
                    dirJob.targetLabel = dirJob.targetPath ?? ""
                    dirJob.applyOrigin(origin, fallback: .local)
                    allJobs.append(dirJob)
                    publish(force: true)
                    enqueueWorker(dirJob.id)
                    created.append(dirJob.id)
                }
                for (fileURL, relative, size) in tree.files {
                    var job = makeLocalCopyJob(fileURL: fileURL,
                                               targetPath: join(base, relative),
                                               displayName: relative,
                                               total: size)
                    job.applyOrigin(origin, fallback: .local)
                    register(job, session: nil)
                    enqueueWorker(job.id)
                    created.append(job.id)
                }
            } else {
                let size = LocalTransferHandle.size(at: url)
                var job = makeLocalCopyJob(fileURL: url,
                                           targetPath: targetRoot.path,
                                           displayName: url.lastPathComponent,
                                           total: size)
                job.applyOrigin(origin, fallback: .local)
                register(job, session: nil)
                enqueueWorker(job.id)
                created.append(job.id)
            }
        }
        return created
    }

    /// 本地复制任务的公共字段；`session` 传 nil（无 SFTP 会话参与）
    private func makeLocalCopyJob(fileURL: URL, targetPath: String, displayName: String, total: UInt64?) -> TransferJob {
        var job = TransferJob(kind: .localCopy,
                              sourceName: displayName,
                              destination: targetPath,
                              totalBytes: total)
        job.sourcePath = fileURL.path
        job.targetPath = targetPath
        job.localPath = fileURL.path
        job.remotePath = nil
        job.sourceLabel = fileURL.path
        job.targetLabel = targetPath
        return job
    }

    // MARK: - 控制

    /// 测试/诊断用：运行时追加一条隔离记录（**不**标记为「上次运行遗留」，
    /// 因此仍受连接代号校验约束；只有从存储加载的记录才带遗留标记）。
    func injectQuarantine(_ record: TransferQuarantineRecord) {
        quarantines.append(record)
        persistQuarantines()
        publish(force: true)
    }

    func pause(_ id: UUID) {
        guard let index = index(of: id) else { return }
        switch allJobs[index].state {
        case .running:
            pauseRequests.insert(id)
            allJobs[index].state = .pausing
        case .queued:
            allJobs[index].state = .paused
            persist(allJobs[index])
            publish(force: true)
        default:
            break
        }
    }

    func resume(_ id: UUID) {
        guard let index = index(of: id) else { return }
        guard allJobs[index].state.isResumable || allJobs[index].state == .paused else { return }
        pauseRequests.remove(id)
        allJobs[index].state = .queued
        persist(allJobs[index])
        publish(force: true)
        enqueueWorker(id)
    }

    func cancel(_ id: UUID) {
        guard let index = index(of: id) else { return }
        switch allJobs[index].state {
        case .queued, .paused, .interrupted:
            allJobs[index].state = .cancelled
            allJobs[index].finishedAt = Date()
            externalCancelHandlers.removeValue(forKey: id)
            persist(allJobs[index])
            publish(force: true)
            refreshHistory()
        case .running, .pausing:
            // 外部协议任务：先让引擎真正停传，再收尾；否则进度会停在取消那一刻。
            if let handler = externalCancelHandlers.removeValue(forKey: id) {
                handler()
                if !allJobs[index].isTerminal {
                    allJobs[index].state = .cancelled
                    allJobs[index].bytesPerSecond = 0
                    allJobs[index].finishedAt = Date()
                    persist(allJobs[index])
                    publish(force: true)
                    refreshHistory()
                }
                return
            }
            allJobs[index].state = .cancelling
            pauseRequests.insert(id)
            workers[id]?.cancel()
            persist(allJobs[index])
            publish(force: true)
        default:
            break
        }
    }

    func retry(_ id: UUID, session: SFTPSession? = nil) {
        guard let index = index(of: id) else { return }
        let current = allJobs[index].state
        // 失败/取消 → 重试；暂停/中断 → 继续（同一入口，UI 不用区分两套 API）
        guard current.isRetryable || current.isResumable || current == .cancelled else { return }
        if let session {
            sessions[id] = session
            // D-3：传新会话**不等于**解除隔离。旧请求是否已终止需要证据，
            // 由 `releaseQuarantine(_:session:)` 校验连接代号后显式执行。
        }
        guard sessions[id] != nil || sessionProvider != nil else { return }
        allJobs[index].state = .queued
        allJobs[index].retryCount += 1
        allJobs[index].finishedAt = nil
        persist(allJobs[index])
        publish(force: true)
        enqueueWorker(id)
    }

    /// 清空终态任务（内存 + 数据库），并清掉失败任务遗留的临时文件
    func clearFinished() {
        for job in allJobs where job.isTerminal && job.tempPath != nil {
            discardTemp(of: job.id)
        }
        allJobs.removeAll { $0.isTerminal }
        repository?.clearFinished()
        publish(force: true)
        refreshHistory()
    }

    /// 清除某作用域内的终态任务（底栏「清除完成任务」按工作区处理，不影响其他工作区）
    /// - Returns: 删除条数
    @discardableResult
    func clearFinished(scope: TransferScope, workspaceID: String?) -> Int {
        let targets = allJobs.filter { $0.isTerminal && $0.matches(scope: scope, workspaceID: workspaceID) }
        guard !targets.isEmpty else { return 0 }
        let ids = Set(targets.map(\.id))
        for job in targets where job.tempPath != nil {
            discardTemp(of: job.id)
        }
        allJobs.removeAll { ids.contains($0.id) }
        for id in ids { repository?.delete(id: id) }
        publish(force: true)
        refreshHistory()
        return ids.count
    }

    /// 移除单条终态任务（底栏垃圾桶）。进行中的任务不在这里处理——必须先取消。
    /// - Returns: 是否真的移除
    @discardableResult
    func removeJob(_ id: UUID) -> Bool {
        guard let index = index(of: id), allJobs[index].isTerminal else { return false }
        if allJobs[index].tempPath != nil {
            discardTemp(of: id)
        }
        allJobs.remove(at: index)
        repository?.delete(id: id)
        publish(force: true)
        refreshHistory()
        return true
    }

    func jobs(for sessionID: UUID) -> [TransferJob] {
        allJobs.filter { $0.sessionID == sessionID }
    }

    // MARK: - 作用域（P8-G）
    //
    // 三个入口共用同一份 allJobs，只是判据不同（见 TransferScope）。
    // 这里不复制任务、不另建集合，避免出现两份状态。

    /// 排序：运行 → 排队 → 暂停/中断 → 失败 → 终态；同级按创建时间倒序
    static func displayOrder(_ a: TransferJob, _ b: TransferJob) -> Bool {
        let ra = stateRank(a.state)
        let rb = stateRank(b.state)
        if ra != rb { return ra < rb }
        if a.createdAt != b.createdAt { return a.createdAt > b.createdAt }
        return a.id.uuidString < b.id.uuidString
    }

    private static func stateRank(_ state: TransferJob.State) -> Int {
        switch state {
        case .running, .pausing, .cancelling: return 0
        case .queued: return 1
        case .paused, .interrupted: return 2
        case .failed: return 3
        case .done, .cancelled: return 4
        }
    }

    /// 某作用域下的任务（已排序）
    func jobs(scope: TransferScope, workspaceID: String?) -> [TransferJob] {
        allJobs.filter { $0.matches(scope: scope, workspaceID: workspaceID) }
            .sorted(by: Self.displayOrder)
    }

    /// 该工作区是否还有未结束任务（关窗/切换时提示用）
    func hasActiveJobs(workspaceID: String) -> Bool {
        allJobs.contains { $0.workspaceID == workspaceID && $0.isActiveOrPending }
    }

    /// 无归属的旧任务条数（UI 提示「N 条历史未分类」）
    var unattributedFinishedCount: Int {
        allJobs.filter { $0.isTerminal && $0.workspaceID == nil }.count
    }

    /// 清空历史（只删**已结束且无需再处理**的任务：完成 / 已取消）。
    ///
    /// 失败任务虽然也是终态，但仍需要用户重试或查看错误（任务书 §3：失败待处理必须
    /// 保留重试与错误查看能力），因此默认**不**被批量清理删除；只有显式传入
    /// `includingFailed: true` 才会一并删除。
    /// - Returns: 删除条数
    @discardableResult
    func clearHistory(_ query: TransferHistoryQuery = TransferHistoryQuery(),
                      includingFailed: Bool = false,
                      now: Date = Date()) -> Int {
        let targets = allJobs.filter { job in
            guard job.isTerminal, query.matches(job, now: now) else { return false }
            return includingFailed || !job.state.isFailed
        }
        guard !targets.isEmpty else { return 0 }
        let ids = Set(targets.map(\.id))
        for job in targets where job.tempPath != nil {
            discardTemp(of: job.id)
        }
        allJobs.removeAll { ids.contains($0.id) }
        for id in ids { repository?.delete(id: id) }
        publish(force: true)
        refreshHistory()
        return ids.count
    }

    /// 历史里仍待处理的失败任务条数（清理历史不会删除它们，UI 需如实说明）
    func pendingFailureCount(_ query: TransferHistoryQuery = TransferHistoryQuery(),
                             now: Date = Date()) -> Int {
        allJobs.filter { $0.state.isFailed && query.matches($0, now: now) }.count
    }

    // MARK: - 外部协议任务（P8-G）
    //
    // RDP 的文件剪贴板由协议层的文件通道自己搬字节（不经 SFTP 调度器），但它必须出现在
    // **同一个**传输中心里。这里只开「登记 / 更新进度 / 收尾」三个入口：
    // 不新建队列、不接管它的传输节奏，状态与进度全部由协议引擎的真实回调驱动。
    // 未实现的协议能力（例如远程→本机粘贴时没有进度回调）不会伪造任务。

    /// 登记一条外部协议任务（调用方负责填好 kind / 归属 / 标签）
    @discardableResult
    func registerExternalJob(_ job: TransferJob) -> UUID {
        allJobs.append(job)
        repository?.upsert(job)
        publish(force: true)
        return job.id
    }

    /// 进度更新（外部引擎驱动；写库按 1Hz 节流，与 SFTP 任务同一策略）
    func updateExternalProgress(id: UUID, transferred: UInt64, total: UInt64?) {
        guard let index = index(of: id) else { return }
        allJobs[index].transferredBytes = transferred
        if let total { allJobs[index].totalBytes = total }
        let now = Date()
        if now.timeIntervalSince(lastPersist[id] ?? .distantPast) >= 1 {
            lastPersist[id] = now
            repository?.updateProgress(id: id, transferred: transferred, total: total)
        }
        publish()
    }

    /// 排队 → 传输中（第一块真实数据到达时才调用，不让"已复制"冒充进度）
    func startExternalJob(id: UUID) {
        guard let index = index(of: id), allJobs[index].state == .queued else { return }
        allJobs[index].state = .running
        allJobs[index].startedAt = Date()
        persist(allJobs[index])
        publish(force: true)
    }

    /// 登记外部协议任务的取消回调（RDP 剪贴板等）。
    func setExternalCancelHandler(for id: UUID, _ handler: @escaping () -> Void) {
        externalCancelHandlers[id] = handler
    }

    func clearExternalCancelHandler(for id: UUID) {
        externalCancelHandlers.removeValue(forKey: id)
    }

    /// 收尾（完成 / 失败 / 中断）。失败原因放在 `state` 里，不额外加字段。
    func finishExternalJob(id: UUID, state: TransferJob.State) {
        guard let index = index(of: id) else { return }
        guard !allJobs[index].isTerminal else { return }
        externalCancelHandlers.removeValue(forKey: id)
        allJobs[index].state = state
        allJobs[index].bytesPerSecond = 0
        allJobs[index].finishedAt = Date()
        persist(allJobs[index])
        publish(force: true)
        refreshHistory()
    }

    /// 该配置是否还有未结束的任务（D-5：关窗时据此决定会话能否释放）
    func hasActiveJobs(sessionID: UUID) -> Bool {
        allJobs.contains { $0.sessionID == sessionID && !$0.isTerminal }
    }

    func job(_ id: UUID) -> TransferJob? {
        allJobs.first { $0.id == id }
    }

    /// 目标是否处于隔离（UI 可据此提示恢复入口）
    func isQuarantined(targetKey: String) -> Bool {
        quarantines.contains { $0.targetKey == targetKey }
    }

    func quarantineRecord(for targetKey: String) -> TransferQuarantineRecord? {
        quarantines.first { $0.targetKey == targetKey }
    }

    /// 解除某条隔离。
    ///
    /// 解除条件（缺一不可）：
    ///  1. 能拿到**同一配置**的会话；
    ///  2. 该会话已建立过新连接（`connectionGeneration` 前进）—— 旧通道因此确定被关闭；
    ///  3. 会话当前处于 connected（新连接可用）。
    ///
    /// 只重连不确认、只等时间过去、重启后无条件清空，都不算证据。
    /// - Returns: 成功返回 nil；失败返回面向用户的拒绝理由。
    @discardableResult
    func releaseQuarantine(_ id: UUID, session: SFTPSession?) -> String? {
        guard let index = quarantines.firstIndex(where: { $0.id == id }) else {
            return "隔离记录不存在"
        }
        let record = quarantines[index]
        guard let session else {
            return "无法解除：找不到该目标的会话。请先重新连接 \(record.serverLabel)，同一个文件不能被两条通道同时写。"
        }
        guard session.config.id == record.sessionConfigID else {
            return "无法解除：当前会话不是触发隔离的那台服务器（\(record.serverLabel)）。"
        }
        guard session.phase == .connected else {
            return "无法解除：会话当前未连接（\(session.phase)）。请等待连接建立后重试。"
        }
        guard session.connectionGeneration > record.connectionGeneration || record.restoredFromPreviousRun else {
            return "无法解除：这仍是触发超时的那条连接（代号 \(session.connectionGeneration)）。"
                + "旧请求可能仍在写入，请断开并重新连接后再解除。"
        }
        quarantines.remove(at: index)
        persistQuarantines()
        publish(force: true)
        return nil
    }

    /// 目标键：远端目标必须带服务器身份，否则「不同服务器上的同名路径」会互相误隔离（D-3）。
    /// 本地下载目标本身就是本地路径，不需要服务器前缀。
    private func targetKey(for job: TransferJob, session: SFTPSession?) -> String {
        let path = job.targetPath ?? job.destination
        guard job.kind != .download, let config = session?.config else { return path }
        return "\(config.username)@\(config.host):\(config.port):\(path)"
    }

    /// 记录一条隔离（幂等：同一目标只保留最新一条）
    private func quarantine(targetKey: String,
                            job: TransferJob,
                            session: SFTPSession?,
                            reason: String) {
        let record = TransferQuarantineRecord(
            id: UUID(),
            targetKey: targetKey,
            host: session?.config.host ?? "",
            port: session?.config.port ?? 0,
            username: session?.config.username ?? "",
            path: job.targetPath ?? job.destination,
            jobID: job.id,
            jobLabel: "\(job.sourceName) → \(job.targetLabel.isEmpty ? (job.targetPath ?? "") : job.targetLabel)",
            reason: reason,
            createdAt: Date(),
            sessionConfigID: session?.config.id,
            connectionGeneration: session?.connectionGeneration ?? 0,
            restoredFromPreviousRun: false
        )
        quarantines.removeAll { $0.targetKey == targetKey }
        quarantines.append(record)
        persistQuarantines()
        publish(force: true)
    }

    private func persistQuarantines() {
        quarantineStore.save(quarantines)
    }

    /// 测试/诊断用：替换隔离存储（生产只在 init 注入，避免测试污染用户目录）
    func injectQuarantineStore(_ store: TransferQuarantineStoring) {
        quarantineStore = store
        quarantines = store.load()
    }

    /// 等待任务进入终态（拖出到 Finder 用：需要拿到「下载已完成」的那一刻）
    /// 轮询而非回调：任务终态迁移点很分散（完成/失败/取消/暂停），
    /// 单一轮询入口比在每个迁移点派发通知更不容易漏。
    func waitForTerminal(_ id: UUID,
                         timeout: TimeInterval,
                         poll: Duration = .milliseconds(50)) async -> TransferJob.State? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let job = job(id), job.isTerminal {
                return job.state
            }
            if job(id) == nil { return nil }
            try? await Task.sleep(for: poll)
        }
        return job(id)?.state
    }

    /// 调度器视角（诊断 / 测试）
    func schedulerSnapshot() async -> (active: Int, waiting: Int) {
        (await scheduler.activeCount(), await scheduler.waitingCount())
    }

    /// 仅供预览 / 快照渲染：注入一组只读任务展示状态，不启动任何 Worker
    func previewJobs(_ jobs: [TransferJob]) {
        ensureBootstrap()
        allJobs = jobs
        publish(force: true)
    }

    /// 仅供预览 / 快照渲染：注入一条扫描活动展示状态（不触发任何真实枚举）
    func injectScanForPreview(_ activity: TransferScanActivity) {
        ensureBootstrap()
        guard !scans.contains(where: { $0.id == activity.id }) else { return }
        scans.append(activity)
    }

    /// 仅供预览 / 快照渲染：清空扫描活动展示
    func clearScansForPreview() {
        scans.removeAll()
    }

    // MARK: - 文件夹智能上传（tar.gz 中转，单一逻辑任务）
    //
    // 背景：这条路径原来走 `SFTPSession.uploadCompressed`，任务只写进会话的 `transfers`
    // 镜像、不进 TransferManager，于是在传输中心与主页摘要里完全看不见。
    // 现在统一成**一个** TransferJob，内部用 `stage` 表示扫描/压缩/上传/解压/校验/清理。
    //
    // 为什么保留 tar.gz：远端文件数多时逐文件建目录+建句柄的开销远大于压缩成本
    // （见验收报告的性能对比），删掉它会让「很多小文件」明显变慢。因此不删优化，
    // 而是把优化搬进统一任务模型。
    //
    // 进度口径：只有「上传归档」有真实字节进度；扫描/压缩/解压/校验没有逐字节回调，
    // 只展示阶段与真实计数，不编百分比。

    @discardableResult
    func enqueueSmartFolderUpload(local url: URL,
                                  to remoteDir: String,
                                  session: SFTPSession,
                                  origin: TransferOrigin = .unattributed) async -> [UUID] {
        ensureBootstrap()
        guard acceptsNewJobs else { return [] }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else { return [] }
        guard isDir.boolValue else {
            return await enqueueUpload(local: url, to: remoteDir, session: session, origin: origin)
        }

        // 择优：远端没有 tar/gzip、或文件数太少时，直接走统一的逐文件入队。
        // 调度器本身就是并发的（同目标串行、跨目标并行），不需要再留一条私有并发实现。
        let stats = await Task.detached(priority: .userInitiated) {
            SFTPUploadPlanner.statistics(for: url)
        }.value
        let caps = await session.ensureRemoteCapabilities()
        guard SFTPUploadPlanner.decide(stats: stats, hasTarGzip: caps) == .compress else {
            return await enqueueUpload(local: url, to: remoteDir, session: session, origin: origin)
        }

        let targetDir = join(remoteDir, url.lastPathComponent)
        var job = makeJob(kind: .upload,
                          sourceName: url.lastPathComponent,
                          sourcePath: url.path,
                          targetPath: targetDir,
                          total: nil,          // 归档大小要压缩之后才知道
                          session: session,
                          origin: origin)
        job.stage = .scanning
        job.stageNote = "已发现 \(stats.fileCount) 个文件"
        register(job, session: session)
        enqueueWorker(job.id)
        return [job.id]
    }

    /// 扫描本地目录：**含隐藏项**，与 `tar -czf <name>` 的实际打包口径一致，
    /// 这样后面的「解压条目数 == 扫描条目数」校验才有意义。
    nonisolated static func folderExpectation(
        at root: URL,
        onProgress: (@Sendable (TransferScanProgress) -> Void)? = nil
    ) -> (files: Int, dirs: Int, bytes: UInt64) {
        var files = 0
        var dirs = 0
        var bytes: UInt64 = 0
        var since = 0
        guard let en = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey]
        ) else { return (0, 0, 0) }
        while let item = en.nextObject() {
            if Task.isCancelled { break }
            guard let url = item as? URL else { continue }
            let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
            if values?.isDirectory == true {
                dirs += 1
            } else {
                files += 1
                bytes += UInt64(values?.fileSize ?? 0)
            }
            since += 1
            if since >= TransferScanTuning.reportInterval {
                since = 0
                onProgress?(TransferScanProgress(files: files, directories: dirs, bytes: bytes))
            }
        }
        onProgress?(TransferScanProgress(files: files, directories: dirs, bytes: bytes))
        return (files, dirs, bytes)
    }

    /// 归档上传：打包 → 上传（真实字节） → 远端解压到暂存 → 校验 → 合并 → 清理
    private func performStagedFolderUpload(_ id: UUID,
                                           job: TransferJob,
                                           session: SFTPSession) async throws {
        guard let folderPath = job.sourcePath, let targetPath = job.targetPath else {
            throw TransferError.invalidPaths
        }
        let folder = URL(fileURLWithPath: folderPath)
        let name = folder.lastPathComponent
        let parentDir = folder.deletingLastPathComponent()
        let token = id.uuidString.prefix(8)
        let archive = FileManager.default.temporaryDirectory
            .appendingPathComponent("tf-smart-\(token).tar.gz")
        try? FileManager.default.removeItem(at: archive)
        defer { try? FileManager.default.removeItem(at: archive) }

        // 远端临时产物都带任务 id：并发/重试/取消不会撞名，也不会互相踩
        let remoteDir = parent(of: targetPath)
        let remoteArchive = join(remoteDir, "tf-smart-\(token).tar.gz")
        let stagingRoot = join(remoteDir, ".tf-stage-\(token)")

        // 1) 扫描（真实枚举）
        setStage(id, .scanning, note: nil)
        let expectation = await Task.detached(priority: .userInitiated) {
            TransferManager.folderExpectation(at: folder) { progress in
                Task { @MainActor [weak self] in
                    self?.setStageNote(id, "已扫描 \(progress.files) 个文件 · \(progress.directories) 个目录 · \(MonitorFormatting.bytesText(progress.bytes))")
                }
            }
        }.value
        try Task.checkCancellation()

        // 2) 本地打包（可被取消打断：取消时直接 terminate tar）
        setStage(id, .packing,
                 note: "共 \(expectation.files) 个文件 · \(expectation.dirs) 个目录 · \(MonitorFormatting.bytesText(expectation.bytes))")
        try await pack(folder: folder, parent: parentDir, into: archive)
        try Task.checkCancellation()
        let archiveSize = (try? FileManager.default.attributesOfItem(atPath: archive.path)[.size] as? UInt64)
            .flatMap { $0 } ?? 0
        guard archiveSize > 0 else {
            throw TransferError.unsupportedOperation("压缩包为空或不可读，已停止上传（目标未做任何修改）")
        }
        transition(id) { $0.totalBytes = archiveSize; $0.transferredBytes = 0 }

        // 3) 上传归档：唯一有真实字节进度的阶段
        setStage(id, .uploading, note: "归档 \(MonitorFormatting.bytesText(archiveSize))（压缩后）")
        try await makeRemoteDir(session, path: remoteDir)
        transition(id) { $0.tempPath = remoteArchive }
        let channel = try await TransferChannelFactory.upload(local: archive,
                                                              session: session,
                                                              remoteTempPath: remoteArchive,
                                                              offset: 0,
                                                              timeout: operationTimeout)
        try await pump(id: id, channel: channel, startOffset: 0, chunk: 256 * 1024)
        try Task.checkCancellation()
        if let actual = try? await session.transferEndpointSize(path: remoteArchive),
           actual != archiveSize {
            await session.transferEndpointRemove(path: remoteArchive)
            throw TransferError.sizeMismatch(expected: archiveSize, actual: actual)
        }

        do {
            // 4) 解压到暂存目录：完成前不碰目标目录（绝不「先删原目录再替换」）
            setStage(id, .extracting, note: "解压到暂存目录，完成前不修改目标")
            try await session.runShell(
                Self.shellPrelude
                + "rm -rf \(Self.quote(stagingRoot)) && mkdir -p \(Self.quote(stagingRoot))"
                + " && tar -xzf \(Self.quote(remoteArchive)) -C \(Self.quote(stagingRoot))"
            )
            try Task.checkCancellation()

            // 5) 校验：条目数必须与扫描结果一致，否则不算成功
            let extracted = join(stagingRoot, name)
            setStage(id, .verifying, note: "核对 \(expectation.files) 个文件 · \(expectation.dirs) 个目录")
            let fileCount = try await Self.countEntries(at: extracted, directory: false, session: session)
            let dirCount = try await Self.countEntries(at: extracted, directory: true, session: session)
            guard fileCount == expectation.files, dirCount == expectation.dirs else {
                throw TransferError.unsupportedOperation(
                    "解压结果与本地不一致（文件 \(fileCount)/\(expectation.files)，目录 \(dirCount)/\(expectation.dirs)）；"
                    + "暂存目录已保留供排查：\(stagingRoot)"
                )
            }

            // 6) 合并到目标并清理：目标已存在时 `cp -a` 覆盖合并，不删除目标里其它文件
            setStage(id, .cleaning, note: "合并到目标并清理临时文件")
            try await session.runShell(Self.mergeScript(staging: extracted,
                                                        target: targetPath,
                                                        stagingRoot: stagingRoot,
                                                        archive: remoteArchive))
        } catch {
            // 失败/取消：远端临时产物必须清干净，不能留下半个目录
            // （解压阶段本身无法中断远端 tar，会在其结束后才走到这里——见报告已知限制）
            try? await session.runShell(
                Self.shellPrelude + "rm -rf \(Self.quote(stagingRoot)) \(Self.quote(remoteArchive))"
            )
            throw error
        }
        transition(id) { $0.tempPath = nil; $0.resumeOffset = 0 }
    }

    private func setStage(_ id: UUID, _ stage: TransferJob.Stage?, note: String? = nil) {
        transition(id) { $0.stage = stage; $0.stageNote = note }
        publish(force: true)
    }

    private func setStageNote(_ id: UUID, _ note: String) {
        guard let current = job(id), current.stageNote != note else { return }
        transition(id) { $0.stageNote = note }
        publish(force: true)
    }

    private static func countEntries(at path: String,
                                     directory: Bool,
                                     session: SFTPSession) async throws -> Int {
        // `! -type d` 把符号链接也算作条目：tar 打包链接时不跟随，解压后仍是条目
        let predicate = directory ? "-type d" : "! -type d"
        let out = try await session.runShell(
            shellPrelude + "find \(quote(path)) \(predicate) | wc -l"
        )
        let value = Int(out.trimmingCharacters(in: .whitespacesAndNewlines)) ?? -1
        // `find` 会把根目录自身算进 -type d，扣掉它
        return directory ? max(value - 1, 0) : max(value, 0)
    }

    private static func mergeScript(staging: String,
                                    target: String,
                                    stagingRoot: String,
                                    archive: String) -> String {
        """
        set -e
        \(shellPrelude)\
        if [ -d \(quote(target)) ]; then
          cp -a \(quote(staging))/. \(quote(target))/
        else
          mkdir -p \(quote((target as NSString).deletingLastPathComponent))
          mv \(quote(staging)) \(quote(target))
        fi
        rm -rf \(quote(stagingRoot)) \(quote(archive))
        """
    }

    /// 远端脚本统一前置：把标准系统目录放在 PATH 最前面。
    ///
    /// 理由：这条链路要调用 tar/find/cp/mv/rm，如果调用方 PATH 被改过（或被包装器
    /// 劫持），远程解包会用错二进制、甚至被拒绝执行。把系统目录前置、原有 PATH 后置，
    /// 既保证拿到系统工具，也不破坏自定义环境。
    private static var shellPrelude: String {
        "export PATH=/usr/bin:/bin:/usr/sbin:/sbin:\"$PATH\"\n"
    }

    /// 单引号包裹（POSIX shell）：路径里的 `'` 用 `'\''` 断开再拼
    private static func isDirectory(_ path: String) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
    }

    private static func quote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// 本地打包 tar.gz（后台线程；取消时直接 terminate）
    private func pack(folder: URL, parent: URL, into archive: URL) async throws {
        let box = ProcessBox()
        try await withTaskCancellationHandler {
            try await Task.detached(priority: .userInitiated) {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
                process.arguments = ["-czf", archive.path, "-C", parent.path, folder.lastPathComponent]
                let stderr = Pipe()
                process.standardError = stderr
                process.standardOutput = Pipe()
                if box.wasCancelled { throw CancellationError() }
                box.attach(process)
                try process.run()
                process.waitUntilExit()
                box.detach()
                if box.wasCancelled { throw CancellationError() }
                if process.terminationStatus != 0 {
                    let data = (try? stderr.fileHandleForReading.readToEnd()) ?? Data()
                    let text = String(data: data, encoding: .utf8)?
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    throw TransferError.unsupportedOperation(
                        "本地压缩失败（tar 退出码 \(process.terminationStatus)）：\(text ?? "无输出")"
                    )
                }
            }.value
        } onCancel: {
            box.terminate()
        }
    }

    // MARK: - Worker 生命周期

    private func enqueueWorker(_ id: UUID) {
        guard workers[id] == nil else { return }
        let task = Task { [weak self] in
            guard let self else { return }
            await self.execute(id)
        }
        workers[id] = task
    }

    private func execute(_ id: UUID) async {
        defer {
            workers[id] = nil
            pauseRequests.remove(id)
            // 自愈：pause→resume 可能在上一轮 worker 收尾前发生，
            // 此时 enqueueWorker 会被 `workers[id] == nil` 守卫挡掉，任务会卡在 queued。
            if !isShuttingDown, let job = job(id), job.state == .queued { enqueueWorker(id) }
        }
        guard let snapshot = job(id) else { return }
        // 排队期间已被取消：直接收工，不占用同目标的调度许可
        if snapshot.state == .cancelled { return }

        let targetSession = targetSessions[id] ?? sessions[id]
        let targetKey = targetKey(for: snapshot, session: targetSession)
        // 兜底再按「纯路径」查一次：会话对象缺失时（重启后由 provider 重建）键可能退化，
        // 宁可多拦一次，也不能漏拦一次 —— 漏拦意味着并发写同一文件。
        if let record = quarantineRecord(for: targetKey)
            ?? quarantineRecord(for: snapshot.targetPath ?? snapshot.destination) {
            transition(id) {
                $0.state = .failed("该目标上次写入超时，底层请求可能仍未结束，已阻止并发写入以保护文件完整性。原因：\(record.reason)。请在传输中心确认旧连接已断开并重连后再解除隔离。")
                $0.bytesPerSecond = 0
                $0.finishedAt = Date()
            }
            refreshHistory()
            return
        }
        guard await scheduler.acquire(jobID: id, targetKey: targetKey) else {
            transition(id) { $0.state = .cancelled; $0.finishedAt = Date() }
            return
        }
        // 许可必须在本轮真正收尾后再释放：用非结构化 Task 释放会与「立即重试」
        // 的新一轮 acquire 竞争，可能把新一轮的许可误删掉，导致同目标并发写。
        await runScheduled(id)
        await scheduler.release(jobID: id)
    }

    private func runScheduled(_ id: UUID) async {
        // 入队后、放行前可能已被取消/暂停。
        // 注意：`queued` 阶段的取消只改状态、不会 cancel worker（worker 尚未挂起读块），
        // 因此必须显式检查任务是否已被取消，否则已取消的任务会照常跑完并写成 done。
        if Task.isCancelled || pauseRequests.contains(id) || job(id)?.state == .cancelled {
            if job(id)?.state == .cancelled {
                discardTemp(of: id)
            } else if pauseRequests.contains(id) {
                parkForResume(id)
            } else {
                transition(id) { $0.state = .cancelled; $0.finishedAt = Date() }
            }
            return
        }

        transition(id) {
            $0.state = .running
            $0.startedAt = $0.startedAt ?? Date()
            $0.bytesPerSecond = 0
        }

        do {
            try await performTransfer(id)
            transition(id) {
                $0.state = .done
                $0.transferredBytes = $0.totalBytes ?? $0.transferredBytes
                $0.bytesPerSecond = 0
                $0.finishedAt = Date()
            }
            refreshHistory()
        } catch is CancellationError {
            // 暂停与取消都通过 CancellationError 离开块循环，必须按「意图」区分，
            // 否则暂停会被误记成已取消（历史缺陷）。
            let intent = job(id)?.state
            if isShuttingDown {
                transition(id) { $0.state = .interrupted; $0.bytesPerSecond = 0 }
            } else if intent == .cancelling {
                transition(id) { $0.state = .cancelled; $0.bytesPerSecond = 0; $0.finishedAt = Date() }
                discardTemp(of: id)
                refreshHistory()
            } else if pauseRequests.contains(id) || intent == .pausing {
                parkForResume(id)
            } else {
                transition(id) { $0.state = .cancelled; $0.bytesPerSecond = 0; $0.finishedAt = Date() }
                discardTemp(of: id)
                refreshHistory()
            }
        } catch {
            NSLog("TermFlow transfer \(id) 失败: \(String(reflecting: error))")
            if case TransferError.timeout = error {
                // 超时 ≠ 底层已停：把目标隔离起来，直到用户拿到「旧连接已关闭」的证据后显式解除
                if let currentJob = job(id) {
                    let session = sessions[id] ?? targetSessions[id]
                    let key = targetKey(for: currentJob, session: session)
                    quarantine(targetKey: key,
                               job: currentJob,
                               session: session,
                               reason: "写操作在 \(Int(operationTimeout)) 秒内无响应，底层请求可能仍在执行")
                    NSLog("TermFlow: 目标已隔离 %@", key)
                }
            }
            if pauseRequests.contains(id) {
                parkForResume(id)
            } else {
                transition(id) {
                    $0.state = .failed(error.localizedDescription)
                    $0.bytesPerSecond = 0
                    $0.finishedAt = Date()
                }
                refreshHistory()
            }
        }
    }

    /// 暂停（或异常中断）落点：保留临时文件与已传字节，记录可续传位置。
    /// 恢复时必须再次通过 `validatedResumeOffset` 的四项校验，否则从头重传。
    private func parkForResume(_ id: UUID) {
        transition(id) {
            $0.state = pauseRequests.contains(id) || $0.state == .pausing ? .paused : .interrupted
            $0.bytesPerSecond = 0
            $0.resumeOffset = $0.transferredBytes
        }
    }

    /// 取消 / 失败终态：删除未完成的临时文件（真实取消语义，不残留垃圾）
    private func discardTemp(of id: UUID) {
        guard let job = job(id) else { return }
        guard let temp = job.tempPath else {
            transition(id) { $0.resumeOffset = 0 }
            return
        }
        switch job.kind {
        case .upload, .remoteToRemote:
            let session = job.kind == .upload ? sessions[id] : (targetSessions[id] ?? sessions[id])
            if let session {
                Task { await session.transferEndpointRemove(path: temp) }
            }
        case .download, .localCopy:
            try? FileManager.default.removeItem(at: URL(fileURLWithPath: temp))
        }
        transition(id) { $0.tempPath = nil; $0.resumeOffset = 0 }
    }

    // MARK: - 传输执行

    private func performTransfer(_ id: UUID) async throws {
        guard let job = job(id) else { return }

        // 本地复制不依赖任何 SFTP 会话，先行分流（resolveSourceSession 对它必然失败）
        if job.kind == .localCopy {
            try await performLocalCopy(id, job: job)
            return
        }

        guard let sourceSession = await resolveSourceSession(job) else {
            throw TransferError.sessionUnavailable
        }

        // 目录任务：只负责创建目标目录（文件子任务在入队时已展开）
        if job.isDirectory {
            switch job.kind {
            case .upload:
                if let path = job.targetPath {
                    try await makeRemoteDir(sourceSession, path: path)
                }
            case .download:
                if let path = job.targetPath {
                    try FileManager.default.createDirectory(
                        at: URL(fileURLWithPath: path), withIntermediateDirectories: true)
                }
            case .remoteToRemote:
                if let path = job.targetPath, let targetSession = targetSessions[id] {
                    try await makeRemoteDir(targetSession, path: path)
                }
            case .localCopy:
                if let path = job.targetPath {
                    try FileManager.default.createDirectory(
                        at: URL(fileURLWithPath: path), withIntermediateDirectories: true)
                }
            }
            return
        }

        let chunk: UInt32 = TransferTuning.readChunk
        let tempSuffix = ".termflow-part-\(id.uuidString.prefix(8))"

        switch job.kind {
        case .upload:
            // 源是目录 → 文件夹智能上传（一个任务，内部多阶段）。
            // 这样重启后重试也能识别（判据来自真实文件系统，不依赖内存标记）。
            if let sourcePath = job.sourcePath, Self.isDirectory(sourcePath) {
                try await performStagedFolderUpload(id, job: job, session: sourceSession)
                return
            }
            guard let localPath = job.sourcePath ?? job.localPath,
                  let targetPath = job.targetPath ?? job.remotePath else {
                throw TransferError.invalidPaths
            }
            try await makeRemoteDir(sourceSession, path: parent(of: targetPath))
            let remoteTemp = targetPath + tempSuffix
            await recordSourceIdentity(id, job: job, session: sourceSession)
            let offset = try await validatedResumeOffset(job)
            let channel = try await TransferChannelFactory.upload(
                local: URL(fileURLWithPath: localPath),
                session: sourceSession,
                remoteTempPath: remoteTemp,
                offset: offset,
                timeout: operationTimeout
            )
            transition(id) { $0.tempPath = remoteTemp; $0.resumeOffset = offset }
            try await pump(id: id, channel: channel, startOffset: offset, chunk: chunk)
            try await finalizeRemote(session: sourceSession,
                                     temp: remoteTemp,
                                     target: targetPath,
                                     jobID: id,
                                     expectedSize: channel.totalBytes)

        case .download:
            guard let remotePath = job.sourcePath ?? job.remotePath,
                  let localPath = job.targetPath ?? job.localPath else {
                throw TransferError.invalidPaths
            }
            try FileManager.default.createDirectory(
                at: URL(fileURLWithPath: parent(of: localPath)),
                withIntermediateDirectories: true
            )
            let localTemp = URL(fileURLWithPath: localPath + tempSuffix)
            await recordSourceIdentity(id, job: job, session: sourceSession)
            let offset = try await validatedResumeOffset(job)
            let channel = try await TransferChannelFactory.download(
                session: sourceSession,
                remotePath: remotePath,
                localTemp: localTemp,
                offset: offset,
                timeout: operationTimeout
            )
            transition(id) { $0.tempPath = localTemp.path; $0.resumeOffset = offset }
            try await pump(id: id, channel: channel, startOffset: offset, chunk: chunk)
            try finalizeLocal(temp: localTemp, target: URL(fileURLWithPath: localPath), jobID: id)

        case .remoteToRemote:
            guard let remotePath = job.sourcePath,
                  let targetPath = job.targetPath,
                  let targetSession = await resolveTargetSession(job) else {
                throw TransferError.invalidPaths
            }
            try await makeRemoteDir(targetSession, path: parent(of: targetPath))
            let remoteTemp = targetPath + tempSuffix
            await recordSourceIdentity(id, job: job, session: sourceSession)
            let offset = try await validatedResumeOffset(job)
            let channel = try await TransferChannelFactory.relay(
                source: sourceSession,
                sourcePath: remotePath,
                target: targetSession,
                targetTempPath: remoteTemp,
                offset: offset,
                timeout: operationTimeout
            )
            transition(id) { $0.tempPath = remoteTemp; $0.resumeOffset = offset }
            try await pump(id: id, channel: channel, startOffset: offset, chunk: chunk)
            try await finalizeRemote(session: targetSession,
                                     temp: remoteTemp,
                                     target: targetPath,
                                     jobID: id,
                                     expectedSize: channel.totalBytes)

        case .localCopy:
            throw TransferError.invalidPaths   // 已在 performLocalCopy 分流，防御性兜底
        }
    }

    // MARK: 本地跨栏复制（P8-C4）

    /// 本地复制的执行：目录壳建目录；文件走「流式复制到唯一临时名 → finalizeLocal
    /// 原子提交」。不支持断点续传（源在本地，恢复从头复制成本可忽略，
    /// 也避免本地同卷偏移拼接的复杂性）；取消/暂停清理临时文件，目标文件不受影响。
    ///
    /// `nonisolated`：整个块循环在 worker Task 的全局执行器上运行（阻塞的是后台
    /// 线程而非主线程）；每块之间跨 actor 检查暂停并上报进度，`Task.isCancelled`
    /// 在同一 worker Task 上原生有效。
    nonisolated private func performLocalCopy(_ id: UUID, job: TransferJob) async throws {
        if job.isDirectory {
            if let path = job.targetPath {
                try FileManager.default.createDirectory(
                    at: URL(fileURLWithPath: path), withIntermediateDirectories: true)
            }
            return
        }

        guard let sourcePath = job.sourcePath,
              let targetPath = job.targetPath else {
            throw TransferError.invalidPaths
        }
        let source = URL(fileURLWithPath: sourcePath)
        let target = URL(fileURLWithPath: targetPath)
        let temp = target.deletingLastPathComponent()
            .appendingPathComponent(".\(target.lastPathComponent).termflow-copy-\(id.uuidString.prefix(8))")

        let tempPathForState = temp.path
        await MainActor.run { [weak self] in
            self?.transition(id) { $0.tempPath = tempPathForState }
        }

        // 与上传路径的 mkdir -p 兜底一致：目录任务与文件任务并发调度，
        // 文件落点目录必须自建（不能假设目录壳任务先跑完）
        try FileManager.default.createDirectory(
            at: target.deletingLastPathComponent(), withIntermediateDirectories: true)

        let input = try LocalFileCopier.openReader(source)
        let output = try LocalFileCopier.createTemp(at: temp)
        defer {
            try? input.close()
            try? output.close()
        }

        var copied: UInt64 = 0
        while true {
            try Task.checkCancellation()
            if await pauseRequests.contains(id) { throw CancellationError() }

            let chunk = try input.read(upToCount: 1 << 20) ?? Data()
            if chunk.isEmpty { break }

            try output.write(contentsOf: chunk)
            copied += UInt64(chunk.count)
            await reportProgress(id: id, transferred: copied, total: job.totalBytes)
        }

        if await pauseRequests.contains(id) || Task.isCancelled {
            throw CancellationError()
        }
        // 大小一致性校验（finalizeLocal 内还有 tempSize 对照的第二道）
        if let sourceSize = LocalFileCopier.sourceSize(of: source), sourceSize != copied {
            throw TransferError.sizeMismatch(expected: sourceSize, actual: copied)
        }
        try await finalizeLocal(temp: temp, target: target, jobID: id)
    }

    /// 统一分块循环：读 → 写 → 进度；每块前后响应取消/暂停
    private func pump(id: UUID,
                      channel: TransferChannel,
                      startOffset: UInt64,
                      chunk: UInt32) async throws {
        var offset = startOffset
        let total = channel.totalBytes
        transition(id) { $0.transferredBytes = offset }

        do {
            while true {
                try Task.checkCancellation()
                if pauseRequests.contains(id) { throw CancellationError() }

                // 已达已知大小（含 0 字节文件）就收尾：offset 到 EOF 后再发一次 READ，
                // 部分服务端会直接断连（表现为 connectionClosed），空文件必踩。
                if let total, offset >= total { break }

                let data = try await channel.readChunk(offset, chunk)
                if data.isEmpty { break }

                try Task.checkCancellation()
                if pauseRequests.contains(id) { throw CancellationError() }

                try await channel.writeChunk(offset, data)
                offset += UInt64(data.count)
                reportProgress(id: id, transferred: offset, total: total)

                if let total, offset >= total { break }
            }
            await channel.closeRead()
            await channel.closeWrite()
        } catch {
            await channel.closeRead()
            await channel.closeWrite()
            throw error
        }
    }

    // MARK: - 收尾（原子替换 / 恢复校验）

    /// 远端建目录（带空闲超时）：服务端挂起时不让任务永久 running
    private func makeRemoteDir(_ session: SFTPSession, path: String) async throws {
        let box = RemoteSessionBox(session)
        let timeout = operationTimeout
        try await TransferTimeout.run(seconds: timeout) {
            try await box.session.transferEndpointMkdir(path: path)
        }
    }

    private func finalizeRemote(session: SFTPSession,
                                temp: String,
                                target: String,
                                jobID: UUID,
                                expectedSize: UInt64?) async throws {
        if let expectedSize,
           let actual = try? await session.transferEndpointSize(path: temp),
           actual != expectedSize {
            await session.transferEndpointRemove(path: temp)
            throw TransferError.sizeMismatch(expected: expectedSize, actual: actual)
        }
        // 上一轮若断在替换中途，先收敛到一致状态再落盘
        let replacement = RemoteReplacement(session: session, timeout: operationTimeout)
        if let recovery = await replacement.recoverIfNeeded(target: target) {
            NSLog("TermFlow 传输收尾前发现未完成的替换：%@", recovery.message)
        }
        let outcome = try await replacement.replace(temp: temp,
                                                    target: target,
                                                    newContentSize: expectedSize ?? 0)
        if case .backupAssisted = outcome {
            transition(jobID) { $0.atomicReplace = false }
        }
    }

    private func finalizeLocal(temp: URL, target: URL, jobID: UUID) throws {
        let fm = FileManager.default
        let tempSize = LocalTransferHandle.size(at: temp)
        if let expected = job(jobID)?.totalBytes, let tempSize, tempSize != expected {
            try? fm.removeItem(at: temp)
            throw TransferError.sizeMismatch(expected: expected, actual: tempSize)
        }
        if fm.fileExists(atPath: target.path) {
            do {
                _ = try fm.replaceItemAt(target, withItemAt: temp)
            } catch {
                // 备份式替换：**绝不先删目标**（删了再移动失败 = 目标丢失）
                let backup = target.deletingLastPathComponent().appendingPathComponent(
                    target.lastPathComponent + ".termflow-bak-\(UUID().uuidString.prefix(8))")
                do {
                    try fm.moveItem(at: target, to: backup)
                } catch {
                    throw error   // 目标未被触碰
                }
                do {
                    try fm.moveItem(at: temp, to: target)
                } catch {
                    try? fm.moveItem(at: backup, to: target)   // 回滚
                    throw error
                }
                try? fm.removeItem(at: backup)
                transition(jobID) { $0.atomicReplace = false }
            }
        } else {
            try fm.moveItem(at: temp, to: target)
        }
    }

    /// 恢复偏移：源身份四项一致 + 临时文件长度匹配，才允许续写；否则从 0 重传（不拼接）
    private func validatedResumeOffset(_ job: TransferJob) async throws -> UInt64 {
        guard job.resumeOffset > 0 else { return 0 }

        let sourceSize: UInt64?
        let sourceModified: Date?
        switch job.kind {
        case .upload:
            guard let path = job.sourcePath ?? job.localPath else { return 0 }
            let url = URL(fileURLWithPath: path)
            sourceSize = LocalTransferHandle.size(at: url)
            sourceModified = LocalTransferHandle.modified(at: url)
        case .download, .remoteToRemote:
            guard let session = sessions[job.id] ?? sessionForJob(job),
                  let path = job.sourcePath else { return 0 }
            sourceSize = await remoteSize(session, path: path)
            sourceModified = await remoteModified(session, path: path)
        case .localCopy:
            return 0   // 本地复制不支持续传：源在本地，恢复从头复制成本可忽略
        }
        // mtime 比较留 1 秒容差：SFTP 属性为秒级，本地 Date 有亚毫秒精度，
        // 落库走 ISO8601（毫秒）后精确相等一定失败，会静默退化成全量重传。
        guard sourceSize == job.resumeSourceSize,
              sameModificationTime(sourceModified, job.resumeSourceModified) else { return 0 }

        let candidate = min(job.resumeOffset, sourceSize ?? 0)
        guard candidate > 0 else { return 0 }

        // 临时文件必须恰好停在记录的偏移上，否则续写会错位（宁可从 0 重传）
        let tempSize: UInt64?
        switch job.kind {
        case .upload:
            guard let session = sessions[job.id] ?? sessionForJob(job),
                  let temp = job.tempPath else { return 0 }
            tempSize = await remoteSize(session, path: temp)
        case .remoteToRemote:
            guard let session = targetSessions[job.id],
                  let temp = job.tempPath else { return 0 }
            tempSize = await remoteSize(session, path: temp)
        case .download:
            guard let temp = job.tempPath else { return 0 }
            tempSize = LocalTransferHandle.size(at: URL(fileURLWithPath: temp))
        case .localCopy:
            return 0   // 本地复制不支持续传
        }
        guard tempSize == candidate else { return 0 }

        // 内容指纹：源与临时文件在 [candidate - 64KB, candidate) 必须逐字节一致。
        // 只看大小 + mtime 会漏掉「同一秒内被改写且大小不变」的源（拼接后内容损坏）。
        let window = UInt32(min(64 * 1024, candidate))
        guard window > 0,
              let sourceTail = await readTail(job: job, source: true, offset: candidate, length: window),
              let tempTail = await readTail(job: job, source: false, offset: candidate, length: window),
              sourceTail == tempTail else { return 0 }
        return candidate
    }

    /// 读取续传窗口内的尾部字节（source = 源端，false = 临时文件端）
    private func readTail(job: TransferJob,
                          source: Bool,
                          offset: UInt64,
                          length: UInt32) async -> Data? {
        let start = offset > UInt64(length) ? offset - UInt64(length) : 0
        let want = UInt32(min(UInt64(length), offset))

        switch job.kind {
        case .upload:
            let localPath = source ? (job.sourcePath ?? job.localPath) : job.tempPath
            guard let localPath else { return nil }
            if source {
                return LocalTransferHandle.readAt(path: localPath, offset: start, length: Int(want))
            }
            guard let session = sessions[job.id] ?? sessionForJob(job) else { return nil }
            return await remoteRead(session, path: localPath, offset: start, length: want)

        case .download:
            if source {
                guard let session = sessions[job.id] ?? sessionForJob(job),
                      let path = job.sourcePath else { return nil }
                return await remoteRead(session, path: path, offset: start, length: want)
            }
            guard let temp = job.tempPath else { return nil }
            return LocalTransferHandle.readAt(path: temp, offset: start, length: Int(want))

        case .remoteToRemote:
            if source {
                guard let session = sessions[job.id] ?? sessionForJob(job),
                      let path = job.sourcePath else { return nil }
                return await remoteRead(session, path: path, offset: start, length: want)
            }
            guard let session = targetSessions[job.id], let temp = job.tempPath else { return nil }
            return await remoteRead(session, path: temp, offset: start, length: want)

        case .localCopy:
            return nil   // 无续传需求，指纹窗口不适用
        }
    }

    /// 远端按偏移读取一段字节（带超时）
    private func remoteRead(_ session: SFTPSession,
                            path: String,
                            offset: UInt64,
                            length: UInt32) async -> Data? {
        let box = RemoteSessionBox(session)
        let timeout = operationTimeout
        return try? await TransferTimeout.run(seconds: timeout) {
            let handle = try await box.session.transferEndpointOpenRead(path: path)
            defer { Task { try? await handle.close() } }
            return try await handle.read(offset: offset, length: length)
        }
    }

    /// mtime 是否视为同一版本（容差 1 秒）
    private func sameModificationTime(_ lhs: Date?, _ rhs: Date?) -> Bool {
        switch (lhs, rhs) {
        case (nil, nil): return true
        case let (lhs?, rhs?): return abs(lhs.timeIntervalSince(rhs)) < 1.0
        default: return false
        }
    }

    /// 远端大小 / mtime 查询（带空闲超时；查询失败按「无信息」处理，调用方从 0 重传）
    private func remoteSize(_ session: SFTPSession, path: String) async -> UInt64? {
        let box = RemoteSessionBox(session)
        let timeout = operationTimeout
        return (try? await TransferTimeout.run(seconds: timeout) {
            try await box.session.transferEndpointSize(path: path)
        }) ?? nil
    }

    private func remoteModified(_ session: SFTPSession, path: String) async -> Date? {
        let box = RemoteSessionBox(session)
        let timeout = operationTimeout
        return (try? await TransferTimeout.run(seconds: timeout) {
            try await box.session.transferEndpointModified(path: path)
        }) ?? nil
    }

    /// 记录源身份（大小 + mtime）；恢复时与当前源比对，源已变化则重传
    private func recordSourceIdentity(_ id: UUID, job: TransferJob, session: SFTPSession) async {
        switch job.kind {
        case .upload:
            guard let path = job.sourcePath ?? job.localPath else { return }
            let url = URL(fileURLWithPath: path)
            let size = LocalTransferHandle.size(at: url)
            let modified = LocalTransferHandle.modified(at: url)
            transition(id) { $0.resumeSourceSize = size; $0.resumeSourceModified = modified }
        case .download, .remoteToRemote:
            guard let path = job.sourcePath else { return }
            let size = await remoteSize(session, path: path)
            let modified = await remoteModified(session, path: path)
            transition(id) {
                $0.resumeSourceSize = size ?? $0.resumeSourceSize
                $0.resumeSourceModified = modified ?? $0.resumeSourceModified
            }
        case .localCopy:
            return   // 不支持续传，无需记录源身份
        }
    }

    // MARK: - 进度

    private func reportProgress(id: UUID, transferred: UInt64, total: UInt64?) {
        guard let index = index(of: id) else { return }
        let now = Date()
        if let last = lastPersist[id] {
            let dt = now.timeIntervalSince(last)
            if dt >= 0.4, transferred >= allJobs[index].transferredBytes {
                let delta = transferred - allJobs[index].transferredBytes
                allJobs[index].bytesPerSecond = Double(delta) / dt
            }
            if dt >= 1.0 {
                lastPersist[id] = now
                repository?.updateProgress(id: id, transferred: transferred, total: total)
            }
        } else {
            lastPersist[id] = now
            repository?.updateProgress(id: id, transferred: transferred, total: total)
        }
        allJobs[index].transferredBytes = transferred
        if let total { allJobs[index].totalBytes = total }
        publish()
        if let job = self.job(id) { mirrorToSession(job) }
    }

    private func publish(force: Bool = false) {
        let now = Date()
        guard force || now.timeIntervalSince(lastPublish) >= 0.08 else { return }
        lastPublish = now
        // 稳定排序：时间相同用 id 作次级键，避免任务顺序随集合内部排列抖动（P8-D2）
        jobs = allJobs.sorted { lhs, rhs in
            if lhs.createdAt != rhs.createdAt { return lhs.createdAt > rhs.createdAt }
            return lhs.id.uuidString < rhs.id.uuidString
        }
    }

    // MARK: 目录扫描活动（P8-D6）

    /// 枚举线程回调节流：每枚举这么多项向主线程同步一次计数（常量在 TransferScanTuning）
    private func beginScan(_ activity: TransferScanActivity) {
        scans.append(activity)
    }

    private func updateScan(id: UUID, _ mutate: (inout TransferScanActivity) -> Void) {
        guard let index = scans.firstIndex(where: { $0.id == id }) else { return }
        mutate(&scans[index])
    }

    private func endScan(id: UUID) {
        scans.removeAll { $0.id == id }
    }

    private func transition(_ id: UUID, _ mutate: (inout TransferJob) -> Void) {
        guard let index = index(of: id) else { return }
        let previous = allJobs[index]
        mutate(&allJobs[index])
        // 阶段只在运行期有意义：任务一进终态就清空，避免失败/完成的任务还挂着
        // 「正在远端解压」这类过期文案
        if allJobs[index].isTerminal {
            allJobs[index].stage = nil
            allJobs[index].stageNote = nil
        }
        let job = allJobs[index]
        logStateTransition(previous: previous, job: job)
        persist(job)
        publish(force: true)
        mirrorToSession(job)
        invalidateRemoteToRemoteCaches(previous: previous, job: job)
    }

    /// 传输状态变化的统一诊断记录：只含任务类型、字节数与状态，绝不含文件名或路径。
    private func logStateTransition(previous: TransferJob, job: TransferJob) {
        guard previous.state != job.state else { return }
        let correlation = job.sessionID ?? job.id
        var fields: [DiagnosticField] = [.publicValue("kind", Self.transferKindToken(job.kind))]
        if let total = job.totalBytes {
            fields.append(.count("total_bytes", Int(min(total, UInt64(Int.max)))))
        }
        fields.append(.publicValue("is_directory", job.isDirectory ? "true" : "false"))

        switch job.state {
        case .running:
            DiagnosticLog.info(.transfer, event: "transfer_started",
                               message: "Transfer started",
                               correlation: correlation, fields: fields)
        case .done:
            DiagnosticLog.info(.transfer, event: "transfer_completed",
                               message: "Transfer completed",
                               correlation: correlation, fields: fields)
        case .failed:
            DiagnosticLog.error(.transfer, event: "transfer_failed",
                                message: "Transfer failed",
                                errorCode: "transfer_failed",
                                correlation: correlation, fields: fields)
        case .cancelled:
            DiagnosticLog.notice(.transfer, event: "transfer_cancelled",
                                 message: "Transfer cancelled",
                                 correlation: correlation, fields: fields)
        case .interrupted:
            DiagnosticLog.warning(.transfer, event: "transfer_interrupted",
                                  message: "Transfer interrupted",
                                  correlation: correlation, fields: fields)
        case .paused:
            DiagnosticLog.info(.transfer, event: "transfer_paused",
                               message: "Transfer paused",
                               correlation: correlation, fields: fields)
        case .queued, .cancelling, .pausing:
            break
        }
    }

    private static func transferKindToken(_ kind: TransferJob.Kind) -> String {
        switch kind {
        case .upload: return "upload"
        case .download: return "download"
        case .remoteToRemote: return "remote_to_remote"
        case .localCopy: return "local_copy"
        }
    }

    /// 跨主机远端到远端：目标目录缓存必须按「目标 Session + 规范化目标路径」失效，
    /// 绝不能使用源会话的 Key；源端是复制语义（远端未变化），不失效。
    /// 失败/取消/中断时仅当已写入字节或目录任务（可能已 mkdir）才视为远端实际变化。
    private func invalidateRemoteToRemoteCaches(previous: TransferJob, job: TransferJob) {
        guard job.kind == .remoteToRemote,
              Self.isTerminalForRemoteMutation(job.state),
              previous.state != job.state,
              let targetSession = targetSessions[job.id] else { return }

        let remoteChanged: Bool
        switch job.state {
        case .done:
            remoteChanged = true
        case .failed, .cancelled, .interrupted:
            remoteChanged = job.transferredBytes > 0 || job.isDirectory
        default:
            remoteChanged = false
        }
        guard remoteChanged else { return }

        let targetPath = job.targetPath ?? job.destination
        targetSession.invalidateRemoteDirectoryCache(
            RemotePathCanonicalizer.parent(of: targetPath),
            includeSubtree: job.isDirectory
        )
    }

    /// 缓存一致性使用的终态判定：包含 `interrupted`（应用退出/断线时可能已写入部分内容）。
    static func isTerminalForRemoteMutation(_ state: TransferJob.State) -> Bool {
        switch state {
        case .done, .failed, .cancelled, .interrupted: return true
        default: return false
        }
    }

    private func persist(_ job: TransferJob) {
        repository?.upsert(job)
    }

    private func refreshHistory() {
        // 内存即真相：终态任务都在 allJobs 里（启动时已从仓储灌入），
        // 纯内存模式（测试/预览）也要能看到历史。
        history = allJobs.filter { $0.isTerminal }
            .sorted { a, b in
                if a.createdAt != b.createdAt { return a.createdAt > b.createdAt }
                return a.id.uuidString < b.id.uuidString
            }
        pruneHistoryIfNeeded()
    }

    /// 历史裁剪（TF-CODE-QUALITY Phase 3）：终态任务超过「保留上限 + 迟滞带」时
    /// 一次裁回上限，内存与数据库同步收敛。只裁终态；活跃任务一律保留。
    /// 迟滞带摊销逐条终态转换的裁剪开销（Phase 3 基准：N=5000 时 4500 次 O(n) 裁剪
    /// 收敛到 ~70 次），内存有界性不变——历史始终 ≤ 上限 + 迟滞带。
    private var historyHysteresisBand: Int { max(16, historyRetentionLimit / 8) }

    private func pruneHistoryIfNeeded() {
        guard historyRetentionLimit > 0 else { return }
        let trigger = historyRetentionLimit + historyHysteresisBand
        guard history.count > trigger else { return }
        let excess = history.count - historyRetentionLimit
        // history 已由 refreshHistory 按 createdAt 降序排好（新→旧），
        // suffix(excess) 就是最旧的一批——无需再排序，O(excess) 取出即可。
        let victimIDs = Set(history.suffix(excess).map(\.id))
        // 活跃任务不在 history 里，天然不受影响
        allJobs.removeAll { victimIDs.contains($0.id) }
        history.removeLast(excess)
        // 数据库同一规则：内存裁掉的任务在 DB 侧同样收敛（恢复/详情查询走 DB）
        repository?.trimHistory(keeping: historyRetentionLimit)
        publish()
    }

    /// SFTPSession.transfers 只读镜像（ADR-008），供旧 UI 继续工作
    private func mirrorToSession(_ job: TransferJob) {
        sessions[job.id]?.applyMirror(job)
    }

    // MARK: - 辅助

    private func makeJob(kind: TransferJob.Kind,
                         sourceName: String,
                         sourcePath: String,
                         targetPath: String,
                         total: UInt64?,
                         session: SFTPSession,
                         origin: TransferOrigin = .unattributed) -> TransferJob {
        var job = TransferJob(kind: kind,
                              sourceName: sourceName,
                              destination: targetPath,
                              totalBytes: total)
        job.sessionID = session.config.id
        job.sourceConnectionID = session.config.id
        job.sourcePath = sourcePath
        job.targetPath = targetPath
        job.localPath = kind == .download ? targetPath : sourcePath
        job.remotePath = kind == .download ? sourcePath : targetPath
        job.sourceLabel = kind == .download
            ? "\(session.config.username)@\(session.config.host):\(sourcePath)"
            : sourcePath
        job.targetLabel = kind == .download
            ? targetPath
            : "\(session.config.username)@\(session.config.host):\(targetPath)"
        // 归属只在创建时写一次（P8-G）：之后窗口切目录、换连接都不改它
        job.applyOrigin(origin, fallback: .sftp)
        return job
    }

    private func register(_ job: TransferJob, session: SFTPSession?) {
        allJobs.append(job)
        if let session { sessions[job.id] = session }
        repository?.upsert(job)
        publish(force: true)
        mirrorToSession(job)
        pruneSessionCacheIfNeeded()
    }

    private func index(of id: UUID) -> Int? {
        allJobs.firstIndex { $0.id == id }
    }

    private func sessionForJob(_ job: TransferJob) -> SFTPSession? {
        sessions[job.id]
    }

    /// 源会话：内存缓存优先；重启后从持久化任务恢复时经 AppState 的 provider 重建
    private func resolveSourceSession(_ job: TransferJob) async -> SFTPSession? {
        if let existing = sessions[job.id] { return existing }
        guard let provider = sessionProvider,
              let configID = job.sourceConnectionID ?? job.sessionID,
              let session = await provider(configID) else { return nil }
        sessions[job.id] = session
        return session
    }

    /// 跨主机任务的目标会话
    private func resolveTargetSession(_ job: TransferJob) async -> SFTPSession? {
        if let existing = targetSessions[job.id] { return existing }
        guard let provider = sessionProvider,
              let configID = job.targetConnectionID,
              let session = await provider(configID) else { return nil }
        targetSessions[job.id] = session
        return session
    }

    /// 缓存上限保护：终态任务不再保留会话映射（会话对象归 AppState 所有，仅丢引用）
    private func pruneSessionCacheIfNeeded() {
        guard sessions.count > 500 else { return }
        let activeIDs = Set(allJobs.filter { !$0.isTerminal }.map(\.id))
        sessions = sessions.filter { activeIDs.contains($0.key) }
        targetSessions = targetSessions.filter { activeIDs.contains($0.key) }
    }

    private func join(_ dir: String, _ name: String) -> String {
        dir.hasSuffix("/") ? dir + name : dir + "/" + name
    }

    private func parent(of path: String) -> String {
        let p = (path as NSString).deletingLastPathComponent
        return p.isEmpty ? "/" : p
    }

    /// 测试观测点：在目录枚举真正开始处回调，用于验证它不在 MainActor 上执行。
    /// 生产路径不设置该闭包（每次枚举只有一次判空开销）。
    nonisolated(unsafe) static var collectTreeObserver: (@Sendable () -> Void)?

    /// 目录枚举（**不**在 MainActor 上执行：由 enqueueUpload 放进 detached 任务）。
    /// `onProgress` 每枚举 `scanReportInterval` 项回调一次真实计数（P8-D6），
    /// 由调用方负责跳回主线程更新扫描活动。
    nonisolated private static func collectTree(at root: URL,
                                                onProgress: (@Sendable (TransferScanProgress) -> Void)? = nil) -> (dirs: [String], files: [(URL, String)]) {
        collectTreeObserver?()
        var dirs: [String] = []
        var files: [(URL, String)] = []
        var totalBytes: UInt64 = 0
        var sinceReport = 0
        func reportIfNeeded() {
            guard let onProgress else { return }
            sinceReport += 1
            if sinceReport >= TransferScanTuning.reportInterval {
                sinceReport = 0
                onProgress(TransferScanProgress(files: files.count, directories: dirs.count, bytes: totalBytes))
            }
        }
        guard let en = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return (dirs, files) }
        // 用「解析符号链接后的前缀」算相对路径：临时目录常是 /var → /private/var 的软链，
        // 直接用字符串替换会失败，导致相对路径变成绝对路径、远端建出 /private/var 深层垃圾目录。
        let rootResolved = root.resolvingSymlinksInPath().path
        while let item = en.nextObject() {
            if Task.isCancelled { return (dirs, files) }
            guard let url = item as? URL else { continue }
            let resolved = url.resolvingSymlinksInPath().path
            let prefix = rootResolved.hasSuffix("/") ? rootResolved : rootResolved + "/"
            guard resolved.hasPrefix(prefix) else { continue }
            let rel = String(resolved.dropFirst(prefix.count))
            guard !rel.isEmpty else { continue }
            let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
            if values?.isDirectory == true {
                dirs.append(rel)
            } else {
                files.append((url, rel))
                totalBytes += UInt64(values?.fileSize ?? 0)
            }
            reportIfNeeded()
        }
        if let onProgress {
            onProgress(TransferScanProgress(files: files.count, directories: dirs.count, bytes: totalBytes))
        }
        return (dirs, files)
    }
}

// MARK: - 错误

/// `Process` 的线程安全持有者：让「取消」能把正在跑的 tar 立刻杀掉
/// （`Process` 本身不是 Sendable，不能在并发闭包里裸传）
final class ProcessBox: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?

    func attach(_ process: Process) {
        lock.lock(); defer { lock.unlock() }
        self.process = process
    }

    func detach() {
        lock.lock(); defer { lock.unlock() }
        process = nil
    }

    private var cancellationRequested = false

    /// 是否是被「取消」杀掉的：用来把 tar 的非零退出码翻译成 `CancellationError`，
    /// 否则暂停/退出应用会把任务记成「本地压缩失败」，用户看到的是假原因
    var wasCancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return cancellationRequested
    }

    func terminate() {
        lock.lock(); defer { lock.unlock() }
        cancellationRequested = true
        guard let process, process.isRunning else { return }
        process.terminate()
    }
}

enum TransferError: LocalizedError {
    case sessionUnavailable
    case invalidPaths
    case sizeMismatch(expected: UInt64, actual: UInt64)
    case unsupportedOperation(String)
    case timeout(TimeInterval)

    var errorDescription: String? {
        switch self {
        case .sessionUnavailable: return "文件会话不可用"
        case .invalidPaths: return "传输路径不完整"
        case .sizeMismatch(let expected, let actual):
            return "传输校验失败：期望 \(expected) 字节，实际 \(actual) 字节"
        case .unsupportedOperation(let reason): return reason
        case .timeout(let seconds):
            return "传输超时：服务端 \(Int(seconds)) 秒无响应"
        }
    }
}
