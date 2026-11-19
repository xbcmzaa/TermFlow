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
                       session: SFTPSession) async -> [UUID] {
        ensureBootstrap()
        guard acceptsNewJobs else { return [] }   // 退出中：不再接收新任务
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else { return [] }
        var created: [UUID] = []

        if isDir.boolValue {
            // D-7：目录重命名必须作用于**实际目标根目录**，子项相对路径都基于它
            let base = join(remoteDir, remoteName ?? url.lastPathComponent)
            let enumeration = await Task.detached(priority: .userInitiated) {
                TransferManager.collectTree(at: url)
            }.value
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
    func enqueueDownload(entries: [RemoteEntry], to localDir: URL, session: SFTPSession) async -> [UUID] {
        ensureBootstrap()
        guard acceptsNewJobs else { return [] }
        var created: [UUID] = []
        for entry in entries {
            created.append(contentsOf: await expandDownload(entry, into: localDir, session: session))
        }
        return created
    }

    /// 单条目下载（可指定本地落盘名；冲突策略「重命名」用）
    @discardableResult
    func enqueueDownload(entry: RemoteEntry,
                         to localDir: URL,
                         localName: String? = nil,
                         session: SFTPSession) async -> [UUID] {
        ensureBootstrap()
        return await expandDownload(entry, into: localDir, localName: localName, session: session)
    }

    private func expandDownload(_ entry: RemoteEntry,
                                into localDir: URL,
                                localName: String? = nil,
                                session: SFTPSession) async -> [UUID] {
        if entry.isDirectory {
            let dirURL = localDir.appendingPathComponent(entry.name, isDirectory: true)
            try? FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
            var ids: [UUID] = []
            if !Task.isCancelled,
               let children = try? await session.transferEndpointList(path: entry.absolutePath) {
                for child in children {
                    if Task.isCancelled { break }
                    ids.append(contentsOf: await expandDownload(child, into: dirURL, session: session))
                }
            }
            return ids
        }
        let finalName = localName ?? entry.name
        let target = localDir.appendingPathComponent(finalName)
        let job = makeJob(kind: .download,
                          sourceName: finalName,
                          sourcePath: entry.absolutePath,
                          targetPath: target.path,
                          total: entry.size,
                          session: session)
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
                               targetName: String? = nil) -> UUID {
        ensureBootstrap()
        let finalName = targetName ?? entry.name
        let targetPath = join(targetDir, finalName)
        var job = makeJob(kind: .remoteToRemote,
                          sourceName: finalName,
                          sourcePath: entry.absolutePath,
                          targetPath: targetPath,
                          total: entry.size,
                          session: source)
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
                               targetNames: [String?]? = nil) async -> [UUID] {
        ensureBootstrap()
        var created: [UUID] = []
        for (offset, entry) in entries.enumerated() {
            let name = targetNames.flatMap { $0.count > offset ? $0[offset] : nil }
            created.append(enqueueRemoteToRemote(entry: entry,
                                                 from: source,
                                                 to: target,
                                                 targetDir: targetDir,
                                                 targetName: name))
            if entry.isDirectory {
                created.append(contentsOf: await expandRelay(entry,
                                                             source: source,
                                                             target: target,
                                                             targetDir: join(targetDir, entry.name)))
            }
        }
        return created
    }

    private func expandRelay(_ entry: RemoteEntry,
                             source: SFTPSession,
                             target: SFTPSession,
                             targetDir: String) async -> [UUID] {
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
                                                               targetDir: targetDir))
        }
        return ids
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
            persist(allJobs[index])
            publish(force: true)
            refreshHistory()
        case .running, .pausing:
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

    func jobs(for sessionID: UUID) -> [TransferJob] {
        allJobs.filter { $0.sessionID == sessionID }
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
        case .download:
            try? FileManager.default.removeItem(at: URL(fileURLWithPath: temp))
        }
        transition(id) { $0.tempPath = nil; $0.resumeOffset = 0 }
    }

    // MARK: - 传输执行

    private func performTransfer(_ id: UUID) async throws {
        guard let job = job(id) else { return }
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
            }
            return
        }

        let chunk: UInt32 = TransferTuning.readChunk
        let tempSuffix = ".termflow-part-\(id.uuidString.prefix(8))"

        switch job.kind {
        case .upload:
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
        }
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
        jobs = allJobs.sorted { $0.createdAt > $1.createdAt }
    }

    private func transition(_ id: UUID, _ mutate: (inout TransferJob) -> Void) {
        guard let index = index(of: id) else { return }
        mutate(&allJobs[index])
        let job = allJobs[index]
        persist(job)
        publish(force: true)
        mirrorToSession(job)
    }

    private func persist(_ job: TransferJob) {
        repository?.upsert(job)
    }

    private func refreshHistory() {
        guard let repository else { return }
        history = repository.history(limit: 200)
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
                         session: SFTPSession) -> TransferJob {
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

    /// 目录枚举（**不**在 MainActor 上执行：由 enqueueUpload 放进 detached 任务）
    nonisolated private static func collectTree(at root: URL) -> (dirs: [String], files: [(URL, String)]) {
        collectTreeObserver?()
        var dirs: [String] = []
        var files: [(URL, String)] = []
        guard let en = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey],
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
            let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? false
            if isDir { dirs.append(rel) } else { files.append((url, rel)) }
        }
        return (dirs, files)
    }
}

// MARK: - 错误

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
