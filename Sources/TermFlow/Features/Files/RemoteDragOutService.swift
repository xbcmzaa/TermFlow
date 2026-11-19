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
                     manager: TransferManager = .shared) async throws -> URL {
        guard let root = stagingRoot else { throw DragOutError.stagingUnavailable }
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        pruneStale(root)

        let container = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: container, withIntermediateDirectories: true)
        operation?.stagingContainer = container

        let ids = await manager.enqueueDownload(entry: entry,
                                                to: container,
                                                session: session)
        guard let first = ids.first else { throw DragOutError.enqueueFailed }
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
            try? fm.removeItem(at: container)
            throw firstFailure
        }
        _ = first

        let target = container.appendingPathComponent(entry.name)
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

    /// 构造 Finder 可接受的拖拽提供者：文件/目录都以「文件表示」交出，
    /// 内容在落点时经队列下载后复制。
    ///
    /// 返回值里的 `Progress` 会交给系统：用户在 Finder 侧取消拖拽时，系统调
    /// `cancel()`，我们据此撤销已经提交的任务（D-8）——不能出现「Finder 已放弃、
    /// 后台还在闷头下载一堆文件」而界面无感知的情况。
    func itemProvider(entry: RemoteEntry,
                      session: SFTPSession) -> NSItemProvider {
        let provider = NSItemProvider()
        let operation = DragOutOperation()
        let progress = Progress(totalUnitCount: 1)
        progress.cancellationHandler = { [weak operation] in
            Task { @MainActor in operation?.cancel() }
        }
        let type = entry.isDirectory ? UTType.folder : contentType(for: entry.name)
        provider.suggestedName = entry.name
        provider.registerFileRepresentation(forTypeIdentifier: type.identifier,
                                           fileOptions: [],
                                           visibility: .all) { [weak self] completion in
            Task { @MainActor in
                guard let self else {
                    completion(nil, false, DragOutError.stagingUnavailable)
                    return
                }
                do {
                    let url = try await self.materialize(entry: entry,
                                                          session: session,
                                                          operation: operation)
                    completion(url, false, nil)
                } catch {
                    completion(nil, false, error)
                }
            }
            return progress
        }
        return provider
    }

    private func contentType(for name: String) -> UTType {
        let ext = (name as NSString).pathExtension
        if !ext.isEmpty, let type = UTType(filenameExtension: ext) {
            return type
        }
        return .data
    }

    enum DragOutError: LocalizedError {
        case stagingUnavailable
        case enqueueFailed
        case timeout
        case cancelled
        case transferFailed(String)
        case missingOutput(String)

        var errorDescription: String? {
            switch self {
            case .stagingUnavailable: return "无法创建本地暂存目录"
            case .enqueueFailed: return "未能加入传输队列"
            case .timeout: return "拖出超时（15 分钟未完成），请在传输中心查看"
            case .cancelled: return "拖出已取消"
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

// MARK: - 组合拖拽提供者

enum RemoteDragProvider {

    /// 同时注册「应用内自定义类型」与「Finder 文件表示」：
    /// - 拖到本地面板/另一远程面板：走自定义类型（支持整批、原地入队）
    /// - 拖到 Finder：走文件表示（经 TransferManager 下载后交出暂存 URL）
    ///
    /// 已知限制：一次拖拽只有一个 NSItemProvider，Finder 侧因此只接收到主条目；
    /// 多选批量拖出请使用右键「下载选中 N 项」（会拆成独立任务）。
    @MainActor
    static func make(entries: [RemoteEntry],
                     primary: RemoteEntry,
                     session: SFTPSession) -> NSItemProvider {
        let primaryPayload = RemoteDragPayload(name: primary.name,
                                               absolutePath: primary.absolutePath,
                                               isDirectory: primary.isDirectory)
        let provider = primaryPayload.itemProvider(for: entries.map {
            RemoteDragPayload(name: $0.name, absolutePath: $0.absolutePath, isDirectory: $0.isDirectory)
        })
        guard entries.count <= 1 else { return provider }

        let type = fileType(for: primary)
        let operation = DragOutOperation()
        let progress = Progress(totalUnitCount: 1)
        progress.cancellationHandler = { [weak operation] in
            Task { @MainActor in operation?.cancel() }
        }
        provider.registerFileRepresentation(forTypeIdentifier: type.identifier,
                                           fileOptions: [],
                                           visibility: .all) { completion in
            Task { @MainActor in
                do {
                    let url = try await RemoteDragOutService.shared.materialize(entry: primary,
                                                                                session: session,
                                                                                operation: operation)
                    completion(url, false, nil)
                } catch {
                    completion(nil, false, error)
                }
            }
            return progress
        }
        return provider
    }

    private static func fileType(for entry: RemoteEntry) -> UTType {
        if entry.isDirectory { return .folder }
        let ext = (entry.name as NSString).pathExtension
        if !ext.isEmpty, let type = UTType(filenameExtension: ext) { return type }
        return .data
    }
}
