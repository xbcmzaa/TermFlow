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

    /// 人类可读大小（统一格式化；目录无大小语义）
    var sizeLabel: String {
        FileSizeFormatter.string(size, isDirectory: isDirectory)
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

/// 传输任务（TF-FMTS：由 TransferManager 统一管理状态；SFTPSession.transfers 为只读镜像）
///
/// 迁移说明：旧实现仅 `upload/download` + `queued/running/done/failed`，
/// 且状态由会话内直接赋值。现在状态机由 `TransferManager` 独占，
/// 新增 `cancelling/cancelled/paused/interrupted` 与 `remoteToRemote` 方向。
struct TransferJob: Identifiable, Sendable, Equatable {
    enum Kind: Sendable, Equatable, Hashable {
        case upload
        case download
        case remoteToRemote
        /// 本地文件系统内的复制（双栏均为本机；P8-C4）
        case localCopy

        var label: String {
            switch self {
            case .upload: return "上传"
            case .download: return "下载"
            case .remoteToRemote: return "跨主机"
            case .localCopy: return "本机复制"
            }
        }
    }
    enum State: Sendable, Equatable {
        case queued
        case running
        case done
        case failed(String)
        case cancelling
        case cancelled
        case pausing
        case paused
        /// 应用退出 / 连接断开导致的中断（可恢复）
        case interrupted
    }

    nonisolated let id: UUID
    var kind: Kind
    var sourceName: String
    var destination: String
    var totalBytes: UInt64?
    var transferredBytes: UInt64 = 0
    var state: State = .queued
    /// 实时速率（字节/秒；完成/失败后归零，排队为 0）
    var bytesPerSecond: Double = 0
    /// 断点续传重试所需的本地/远端路径
    var localPath: String?
    var remotePath: String?

    // MARK: TF-FMTS 扩展字段（全部带默认值，兼容旧构造调用）

    /// 所属 SFTP 会话（用于“本会话任务”过滤与镜像回写；跨主机任务取源会话）
    var sessionID: UUID?
    /// 源/目标连接标识（跨主机传输时两者不同）
    var sourceConnectionID: UUID?
    var targetConnectionID: UUID?
    /// 源/目标展示标签（`user@host:path`）
    var sourceLabel: String = ""
    var targetLabel: String = ""
    /// 完整路径（与 localPath/remotePath 相比，语义更明确）
    var sourcePath: String?
    var targetPath: String?
    /// 写入中的临时文件路径（成功后原子替换并清空）
    var tempPath: String?
    var isDirectory: Bool = false
    var retryCount: Int = 0
    var createdAt = Date()
    var startedAt: Date?
    var finishedAt: Date?
    /// 恢复校验元数据（源大小/源修改时间/已完成偏移）
    var resumeSourceSize: UInt64?
    var resumeSourceModified: Date?
    var resumeOffset: UInt64 = 0
    /// 是否使用原子替换（远端不支持时降级并如实标记）
    var atomicReplace: Bool = true

    // MARK: 归属（P8-G，schema v23）

    /// 传输协议（SFTP / RDP / VNC / 本机）。旧记录默认 sftp 由迁移的 DEFAULT 兜底。
    var protocolKind: TransferProtocol = .sftp
    /// 发起该任务的文件工作区实例（双栏窗口）。nil = 非双栏发起（如 RDP 剪贴板）
    var workspaceID: String?
    /// 发起栏位："left" / "right"
    var originPane: String?
    /// 工作区展示名快照（窗口标题），历史里用来认出任务来源
    var workspaceLabel: String = ""

    // MARK: 分阶段任务（文件夹智能上传）

    /// 当前阶段。**只在内存里存在**：阶段是运行期瞬态信息，重启后未完成任务一律按中断处理，
    /// 不存在「恢复阶段」的需求，因此不落库（schema 不变）。
    var stage: Stage?
    /// 阶段补充说明（真实计数/真实字节，例如「已扫描 128 个文件 · 3 个目录」）
    var stageNote: String?

    /// 文件夹智能上传的内部阶段（对外仍是一个任务）
    enum Stage: String, Sendable, Equatable {
        /// 枚举本地目录（真实计数）
        case scanning
        /// 本地打包 tar.gz
        case packing
        /// 上传归档（真实字节进度）
        case uploading
        /// 远端解压到暂存目录
        case extracting
        /// 核对解压结果（文件数/目录数）
        case verifying
        /// 合并到目标并清理临时文件
        case cleaning

        var label: String {
            switch self {
            case .scanning: return "正在扫描文件"
            case .packing: return "正在压缩"
            case .uploading: return "正在上传"
            case .extracting: return "正在远端解压"
            case .verifying: return "正在校验"
            case .cleaning: return "正在清理临时文件"
            }
        }
    }

    /// 显式 init：`id` 需要可从持久化记录恢复（否则重启后任务身份变化，无法续传/去重）
    init(id: UUID = UUID(),
         kind: Kind,
         sourceName: String,
         destination: String,
         totalBytes: UInt64?) {
        self.id = id
        self.kind = kind
        self.sourceName = sourceName
        self.destination = destination
        self.totalBytes = totalBytes
    }

    var progress: Double {
        guard let totalBytes, totalBytes > 0 else { return 0 }
        return min(Double(transferredBytes) / Double(totalBytes), 1)
    }

    /// 预计剩余秒数（速度未知时为 nil，不用假数据填充）
    var etaSeconds: Double? {
        guard state == .running, bytesPerSecond > 1,
              let totalBytes, totalBytes > transferredBytes else { return nil }
        return Double(totalBytes - transferredBytes) / bytesPerSecond
    }

    var isTerminal: Bool {
        switch state {
        case .done, .failed, .cancelled: return true
        default: return false
        }
    }
}

extension TransferJob.State {
    /// 展示文案（底栏传输队列 / SFTP 浏览器 / 传输中心共用）
    var label: String {
        switch self {
        case .queued: return "排队中"
        case .running: return "传输中"
        case .done: return "完成"
        case .failed: return "失败"
        case .cancelling: return "正在取消"
        case .cancelled: return "已取消"
        case .pausing: return "正在暂停"
        case .paused: return "已暂停"
        case .interrupted: return "已中断"
        }
    }

    var isFailed: Bool {
        if case .failed = self { return true }
        return false
    }

    /// 是否可取消（排队/运行/暂停均可取消）
    var isCancellable: Bool {
        switch self {
        case .queued, .running, .pausing, .paused, .interrupted, .failed: return true
        default: return false
        }
    }

    /// 是否可暂停（仅运行中）
    var isPausable: Bool { self == .running }

    /// 是否可恢复（暂停或中断）
    var isResumable: Bool {
        switch self {
        case .paused, .interrupted: return true
        default: return false
        }
    }

    /// 是否可重试（失败）
    var isRetryable: Bool { isFailed }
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
    /// TF-OPS-01 Phase 3：目标会话的代理路由
    nonisolated let proxyRoute: SSHProxyRoute

    /// SSHClient / SFTPClient 底层为 NIO channel + eventLoop promise map，
    /// 线程安全；Swift 6 无 Sendable 标注，用 nonisolated(unsafe) 存储避免检查误报
    nonisolated(unsafe) private var sshClient: SSHClient?
    nonisolated(unsafe) private var sftpClient: SFTPClient?
    /// 跳板链（关闭联动；空 = 直连）
    nonisolated(unsafe) private var bastions: [SSHClient] = []
    /// 本地代理桥（关闭联动）
    nonisolated(unsafe) private var proxyBridges: [LocalProxyBridge] = []

    @Published private(set) var phase: Phase = .idle
    /// 相位变化向 AppState 的转发桥（由 AppState 装配；会话释放自动取消）。
    /// 与 TerminalSession 同规则：观察 AppState 的视图（会话列表在线状态）能感知连接建立/断开
    var phaseForwarding: AnyCancellable?
    @Published private(set) var currentPath = "/"
    @Published private(set) var entries: [RemoteEntry] = []
    @Published private(set) var listing = false
    @Published private(set) var transfers: [TransferJob] = []
    @Published private(set) var statusMessage: String?
    /// 当前目录是否可写（Phase 2：只读目录不再展示可执行的写入操作）。
    /// `nil` = 尚未探测 / 服务端未返回属性，此时按「未知即允许」处理，避免误禁。
    @Published private(set) var currentDirectoryWritable: Bool?
    private var writabilityProbePath: String?

    /// 速率采样（jobId → 上次采样时间与字节数）
    private var speedSamples: [UUID: (Date, UInt64)] = [:]
    /// 建目录串行闸门（见 SerialGate：并发 mkdir -p 会踩共享父目录并被服务端断连）
    nonisolated let mkdirGate = SerialGate()

    /// 远端能力缓存（tar+gzip 可用性；智能上传决策用；nil = 未检测）
    private(set) var hasTarGzip: Bool?

    // 交互确认（由 UI 展示 alert）
    @Published var pendingRename: RemoteEntry?
    @Published var pendingDelete: [RemoteEntry] = []

    private var operationTask: Task<Void, Never>?
    private var userClosed = false
    /// 目录列举：最新请求优先（D-9）
    private var listTask: Task<Void, Never>?
    private var pendingListPath: String?
    private var activeListPath: String?
    private var listingRequestID = 0
    /// 手动刷新：跳过缓存直接读远端
    private var pendingForceRefresh = false
    /// 登录后 realpath(".") 的结果（`list(".")` 用它直接命中缓存，避免每次都走网络）
    private var homePath: String?

    /// 当前展示内容来自过期缓存、后台刷新尚未收尾（Phase 3）。
    /// 只作提示，不把旧缓存伪装成最新远端数据。
    @Published private(set) var isShowingStaleDirectory = false
    /// 本会话最近 256 次目录展示耗时（诊断/性能报告用）
    private(set) var directoryLoadTimings: [DirectoryLoadTiming] = []

    /// 连接代号：每次成功建立连接 +1。
    /// 用途（D-3）：目标隔离解除必须能证明「旧的传输通道已经不存在」——
    /// 只有代号前进（旧连接被关闭、新连接已建立）才算证据；单纯的重连动作不算。
    @Published private(set) var connectionGeneration: Int = 0

    /// 终端标签通过 OSC 7 上报的远程目录（优先作为打开时的起始目录）
    var preferredInitialPath: String?

    /// 工作区恢复的会话：不自动连接，等待用户点击连接
    var isRestored = false

    init(config: SessionConfig, credentials: TerminalSession.Credentials,
         hostKeyDecider: @Sendable @escaping (HostKeyChallenge) async -> Bool,
         jumpPlan: SSHJumpPlan = .direct,
         proxyRoute: SSHProxyRoute = .direct) {
        self.config = config
        self.credentials = credentials
        self.hostKeyDecider = hostKeyDecider
        self.jumpPlan = jumpPlan
        self.proxyRoute = proxyRoute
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
        DiagnosticLog.info(.sftp, event: "sftp_connect_started",
                           message: "SFTP session connecting",
                           correlation: id)
        operationTask = Task {
            do {
                let home = try await performConnect()
                homePath = home
                connectionGeneration = SessionGenerationRegistry.next(for: config.id)
                phase = .connected
                isShowingStaleDirectory = false
                DiagnosticLog.info(.sftp, event: "sftp_connected",
                                   message: "SFTP session established",
                                   correlation: id)
                await list(preferredInitialPath ?? home)
            } catch {
                // 连接失败：清掉可能残留的目录缓存/预加载，避免下次连上后展示旧连接的内容
                DirectoryCacheCleanup.purge(sessionID: id)
                phase = .failed(error is HostKeyRejected
                    ? "主机密钥校验失败：连接被拒绝"
                    : error.localizedDescription)
                DiagnosticLog.error(.sftp, event: "sftp_connect_failed",
                                    message: "SFTP session failed",
                                    errorCode: TerminalSession.diagnosticErrorCode(for: error),
                                    correlation: id)
            }
        }
    }

    func disconnect() {
        userClosed = true
        operationTask?.cancel()
        operationTask = nil
        listTask?.cancel()
        listTask = nil
        pendingListPath = nil
        activeListPath = nil
        pendingForceRefresh = false
        listing = false
        isShowingStaleDirectory = false
        // 缓存与预加载属于数据层：断线即清理，绝不让旧会话数据污染下一次连接
        DirectoryCacheCleanup.purge(sessionID: id)
        Task { await self.performDisconnectClose() }
        phase = .closed
        DiagnosticLog.info(.sftp, event: "sftp_disconnected_by_user",
                           message: "SFTP session closed by user",
                           correlation: id)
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
        for bridge in proxyBridges {
            bridge.stop()
        }
        proxyBridges = []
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
        list(path, forceRefresh: false)
    }

    /// 打开目录。缓存优先（Phase 3）：
    ///  - 有效缓存：立即展示，不发网络请求；
    ///  - 过期缓存：先展示旧内容，再后台刷新（不闪屏、不把旧内容当最新数据）；
    ///  - 未命中：走原有远端加载流程，成功后写入缓存。
    func list(_ path: String, forceRefresh: Bool) {
        guard !userClosed else { return }
        let resolvedRequest = (path == "." && homePath != nil) ? homePath! : path
        let canonical = RemotePathCanonicalizer.canonical(resolvedRequest)
        // D-9：不再「正在列举就丢弃本次请求」。策略是**最新请求优先**：
        //  - 同目录重复刷新合并到在途请求里（不产生额外往返）；
        //  - 跨目录切换排队，旧请求的结果不会覆盖新目录（按请求号判定）。
        if !forceRefresh, listing, canonical == activeListPath { return }
        pendingListPath = canonical
        if forceRefresh { pendingForceRefresh = true }
        listingRequestID += 1
        startListingIfIdle()
    }

    private func startListingIfIdle() {
        guard !listing, let requested = pendingListPath else { return }
        pendingListPath = nil
        let forceRefresh = pendingForceRefresh
        pendingForceRefresh = false
        listing = true
        statusMessage = nil
        activeListPath = requested
        let requestID = listingRequestID
        let startedAt = ContinuousClock.now
        let sessionID = id
        let generation = connectionGeneration

        if !forceRefresh {
            switch RemoteDirectoryCache.shared.lookup(sessionID: sessionID, path: requested) {
            case .fresh(let snapshot):
                if requestID == listingRequestID {
                    currentPath = snapshot.path
                    entries = snapshot.entries
                    isShowingStaleDirectory = false
                    scheduleVisiblePrefetch(path: snapshot.path, entries: snapshot.entries)
                }
                noteDirectoryApplied(kind: .cacheHit, path: snapshot.path, startedAt: startedAt)
                finishListing()
                return

            case .stale(let snapshot):
                // 先展示缓存，再后台刷新；失败时保留旧内容并如实提示
                if requestID == listingRequestID {
                    currentPath = snapshot.path
                    entries = snapshot.entries
                    isShowingStaleDirectory = true
                }
                noteDirectoryApplied(kind: .cacheStale, path: snapshot.path, startedAt: startedAt)
                listTask = Task { [weak self] in
                    guard let self else { return }
                    defer { self.finishListing() }
                    do {
                        let result = try await self.loadDirectoryFromRemote(requested)
                        // 会话身份校验：旧连接/已断线的结果绝不能写回当前页面
                        guard generation == self.connectionGeneration, self.phase == .connected else { return }
                        RemoteDirectoryCache.shared.store(sessionID: sessionID,
                                                          path: result.resolvedPath,
                                                          entries: result.entries,
                                                          token: result.writeToken)
                        self.noteDirectoryApplied(kind: .staleRevalidated,
                                                  path: result.resolvedPath,
                                                  startedAt: startedAt)
                        guard requestID == self.listingRequestID else { return }
                        self.currentPath = result.resolvedPath
                        self.entries = result.entries
                        self.isShowingStaleDirectory = false
                        self.scheduleVisiblePrefetch(path: result.resolvedPath, entries: result.entries)
                    } catch {
                        guard requestID == self.listingRequestID else { return }
                        // 后台刷新失败：旧缓存继续展示，明确标记失败状态，可手动重试
                        self.isShowingStaleDirectory = true
                        self.statusMessage = "后台刷新失败，当前显示的是缓存内容：\(error.localizedDescription)"
                        RemoteDirectoryCache.shared.recordFailure()
                    }
                }
                return

            case .miss:
                break
            }
        }

        listTask = Task { [weak self] in
            guard let self else { return }
            defer { self.finishListing() }
            do {
                let result = try await self.loadDirectoryFromRemote(requested)
                guard generation == self.connectionGeneration, self.phase == .connected else { return }
                RemoteDirectoryCache.shared.store(sessionID: sessionID,
                                                  path: result.resolvedPath,
                                                  entries: result.entries,
                                                  token: result.writeToken)
                self.noteDirectoryApplied(kind: .network,
                                          path: result.resolvedPath,
                                          startedAt: startedAt)
                // 只有最新一次请求可以落到 UI 上：旧请求晚到也不能覆盖新目录
                guard requestID == self.listingRequestID else { return }
                self.currentPath = result.resolvedPath
                self.entries = result.entries
                self.isShowingStaleDirectory = false
                self.scheduleVisiblePrefetch(path: result.resolvedPath, entries: result.entries)
            } catch {
                guard requestID == self.listingRequestID else { return }
                self.statusMessage = "读取目录失败：\(error.localizedDescription)"
                RemoteDirectoryCache.shared.recordFailure()
            }
        }
    }

    private func finishListing() {
        listing = false
        activeListPath = nil
        startListingIfIdle()
    }

    func refresh() {
        // 手动刷新：强制重新读取远端（跳过缓存），旧内容保留到新结果到达
        list(currentPath, forceRefresh: true)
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

    // MARK: - 预加载与缓存联动（TF-SFTP-DIRECTORY-PREFETCH）

    /// 远端列目录（用户请求走统一调度器：与同键在途预加载合并，避免重复往返）
    private func loadDirectoryFromRemote(_ path: String) async throws -> DirectoryListingResult {
        try await DirectoryPrefetchScheduler.shared.fetch(self, path: path, priority: .user)
    }

    /// 当前目录展示完成后，预加载可见区域内的子文件夹（不递归孙级）。
    /// 有效缓存由调度器直接跳过，不会重复请求。
    private func scheduleVisiblePrefetch(path: String, entries: [RemoteEntry]) {
        guard phase == .connected, !userClosed else { return }
        let limit = Self.visiblePrefetchLimit
        var scheduled = 0
        for entry in entries where entry.isDirectory {
            guard scheduled < limit else { break }
            scheduled += 1
            DirectoryPrefetchScheduler.shared.prefetch(self,
                                                       path: entry.absolutePath,
                                                       priority: .visible)
        }
    }

    /// 悬停/键盘选中文件夹时的意图预加载（防抖由调度器统一处理）
    func prefetchIntent(_ entry: RemoteEntry) {
        guard entry.isDirectory, phase == .connected, !userClosed else { return }
        DirectoryPrefetchScheduler.shared.scheduleIntent(self, path: entry.absolutePath)
    }

    /// 单目录缓存失效：同时取消该目录尚未开始的预加载，避免旧结果回填
    private func invalidateDirectory(_ path: String) {
        let canonical = RemotePathCanonicalizer.canonical(path)
        RemoteDirectoryCache.shared.invalidate(sessionID: id, path: canonical)
        DirectoryPrefetchScheduler.shared.cancel(self, path: canonical)
    }

    /// 目录子树失效（删除/重命名文件夹）
    private func invalidateDirectorySubtree(_ path: String) {
        let canonical = RemotePathCanonicalizer.canonical(path)
        RemoteDirectoryCache.shared.invalidateSubtree(sessionID: id, path: canonical)
        DirectoryPrefetchScheduler.shared.cancel(self, path: canonical)
    }

    /// 外部已确认远端目录发生变化（如 remoteToRemote 的目标端写入）时失效缓存。
    /// 只处理数据层，不改变当前页面展示，也不取消任何真实传输任务。
    func invalidateRemoteDirectoryCache(_ path: String, includeSubtree: Bool = false) {
        if includeSubtree {
            invalidateDirectorySubtree(path)
        } else {
            invalidateDirectory(path)
        }
    }

    private func elapsedSeconds(since start: ContinuousClock.Instant) -> TimeInterval {
        let duration = ContinuousClock.now - start
        return Double(duration.components.seconds)
            + Double(duration.components.attoseconds) / 1_000_000_000_000_000_000
    }

    /// 记录一次目录展示（全局缓存指标 + 本会话耗时日志）
    private func noteDirectoryApplied(kind: DirectoryLoadKind,
                                      path: String,
                                      startedAt: ContinuousClock.Instant) {
        let seconds = elapsedSeconds(since: startedAt)
        RemoteDirectoryCache.shared.recordLoad(kind: kind, latency: seconds)
        directoryLoadTimings.append(DirectoryLoadTiming(path: path, kind: kind, seconds: seconds))
        if directoryLoadTimings.count > 256 {
            directoryLoadTimings.removeFirst(directoryLoadTimings.count - 256)
        }
        // 目录读取结果：只记录来源与耗时，不记录完整远端路径
        let source: String
        switch kind {
        case .cacheHit: source = "cache_hit"
        case .cacheStale: source = "cache_stale"
        case .network: source = "network"
        case .staleRevalidated: source = "stale_revalidated"
        }
        DiagnosticLog.info(.sftp, event: "sftp_directory_listed",
                           message: "Directory listing completed",
                           correlation: id,
                           fields: [.publicValue("listing_source", source),
                                    .count("entries", entries.count),
                                    .duration("duration", milliseconds: Int(seconds * 1000))])
    }

    /// 单次目录展示最多预加载多少个子文件夹（近似「可见区域」；
    /// 精确视口未接线，按展示顺序取前 N 个，见已知限制）
    private static let visiblePrefetchLimit = 8

    /// 写操作统一前置校验：断开/已关闭的会话不再接受新的远端变更请求。
    /// 返回 false 时已经写入可读的原因，调用方无需重复提示。
    @discardableResult
    private func requireWritableSession() -> Bool {
        guard phase == .connected, !userClosed else {
            statusMessage = phase == .connected
                ? "会话已关闭，操作未执行"
                : "当前未连接，操作未执行（请先重新连接）"
            return false
        }
        return true
    }

    func makeDirectory(named name: String, in parent: String? = nil) {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        guard requireWritableSession() else { return }
        let target = joinPath(parent ?? currentPath, clean)
        operationTask = Task {
            do {
                try await performMkdir(target)
                DiagnosticLog.info(.sftp, event: "sftp_directory_created",
                                   message: "Remote directory created",
                                   correlation: self.id)
                invalidateDirectory(parent ?? currentPath)
                await refresh()
            } catch {
                DiagnosticLog.error(.sftp, event: "sftp_directory_create_failed",
                                    message: "Remote directory creation failed",
                                    errorCode: "operation_failed",
                                    correlation: self.id)
                statusMessage = "新建文件夹失败：\(error.localizedDescription)"
            }
        }
    }

    /// 新建空文件（右键「新建文件」）
    func createFile(named name: String, in parent: String? = nil) {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        guard requireWritableSession() else { return }
        let target = joinPath(parent ?? currentPath, clean)
        operationTask = Task {
            do {
                try await performCreateFile(target)
                DiagnosticLog.info(.sftp, event: "sftp_file_created",
                                   message: "Remote file created",
                                   correlation: self.id)
                invalidateDirectory(parent ?? currentPath)
                await refresh()
            } catch {
                DiagnosticLog.error(.sftp, event: "sftp_file_create_failed",
                                    message: "Remote file creation failed",
                                    errorCode: "operation_failed",
                                    correlation: self.id)
                statusMessage = "新建文件失败：\(error.localizedDescription)"
            }
        }
    }

    func delete(_ entries: [RemoteEntry]) {
        guard !entries.isEmpty else { return }
        guard requireWritableSession() else { return }
        operationTask = Task {
            for entry in entries {
                do {
                    try await performDelete(entry)
                    DiagnosticLog.info(.sftp, event: "sftp_delete_completed",
                                       message: "Remote item deleted",
                                       correlation: self.id,
                                       fields: [.publicValue("is_directory",
                                                             entry.isDirectory ? "true" : "false")])
                    // 父目录内容变化；目录子树缓存一并失效（Phase 4）
                    invalidateDirectory(RemotePathCanonicalizer.parent(of: entry.absolutePath))
                    if entry.isDirectory {
                        invalidateDirectorySubtree(entry.absolutePath)
                    }
                } catch {
                    DiagnosticLog.error(.sftp, event: "sftp_delete_failed",
                                        message: "Remote item deletion failed",
                                        errorCode: "operation_failed",
                                        correlation: self.id)
                    statusMessage = "删除 \(entry.name) 失败：\(error.localizedDescription)"
                }
            }
            await refresh()
        }
    }

    func rename(_ entry: RemoteEntry, to newName: String) {
        let clean = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, clean != entry.name else { return }
        guard requireWritableSession() else { return }
        let target = joinPath((entry.absolutePath as NSString).deletingLastPathComponent, clean)
        operationTask = Task {
            do {
                try await performRename(entry.absolutePath, to: target)
                DiagnosticLog.info(.sftp, event: "sftp_rename_completed",
                                   message: "Remote item renamed",
                                   correlation: self.id)
                // 跨目录重命名：源目录与目标目录都要失效
                invalidateDirectory(RemotePathCanonicalizer.parent(of: entry.absolutePath))
                invalidateDirectory(RemotePathCanonicalizer.parent(of: target))
                if entry.isDirectory {
                    invalidateDirectorySubtree(entry.absolutePath)
                    invalidateDirectorySubtree(target)
                }
                await refresh()
            } catch {
                DiagnosticLog.error(.sftp, event: "sftp_rename_failed",
                                    message: "Remote item rename failed",
                                    errorCode: "operation_failed",
                                    correlation: self.id)
                statusMessage = "重命名失败：\(error.localizedDescription)"
            }
        }
    }

    // MARK: - 传输

    /// 上传本地文件/目录到远程目录
    ///
    /// TF-FMTS：统一交给 TransferManager（目录会递归展开为文件任务）；
    /// 任务所有权、取消/暂停/持久化都在 Manager，会话只提供连接与端点原语。
    func upload(local url: URL, to remoteDir: String? = nil,
                origin: TransferOrigin = .unattributed) {
        let targetDir = remoteDir ?? currentPath
        DiagnosticLog.info(.sftp, event: "sftp_upload_requested",
                           message: "Upload requested",
                           correlation: id)
        // D-6：目录枚举在后台执行，入队本身是异步的
        Task { await TransferManager.shared.enqueueUpload(local: url, to: targetDir,
                                                         session: self, origin: origin) }
    }

    /// 下载远程条目到本地目录（目录递归展开）
    func download(_ entries: [RemoteEntry], to localDir: URL,
                  origin: TransferOrigin = .unattributed) {
        DiagnosticLog.info(.sftp, event: "sftp_download_requested",
                           message: "Download requested",
                           correlation: id,
                           fields: [.count("items", entries.count)])
        Task { [weak self] in
            guard let self else { return }
            await TransferManager.shared.enqueueDownload(entries: entries,
                                                         to: localDir,
                                                         session: self,
                                                         origin: origin)
        }
    }

    private func updateJob(_ id: UUID, _ mutate: (inout TransferJob) -> Void) {
        guard let idx = transfers.firstIndex(where: { $0.id == id }) else { return }
        mutate(&transfers[idx])
    }

    /// TF-FMTS：TransferManager → 本会话的只读镜像（ADR-008）。
    /// 旧视图（SFTPBrowserView / TransferQueueBar）继续读 `transfers`，无需同步改造。
    /// 禁止在此之外直接写 `transfers`。
    func applyMirror(_ job: TransferJob) {
        let previousState = transfers.first(where: { $0.id == job.id })?.state
        if let idx = transfers.firstIndex(where: { $0.id == job.id }) {
            transfers[idx] = job
        } else {
            transfers.append(job)
        }
        // 传输进入终态：只有远端实际变化时才失效对应目录缓存（不取消任何真实传输）
        if Self.isRemoteMutationTerminal(job.state), previousState != job.state {
            handleRemoteMutation(job)
        }
        // 滚动清理：终态任务最多保留 200 条，避免长会话内存增长
        if transfers.count > 200 {
            let terminal = transfers.filter(\.isTerminal)
            if terminal.count > 150 {
                let keep = Set(terminal.suffix(150).map(\.id))
                transfers.removeAll { $0.isTerminal && !keep.contains($0.id) }
            }
        }
    }

    /// 缓存一致性终态判定（含 interrupted：退出/断线时可能已写入部分内容）
    private static func isRemoteMutationTerminal(_ state: TransferJob.State) -> Bool {
        switch state {
        case .done, .failed, .cancelled, .interrupted: return true
        default: return false
        }
    }

    /// 传输终止后的远端缓存一致性处理（Phase 4 + TF-SFTP-PREFETCH-CONSISTENCY）。
    /// - 下载/本机复制不改变远端；
    /// - 上传成功一定改变目标目录；上传失败/取消/中断若已写入字节，可能留下临时文件或部分内容；
    /// - 跨主机 remoteToRemote 由 TransferManager 按目标会话分别失效（见 `targetSessions`）。
    private func handleRemoteMutation(_ job: TransferJob) {
        switch job.kind {
        case .upload:
            guard let target = job.targetPath ?? job.remotePath else { return }
            switch job.state {
            case .done:
                invalidateDirectory(RemotePathCanonicalizer.parent(of: target))
            case .failed, .cancelled, .interrupted:
                // 已写入过字节说明远端可能发生实际变化（临时文件/部分内容）
                if job.transferredBytes > 0 {
                    invalidateDirectory(RemotePathCanonicalizer.parent(of: target))
                }
            default:
                break
            }
        case .download, .localCopy, .remoteToRemote:
            break
        }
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
                case .remoteToRemote:
                    throw TransferError.unsupportedOperation("跨主机任务请在传输中心重试（需两端会话）")
                case .localCopy:
                    throw TransferError.unsupportedOperation("本机复制任务请在传输中心重试")
                }
                updateJob(jobID) {
                    $0.state = .done
                    $0.transferredBytes = $0.totalBytes ?? $0.transferredBytes
                    $0.bytesPerSecond = 0
                }
                speedSamples[jobID] = nil
                if job.kind == .upload, let remotePath = job.remotePath {
                    invalidateDirectory(RemotePathCanonicalizer.parent(of: remotePath))
                }
                await refresh()
            } catch {
                updateJob(jobID) { $0.state = .failed(error.localizedDescription); $0.bytesPerSecond = 0 }
                speedSamples[jobID] = nil
            }
        }
    }

    /// 修改权限（Chmod，八进制 mode 如 0o644）
    func setPermissions(_ entry: RemoteEntry, mode: UInt32) {
        guard requireWritableSession() else { return }
        operationTask = Task {
            do {
                try await performChmod(entry.absolutePath, mode: mode)
                // 权限位属于目录列表内容：失效所在目录，避免下次打开读到旧权限
                invalidateDirectory(RemotePathCanonicalizer.parent(of: entry.absolutePath))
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
    /// 文件夹上传：统一交给 TransferManager（P8-G2）。
    ///
    /// 这里**不再保留第二条上传通道**——所有文件夹上传都必须落成传输中心里的任务，
    /// 否则用户会看到「有的任务有进度、有的任务看不见」。压缩/并发择优仍在
    /// `TransferManager.enqueueSmartFolderUpload` 里完成。
    func uploadFolderSmart(local url: URL,
                           to remoteDir: String? = nil,
                           origin: TransferOrigin = .unattributed) {
        let targetDir = remoteDir ?? currentPath
        statusMessage = nil
        Task { [weak self] in
            guard let self else { return }
            await TransferManager.shared.enqueueSmartFolderUpload(local: url,
                                                                  to: targetDir,
                                                                  session: self,
                                                                  origin: origin)
            await self.refresh()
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

    // MARK: - nonisolated 执行域（全部 SSH/SFTP 网络操作）

    nonisolated private func performConnect() async throws -> String {
        let targetHop = SSHHop(config: config, credentials: credentials,
                               hostKeyDecider: hostKeyDecider, proxy: proxyRoute)
        let conn = try await SSHConnectionFactory.connect(target: targetHop, plan: jumpPlan)
        let client = conn.client
        let sftp = try await client.openSFTP()
        sshClient = client
        bastions = conn.bastions
        proxyBridges = conn.bridges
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

    nonisolated private func performCreateFile(_ path: String) async throws {
        guard let sftpClient else { throw SFTPError.connectionClosed }
        let file = try await sftpClient.openFile(filePath: path, flags: [.write, .create])
        try await file.close()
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

    /// 远端执行命令（统一传输的归档解包/校验阶段使用；输出上限 64KB）
    func runShell(_ command: String) async throws -> String {
        try await performExec(command)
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


// MARK: - TF-FMTS 传输端点原语（供 TransferWorker 使用）
//
// 只新增方法，不修改既有 upload/download 实现。动机：
//  - 既有 `performUpload/performDownload` 是「一整趟跑完」，无法在块边界响应取消/暂停；
//  - Worker 需要保持文件句柄打开（每块 open/close 会产生大量往返）。
//
// 线程模型：Citadel 的 `SFTPFile` 内部为 NIO channel + promise map，与 `sftpClient`
// 同属线程安全对象；跨 nonisolated 域传递因此标记 `@unchecked Sendable`。

final class RemoteTransferWriteHandle: @unchecked Sendable {
    private let file: SFTPFile

    init(file: SFTPFile, offset: UInt64) {
        self.file = file
        _ = offset   // 起始偏移由调用方在首块显式传入；句柄本身不维护可变状态
    }

    /// 按显式偏移写入（幂等：同一 offset 重发不会错位）
    func write(_ data: Data, at offset: UInt64) async throws {
        guard !data.isEmpty else { return }
        try await file.write(ByteBuffer(bytes: data), at: offset)
    }

    func close() async throws {
        try await file.close()
    }
}

final class RemoteTransferReadHandle: @unchecked Sendable {
    private let file: SFTPFile

    init(file: SFTPFile) {
        self.file = file
    }

    func read(offset: UInt64, length: UInt32) async throws -> Data {
        let buffer = try await file.read(from: offset, length: length)
        return Data(buffer.readableBytesView)
    }

    func close() async throws {
        try await file.close()
    }
}

extension SFTPSession {

    nonisolated func transferEndpointSize(path: String) async throws -> UInt64? {
        guard let sftpClient else { throw SFTPError.connectionClosed }
        return try await sftpClient.getAttributes(at: path).size
    }

    nonisolated func transferEndpointModified(path: String) async throws -> Date? {
        guard let sftpClient else { throw SFTPError.connectionClosed }
        let attrs = try await sftpClient.getAttributes(at: path)
        return attrs.accessModificationTime?.modificationTime
    }

    nonisolated func transferEndpointExists(path: String) async -> Bool {
        guard let sftpClient else { return false }
        return (try? await sftpClient.getAttributes(at: path)) != nil
    }

    /// 列目录（供下载/跨主机递归展开；不改变会话当前路径）
    nonisolated func transferEndpointList(path: String) async throws -> [RemoteEntry] {
        try await performList(path).1
    }

    nonisolated func transferEndpointOpenRead(path: String) async throws -> RemoteTransferReadHandle {
        guard let sftpClient else { throw SFTPError.connectionClosed }
        let file = try await sftpClient.openFile(filePath: path, flags: [.read])
        return RemoteTransferReadHandle(file: file)
    }

    /// 打开写入句柄：`offset == 0` 时截断重建；否则从 offset 续写（调用方必须先完成恢复校验）
    nonisolated func transferEndpointOpenWrite(path: String,
                                               offset: UInt64) async throws -> RemoteTransferWriteHandle {
        guard let sftpClient else { throw SFTPError.connectionClosed }
        let flags: SFTPOpenFileFlags = offset == 0 ? [.write, .create, .truncate] : [.write]
        let file = try await sftpClient.openFile(filePath: path, flags: flags)
        return RemoteTransferWriteHandle(file: file, offset: offset)
    }

    nonisolated func transferEndpointRemove(path: String) async {
        guard let sftpClient else { return }
        _ = try? await sftpClient.remove(at: path)
    }

    nonisolated func transferEndpointMove(from: String, to: String) async throws {
        guard let sftpClient else { throw SFTPError.connectionClosed }
        try await sftpClient.rename(at: from, to: to)
    }

    /// 读取权限位（Phase 6-D：编辑保存后恢复原权限）
    nonisolated func transferEndpointPermissions(path: String) async -> UInt32? {
        guard let sftpClient else { return nil }
        return (try? await sftpClient.getAttributes(at: path))?.permissions
    }

    /// 设置权限位（失败不致命：编辑内容已保存，权限不一致要提示而不是回滚文件）
    nonisolated func transferEndpointChmod(path: String, mode: UInt32) async throws {
        guard let sftpClient else { throw SFTPError.connectionClosed }
        // Citadel 的 init 只暴露 size / acmodtime，权限位通过属性赋值（flags 由非 nil 自动推导）
        var attributes = SFTPFileAttributes()
        attributes.permissions = mode
        try await sftpClient.setAttributes(at: path, to: attributes)
    }

    /// 创建目录（幂等 + 逐级）：等价于 `mkdir -p`。
    /// 只有「已存在且确实是目录」才忽略，权限/网络/其他服务端错误一律上抛。
    ///
    /// 为什么要逐级：SFTP 的 mkdir 不带 -p，深层目标（a/b/c）在父级缺失时必然失败；
    /// 而上传/中继的任务是并发执行的，不能依赖「父目录任务恰好先跑完」。
    nonisolated func transferEndpointMkdir(path: String) async throws {
        guard let sftpClient else { throw SFTPError.connectionClosed }
        // 同一会话的建目录请求必须串行：并发「检查 + 创建」会在共享父目录上冲突，
        // 服务端判为重复 MKDIR 后可能断连，导致整批目录任务失败。
        try await mkdirGate.run {
            try await createDirectoryTree(sftpClient, path: path)
        }
    }

    /// 逐级建目录（等价 mkdir -p）。
    ///
    /// 双保险顺序：
    ///  1. 先查（存在则直接返回）——对严格服务端避免一次注定失败的 MKDIR；
    ///  2. 建失败后再复查一次——覆盖「检查与创建之间被其他任务抢先建好」的竞态。
    /// 权限/网络/其他错误一律上抛，绝不吞掉后假装成功。
    nonisolated private func createDirectoryTree(_ sftpClient: SFTPClient, path: String) async throws {
        if await isRemoteDirectory(sftpClient, path: path) { return }

        let components = path.split(separator: "/")
            .map(String.init)
            .filter { $0 != "." && $0 != ".." }
        var current = path.hasPrefix("/") ? "" : "."
        var depth = 0

        for name in components {
            current += "/" + name
            depth += 1
            if depth > 64 { throw TransferError.invalidPaths }   // 防御异常深路径
            if await isRemoteDirectory(sftpClient, path: current) { continue }
            do {
                _ = try await sftpClient.createDirectory(atPath: current)
            } catch {
                if await isRemoteDirectory(sftpClient, path: current) { continue }
                throw error
            }
        }
    }

    nonisolated private func isRemoteDirectory(_ client: SFTPClient, path: String) async -> Bool {
        guard let attrs = try? await client.getAttributes(at: path),
              let permissions = attrs.permissions else { return false }
        return permissions & 0o170000 == 0o040000
    }

    /// 递归删除（既有 `performDelete` 只支持空目录）
    nonisolated func transferEndpointRemoveRecursive(path: String, isDirectory: Bool) async {
        guard let sftpClient else { return }
        if isDirectory {
            if let names = try? await sftpClient.listDirectory(atPath: path) {
                for item in names.flatMap(\.components) {
                    guard item.filename != ".", item.filename != ".." else { continue }
                    let child = path.hasSuffix("/") ? path + item.filename : path + "/" + item.filename
                    let childIsDir = (item.attributes.permissions ?? 0) & 0o170000 == 0o040000
                    await transferEndpointRemoveRecursive(path: child, isDirectory: childIsDir)
                }
            }
            _ = try? await sftpClient.rmdir(at: path)
        } else {
            _ = try? await sftpClient.remove(at: path)
        }
    }
}

// MARK: - 目录预加载数据源（TF-SFTP-DIRECTORY-PREFETCH）

extension SFTPSession: DirectoryListingSource {

    var directorySourceID: UUID { id }

    var isDirectorySourceConnected: Bool { phase == .connected && !userClosed }

    /// 探测当前目录写权限（同一路径只探测一次；切目录自动重探）。
    /// 单独一次属性读取，不参与目录列举缓存，避免影响首屏耗时。
    func probeCurrentDirectoryWritability() {
        let path = currentPath
        guard phase == .connected, !userClosed, writabilityProbePath != path else { return }
        writabilityProbePath = path
        currentDirectoryWritable = nil
        Task { [weak self] in
            guard let self else { return }
            let mode = await self.transferEndpointPermissions(path: path)
            guard self.writabilityProbePath == path else { return }
            self.currentDirectoryWritable = mode.map { ($0 & 0o200) != 0 }
        }
    }

    /// 有正在排队/传输中的任务时暂停后台预加载，优先保障用户主动发起的 SFTP 操作
    var allowsDirectoryPrefetch: Bool {
        guard phase == .connected, !userClosed else { return false }
        return !transfers.contains { job in
            switch job.state {
            case .queued, .running, .pausing, .paused: return true
            default: return false
            }
        }
    }

    /// 供统一调度器调用：只做远端读取，不触碰当前目录状态
    func directoryListing(path: String) async throws -> DirectoryListingResult {
        let (resolved, items) = try await performList(path)
        return DirectoryListingResult(resolvedPath: resolved, entries: items)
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

// MARK: - Quick Look 预览下载（P8-E）

extension SFTPSession {

    /// 整文件下载到本地缓存（Quick Look 预览专用）：
    /// - **独立于传输中心**——不产生 TransferJob、不进统一队列（预览是瞬时读，不是传输任务）；
    /// - 256KB 分块读入本地文件，每个块检查取消、回报真实已下载字节；
    /// - 总字节来自远端真实属性（可能为 nil——目录列举未带 size 时如实上报，不伪造总量）；
    /// - 只读远端，绝不改变远程文件内容。
    nonisolated func readFileForPreview(
        _ entry: RemoteEntry,
        to destination: URL,
        progress: @escaping @Sendable (UInt64, UInt64?) -> Void
    ) async throws {
        guard !entry.isDirectory else { throw TransferError.unsupportedOperation("目录不支持文件预览") }
        try await performReadWholeFile(entry.absolutePath,
                                       knownSize: entry.size,
                                       to: destination,
                                       progress: progress)
    }

    nonisolated private func performReadWholeFile(
        _ remotePath: String,
        knownSize: UInt64?,
        to destination: URL,
        progress: @escaping @Sendable (UInt64, UInt64?) -> Void
    ) async throws {
        let sftpClient: SFTPClient
        do {
            guard let client = self.sftpClient else { throw SFTPError.connectionClosed }
            sftpClient = client
        } catch {
            throw QuickLookDownloadError.step("建立连接失败", remotePath, error)
        }
        // 每一步失败都带上可理解的上下文；Citadel 对非 ok/eof 状态码会抛原始
        // SFTPMessage.Status（用户看到的是「错误 1」这类天书），这里统一翻译。
        // stat 失败不直接判死：部分服务器对特殊路径/挂载点拒绝 stat，但 open+read 可用；
        // 此时退化为「按块读直到空数据」，仅在连打开都失败时才把 stat 原因一并报出。
        var statFailure: Error?
        var attrs: SFTPFileAttributes?
        do {
            attrs = try await sftpClient.getAttributes(at: remotePath)
        } catch {
            statFailure = error
            QuickLookDiagnostics.log(
                "read.statFailed path=\(remotePath) error=\(QuickLookDiagnostics.describe(error))")
        }
        let total = attrs?.size ?? knownSize
        // 单次读取上限 32KB：OpenSSH sftp-server 默认单包上限约 32KB，
        // 更大的 read 请求会导致服务端响应无法编码（实测 NIO SSH 服务端直接挂起）；
        // 与 performDownload 同一约束
        let chunkSize: UInt32 = 32 * 1024

        FileManager.default.createFile(atPath: destination.path, contents: nil)
        let handle = try FileHandle(forWritingTo: destination)
        defer { try? handle.close() }

        let file: SFTPFile
        do {
            file = try await sftpClient.openFile(filePath: remotePath, flags: [.read])
        } catch {
            // stat 也失败时，把 stat 的原始原因附在后面（更接近真因，如「文件不存在」）
            if let statFailure {
                throw QuickLookDownloadError.step(
                    "打开远程文件失败（读取属性也失败）", remotePath, statFailure)
            }
            throw QuickLookDownloadError.step("打开远程文件失败", remotePath, error)
        }
        do {
            var offset: UInt64 = 0
            while !Task.isCancelled {
                // 按 stat 出的真实大小截取每次读取长度：绝不向服务器发起越过 EOF 的读，
                // 规避部分 SFTP 实现对 EOF 读返回 FAILURE 等非标准状态的问题
                if let total, offset >= total { break }
                let requestLength: UInt32
                if let total {
                    requestLength = UInt32(min(UInt64(chunkSize), total - offset))
                } else {
                    requestLength = chunkSize
                }
                let buffer: ByteBuffer
                do {
                    buffer = try await file.read(from: offset, length: requestLength)
                } catch {
                    // size 未知时只能边界试探：EOF 状态（部分实现直接报错）视为正常结束，
                    // 其余错误如实上抛
                    if total == nil, error.isSFTPStatusEOF { break }
                    throw QuickLookDownloadError.step("读取文件内容失败", remotePath, error)
                }
                let bytes = buffer.readableBytesView
                if bytes.isEmpty { break }
                try handle.write(contentsOf: Data(bytes))
                offset += UInt64(bytes.count)
                progress(offset, total)
                // 注意：**不能**把「本次读到的字节少于请求长度」当作读完——
                // SFTP 允许服务端返回短读（部分实现的单包上限远小于 32KB），
                // 按短读收尾会把文件截断，Quick Look 只会给出「文件损坏/无法预览」。
                // 结束条件只有两种：已读满 stat 出的总长度，或收到空数据/EOF。
            }
            try await file.close()
            guard !Task.isCancelled else { throw CancellationError() }
        } catch let error as QuickLookDownloadError {
            try? await file.close()
            throw error
        } catch {
            try? await file.close()
            throw QuickLookDownloadError.step("读取文件内容失败", remotePath, error)
        }
    }
}

// MARK: - 预览下载错误（可读文案 + 原始状态码翻译）

enum QuickLookDownloadError: LocalizedError {
    /// 某一步失败：步骤名 + 远程路径 + 原始错误（含状态码翻译）
    case step(String, String, Error)

    var errorDescription: String? {
        guard case .step(let stage, let path, let underlying) = self else { return nil }
        let file = (path as NSString).lastPathComponent
        return "\(stage)（\(file)）：\(readable(underlying))"
    }

    /// 原始错误 → 可读文案；Citadel 的 SFTPMessage.Status 直接抛出时逐码翻译，
    /// 其余保留原描述并补上 domain/code（本地化描述里「错误 N」是桥接代码，
    /// 只有 code 能定位真实原因；完整现场另见 QuickLookDiagnostics 日志）
    private func readable(_ error: Error) -> String {
        if let status = error as? SFTPMessage.Status {
            switch status.errorCode {
            case .eof: return "服务器意外返回 EOF（状态码 1）"
            case .noSuchFile: return "文件不存在（可能已被删除或路径已变化，请刷新后重试）"
            case .permissionDenied: return "权限不足（当前账号无读取权限）"
            case .failure: return "服务器拒绝操作（状态码 4）"
            case .badMessage: return "协议错误（服务器无法解析请求）"
            case .unsupportedOperation: return "服务器不支持该操作"
            default: break
            }
            if !status.message.isEmpty { return status.message }
            return "SFTP 状态 \(status.errorCode.rawValue)"
        }
        let ns = error as NSError
        return "\(error.localizedDescription)（\(ns.domain) \(ns.code)）"
    }
}

private extension Error {
    /// size 未知时的边界试探：部分 SFTP 实现对越过 EOF 的读直接报错而非返回空数据
    var isSFTPStatusEOF: Bool {
        (self as? SFTPMessage.Status)?.errorCode == .eof
    }
}
