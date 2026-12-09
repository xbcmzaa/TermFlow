import Foundation
import AppKit
import UniformTypeIdentifiers

// MARK: - 拖出到 Finder（TF-FMTS Phase 6-C）
//
// 约束：**不允许绕过任务队列**。拖出不是「悄悄起一条直连下载」，而是
//  enqueueDownload → 等任务终态 → 把暂存文件交给 Finder 复制。
// 因此拖出过程在传输中心里是可见的：能看进度、能取消、失败有明确错误。
//
// 为什么需要暂存：Finder 期望拖放结束时拿到一个已存在的本地文件/目录。
// 我们把远端内容先落到 Caches/TermFlow/drag-out/<uuid>/<name>，再把该 URL 交出，
// Finder 自行复制到用户落点。
//
// 目录：以 `public.folder` 类型交出暂存目录，Finder 会整棵复制；
// 内部展开仍由 TransferManager 的目录递归负责（含空目录）。

@MainActor
final class RemoteDragOutService {

    static let shared = RemoteDragOutService()

    private let fm = FileManager.default
    /// 拖出暂存保留时长：Finder 复制完成后我们无从得知，只能在下次启动时清理旧目录
    private let staleInterval: TimeInterval = 24 * 60 * 60

    private var stagingRoot: URL? {
        guard let base = fm.urls(for: .cachesDirectory, in: .userDomainMask).first else { return nil }
        return base.appendingPathComponent("TermFlow/drag-out", isDirectory: true)
    }

    /// 把远端条目物化成本地 URL（必要时入队并等待）
    /// - 已存在相同内容的暂存（同一会话/路径/大小/时间）直接复用，避免重复下载
    /// - Parameter operation: 拖拽生命周期（用户取消拖拽时撤销已提交的任务，D-8）
    /// - Parameter manager: 传输管理器；默认全局单例，测试可注入独立实例
    func materialize(entry: RemoteEntry,
                     session: SFTPSession,
                     operation: DragOutOperation? = nil,
                     manager: TransferManager = .shared,
                     origin: TransferOrigin = .unattributed) async throws -> URL {
        guard let root = stagingRoot else { throw DragOutError.stagingUnavailable }
        // 连接已关闭：不给「等一下也许会好」的错觉，直接明确失败（D6）
        if session.phase == .closed { throw DragOutError.connectionClosed }
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        pruneStale(root)

        let container = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: container, withIntermediateDirectories: true)
        operation?.stagingContainer = container

        // 目录先做一次枚举探测：TransferManager 的展开对「列举失败」是静默容错的，
        // 若不先探一次，用户会得到一个**空的**目录却没有任何错误提示。
        if entry.isDirectory {
            do {
                _ = try await session.transferEndpointList(path: entry.absolutePath)
            } catch {
                try? fm.removeItem(at: container)
                throw DragOutError.enumerationFailed(entry.absolutePath,
                                                     (error as NSError).localizedDescription)
            }
        }

        let ids = await manager.enqueueDownload(entry: entry,
                                                to: container,
                                                session: session,
                                                origin: origin)
        guard let first = ids.first else {
            try? fm.removeItem(at: container)
            throw DragOutError.enqueueFailed
        }
        FileDragOutDiagnostics.log("materialize.enqueue name=\(entry.name) dir=\(entry.isDirectory) jobs=\(ids.count)")
        // 入队后立刻登记：如果拖拽在此刻已被取消，操作会马上撤掉这些任务
        operation?.attach(ids)
        if operation?.isCancelled == true {
            try? fm.removeItem(at: container)
            throw DragOutError.cancelled
        }

        // 目录会展开成多个任务：必须等**全部**终态，
        // 只等第一个会在「枚举顺序恰好先跑别的子项」时交出半成品目录。
        var firstFailure: Error?
        for id in ids {
            guard let state = await waitForTerminal(id, operation: operation, manager: manager) else {
                try? fm.removeItem(at: container)
                throw DragOutError.cancelled
            }
            switch state {
            case .done:
                continue
            case .cancelled:
                try? fm.removeItem(at: container)
                throw DragOutError.cancelled
            case .failed(let message):
                firstFailure = firstFailure ?? DragOutError.transferFailed(message)
            default:
                firstFailure = firstFailure ?? DragOutError.transferFailed("任务未正常结束（\(state.label)）")
            }
        }
        if let firstFailure {
            FileDragOutDiagnostics.log("materialize.failed name=\(entry.name) \(firstFailure.localizedDescription)")
            // 失败/超时可能是「任务还在跑但我们不等了」：先撤掉再删暂存目录，
            // 否则会出现「一边删目录、一边往里写」的竞态，留下写了一半的残骸。
            for id in ids { manager.cancel(id) }
            try? fm.removeItem(at: container)
            throw firstFailure
        }
        _ = first

        let target = container.appendingPathComponent(TransferManager.safeLocalComponent(entry.name))
        guard fm.fileExists(atPath: target.path) else {
            try? fm.removeItem(at: container)
            throw DragOutError.missingOutput(entry.name)
        }
        return target
    }

    /// 等待终态；拖拽被取消时立即返回 nil（并撤销任务）
    private func waitForTerminal(_ id: UUID,
                                 operation: DragOutOperation?,
                                 manager: TransferManager,
                                 timeout: TimeInterval = 15 * 60) async -> TransferJob.State? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if operation?.isCancelled == true { return nil }
            guard let job = manager.job(id) else { return nil }
            if job.isTerminal { return job.state }
            try? await Task.sleep(for: .milliseconds(40))
        }
        return manager.job(id)?.state
    }

    /// 清理超过保留期的暂存目录（避免 Caches 无限增长）
    private func pruneStale(_ root: URL) {
        let keys: [URLResourceKey] = [.contentModificationDateKey]
        guard let children = try? fm.contentsOfDirectory(at: root,
                                                         includingPropertiesForKeys: keys,
                                                         options: [.skipsHiddenFiles]) else { return }
        let deadline = Date().addingTimeInterval(-staleInterval)
        for child in children {
            let modified = (try? child.resourceValues(forKeys: Set(keys)))?.contentModificationDate
            if let modified, modified < deadline {
                try? fm.removeItem(at: child)
            }
        }
    }

    /// 条目的 UTType（目录 → public.folder，无扩展名 → public.data）
    static func contentType(for name: String, isDirectory: Bool) -> UTType {
        if isDirectory { return .folder }
        let ext = (name as NSString).pathExtension
        if !ext.isEmpty, let type = UTType(filenameExtension: ext) { return type }
        return .data
    }
    enum DragOutError: LocalizedError {
        case stagingUnavailable
        case enqueueFailed
        case timeout
        case cancelled
        case connectionClosed
        case enumerationFailed(String, String)
        case transferFailed(String)
        case missingOutput(String)

        var errorDescription: String? {
            switch self {
            case .stagingUnavailable: return "无法创建本地暂存目录"
            case .enqueueFailed: return "未能加入传输队列（应用可能正在退出）"
            case .timeout: return "拖出超时（15 分钟未完成），请在传输中心查看"
            case .cancelled: return "拖出已取消"
            case .connectionClosed: return "连接已断开，无法交付该文件"
            case .enumerationFailed(let path, let message):
                return "目录无法读取（\(path)）：\(message)"
            case .transferFailed(let message): return "拖出失败：\(message)"
            case .missingOutput(let name): return "下载完成但没有找到 \(name)"
            }
        }
    }
}

// MARK: - 拖拽生命周期（D-8）

/// 一次拖出操作的边界：只撤销**本次拖拽**提交的任务，不影响其他来源的任务。
@MainActor
final class DragOutOperation {

    /// 撤销任务时使用的管理器：必须与入队时一致，否则会去撤销另一个队列里的任务
    let manager: TransferManager

    private(set) var isCancelled = false
    private(set) var jobIDs: [UUID] = []
    /// 暂存目录（取消时一并清理，避免 Caches 里留半截目录）
    var stagingContainer: URL?

    init(manager: TransferManager = .shared) {
        self.manager = manager
    }

    func attach(_ ids: [UUID]) {
        jobIDs = ids
        if isCancelled { cancelJobs() }
    }

    /// 用户放弃拖拽：撤销已提交的任务，并清理暂存
    func cancel() {
        guard !isCancelled else { return }
        isCancelled = true
        cancelJobs()
        if let stagingContainer {
            try? FileManager.default.removeItem(at: stagingContainer)
        }
    }

    private func cancelJobs() {
        for id in jobIDs {
            manager.cancel(id)
        }
    }
}

// MARK: - 文件承诺（NSFilePromiseProvider）
//
// 为什么不用 NSItemProvider.registerFileRepresentation：
// NSItemProvider 只适合「一次拖一个条目」（SwiftUI `.onDrag` 的形态）；
// 而 Finder 的多条目落盘要求 pasteboard 上有 N 个条目 —— 公开 API 里只有
// NSFilePromiseProvider 能作为 NSDraggingItem 的 writer 且被 Finder 识别为文件，
// 并且它的 `fileType` 明确允许 public.folder，目录交付因此是官方支持的形态。
//
// 取舍（诚实记录）：
// - 承诺协议**没有**逐字节进度与取消回调；进度改由传输中心的真实任务承载，
//   Finder 侧取消 = 目标不再请求写入（我们就不开始下载），不会白下载。
// - delegate 是 weak：承诺对象必须由我们保活到写入结束，这里用 `userInfo`
//   反向持有（provider 由 AppKit 拖动会话/目标持有），写入完成后立刻解开。

@MainActor
final class RemoteFilePromise: NSObject, NSFilePromiseProviderDelegate {

    let entry: RemoteEntry
    let session: SFTPSession
    private let batch: FileDragBatch?
    /// 起拖瞬间冻结的归属快照（P8-G）：拖动中切目录/换连接都不改来源
    private let origin: TransferOrigin
    let provider: NSFilePromiseProvider
    /// 写入请求所在队列：串行，避免同一拖拽的 N 个条目同时打满 SFTP 连接
    private let queue: OperationQueue
    /// 进行中的下载操作（应用内取消时撤销任务并清理暂存）
    private(set) var operation: DragOutOperation?
    /// 本次交付用过的暂存容器（`release()` 会清空 `operation`，但容器路径要留得住：
    /// 交付结束后用它核对「有没有留下空容器」，也是诊断日志的定位依据）
    private(set) var lastStagingContainer: URL?

    init(entry: RemoteEntry, session: SFTPSession, batch: FileDragBatch?,
         origin: TransferOrigin = .unattributed) {
        self.entry = entry
        self.session = session
        self.batch = batch
        self.origin = origin
        let type = RemoteDragOutService.contentType(for: entry.name, isDirectory: entry.isDirectory)
        // 先把 provider 与 queue 备好，再 super.init() 之后挂 delegate
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        queue.qualityOfService = .userInitiated
        self.queue = queue
        self.provider = NSFilePromiseProvider()
        super.init()
        provider.fileType = type.identifier
        provider.delegate = self
        provider.userInfo = self      // 保活（delegate 为弱引用）；写入完成后解开
    }

    /// 应用内放弃拖拽：还没开始下载就什么都不用撤；已开始则撤销任务
    func cancel() {
        operation?.cancel()
    }

    // MARK: NSFilePromiseProviderDelegate

    func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider,
                             fileNameForType fileType: String) -> String {
        entry.name
    }

    func operationQueue(for filePromiseProvider: NSFilePromiseProvider) -> OperationQueue {
        queue
    }

    /// 由 AppKit 在 promiseOperationQueue 上调用（非主线程）
    nonisolated func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider,
                                         writePromiseTo url: URL,
                                         completionHandler: @escaping @Sendable (Error?) -> Void) {
        Task { @MainActor in
            await self.write(to: url, completion: completionHandler)
        }
    }

    // MARK: 写入

    private func write(to destination: URL,
                       completion: @escaping @Sendable (Error?) -> Void) async {
        // 拖动已经被放弃（Esc / 目标拒绝）之后才迟到的写入请求：直接拒绝。
        // 关键点：这里**不能**继续下载 —— 否则用户按了 Esc，传输中心里却还在跑，
        // 就是一条没人看见的后台任务。放弃时 promise.cancel() 只能撤已提交的任务，
        // 撤不到「还没开始的这一次」，因此必须在这里补一道门。
        if batch?.isAbandoned == true {
            FileDragOutDiagnostics.log("promise.reject name=\(entry.name) 拖动已取消")
            batch?.markFailed(entry.id, "拖动已取消")
            release()
            completion(RemoteDragOutService.DragOutError.cancelled)
            return
        }
        // 目标**真的**请求了这一项，从这里开始计数与下载
        batch?.markLoading(entry.id)
        let operation = DragOutOperation()
        self.operation = operation
        do {
            let staged = try await RemoteDragOutService.shared.materialize(entry: entry,
                                                                          session: session,
                                                                          operation: operation,
                                                                          origin: origin)
            lastStagingContainer = operation.stagingContainer
            // 交付完成后暂存容器（Caches/TermFlow/drag-out/<uuid>）就没用了：
            // 成功时文件已被 move 到 Finder 目标，失败时也不该留着半成品。
            // 这样正常路径下不会在 Caches 里堆空目录，只剩异常退出的情况交给 24h 清理。
            defer { try? FileManager.default.removeItem(at: staged.deletingLastPathComponent()) }
            try Self.deliver(staged, to: destination)
            batch?.markDone(entry.id)
            release()
            completion(nil)
        } catch {
            batch?.markFailed(entry.id, error.localizedDescription)
            release()
            completion(error)
        }
    }

    /// 暂存 → 承诺目标目录。
    ///
    /// 目标不存在时走原子移动（同卷零拷贝，跨卷退化复制）。
    /// 目标**已存在**时不能用「先删再移」：删除成功、移动失败（跨卷/权限/磁盘满）
    /// 就会把用户原有的文件弄丢，而 Finder 那边只会显示一个失败。
    /// 这里改用 `replaceItemAt` —— 失败时原文件保持完好，只有全部写成功才替换。
    /// 冲突策略（保留两者 / 替换 / 停止）由 Finder 在拖放之前问用户，
    /// 传进来的 `destination` 就是用户已经确认过的最终路径，我们不再自作主张改名。
    nonisolated static func deliver(_ staged: URL, to destination: URL) throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: destination.path) else {
            do {
                try fm.moveItem(at: staged, to: destination)
            } catch {
                // 跨卷 / 权限：退回复制（复制失败会抛出，绝不留下「半截也算成功」）
                try fm.copyItem(at: staged, to: destination)
                try? fm.removeItem(at: staged)
            }
            return
        }
        do {
            _ = try fm.replaceItemAt(destination, withItemAt: staged)
            return
        } catch {
            // 跨卷时 replaceItemAt 无法直接搬移：先复制到目标同目录的临时名，再做原子替换。
            // 这一步失败只清临时副本，原文件与暂存文件都保留，用户可以重试。
            let scratch = destination.deletingLastPathComponent()
                .appendingPathComponent(".termflow-drag-\(UUID().uuidString.prefix(8)).tmp")
            try fm.copyItem(at: staged, to: scratch)
            do {
                _ = try fm.replaceItemAt(destination, withItemAt: scratch)
                try? fm.removeItem(at: staged)
            } catch {
                try? fm.removeItem(at: scratch)
                throw error
            }
        }
    }

    private func release() {
        provider.userInfo = nil       // 解开 provider ↔ delegate 的循环引用
        operation = nil
    }
}

// MARK: - 拖出条目工厂

enum RemoteDragProvider {

    /// 远程条目 → 一个 Finder 可交付的拖动条目（每项一个 pasteboard item）
    @MainActor
    static func make(entry: RemoteEntry,
                     session: SFTPSession,
                     batch: FileDragBatch?,
                     origin: TransferOrigin = .unattributed) -> FileDragItem {
        let promise = RemoteFilePromise(entry: entry, session: session, batch: batch, origin: origin)
        return FileDragItem(id: entry.id,
                            name: entry.name,
                            isDirectory: entry.isDirectory,
                            writer: promise.provider,
                            promise: promise)
    }
}
