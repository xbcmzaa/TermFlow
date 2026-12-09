import Foundation

// MARK: - RDP 文件传输适配器（P8-G）
//
// 定位：**适配层**，不是第二套传输体系。
//
// RDP 的文件剪贴板（CLIPRDR）由协议核心搬字节：
//  - 本机 → 远程：服务器按块请求文件内容，Rust 回包并按「已读到的最大偏移」
//    累计批次进度；全部文件读完时发一次成功终态，取消 / 失败也会发终态；
//  - 远程 → 本机：收到远端文件列表即开始逐块下载，进度按实际收到字节累计，
//    完成 / 取消 / 失败都有终态回调。
//
// 这里只做一件事：把引擎回调翻译成 `TransferManager` 里的一条真实任务，
// 让它在同一个传输中心可见（协议 = RDP、有真实进度、可取消、可进历史）。
// 不新队列、不新数据库、不伪造进度；没有字节 / 终态回调就不建任务。
//
// TF-NETCATTY-RDP-QUALITY-01 修复（用户实证）：**「已通告」不是传输任务**。
// 本机文件只通告格式列表时不会产生任何任务行，首块真实内容到达才建上传任务；
// 下载方向因为收到文件列表就立即开始拉取，所以在那一刻建任务并显示 0%。

@MainActor
final class RDPTransferAdapter {

    static let shared = RDPTransferAdapter(manager: .shared)

    private let manager: TransferManager

    /// 当前批次（一次上传或一次下载）
    private struct Batch {
        let jobID: UUID
        let direction: RDPFileTransferEvent.Direction
        var total: UInt64
        var transferred: UInt64
        var transferID: Int
    }

    private var batch: Batch?
    /// 最近一次「本地文件已通告」的批次信息（只用于首块进度到达时命名任务；
    /// 自身**不**登记任务、不显示进度）
    private var announced: (count: Int, totalBytes: UInt64)?
    /// 已取消方向：协议端残留的进度回调不能再复活一条任务。
    private var suppressProgressFor: RDPFileTransferEvent.Direction?
    /// 任务归属的连接身份（供任务行与历史里认出是哪台机器）
    private var connectionID: UUID?
    private var connectionLabel: String = ""

    /// 取消入口：由 RDP 工作区设置（真正停止引擎传输并清掉本地进度提示）。
    var onCancelRequested: ((RDPFileTransferEvent.Direction) -> Void)?

    init(manager: TransferManager) {
        self.manager = manager
    }

    // MARK: 引擎回调入口

    /// 本机文件已复制（已向服务器通告格式列表）。
    /// 只是「已就绪」，真正传输要等用户在远程粘贴——**不登记任务**。
    func localFilesAnnounced(count: Int, totalBytes: UInt64,
                             connectionID: UUID?, connectionLabel: String) {
        guard count > 0 else { return }
        self.connectionID = connectionID
        self.connectionLabel = connectionLabel
        announced = (count, totalBytes)
        suppressProgressFor = nil
        // 又复制了新的一批本机文件：上一批上传不可能再拿到完整内容，
        // 如实按中断收尾（下载批次不受影响）。
        if let current = batch, current.direction == .upload {
            closeBatch(as: .interrupted)
        }

        // 清理旧版本遗留（用户实证的那条「一直等待中」）：修复前此路径会建
        // queued 任务；修复后真实任务只会在首块字节到达时以 running 建立。
        for job in manager.jobs
        where job.protocolKind == .rdp && job.state == .queued && job.transferredBytes == 0 {
            manager.finishExternalJob(id: job.id, state: .interrupted)
        }
    }

    /// 远端文件列表到达：下载立即开始，建立一条 running 任务（0%）。
    func remoteFilesAvailable(count: Int, transferID: Int, totalBytes: UInt64,
                              connectionID: UUID?, connectionLabel: String) {
        guard count > 0, transferID > 0 else { return }
        self.connectionID = connectionID
        self.connectionLabel = connectionLabel
        announced = nil
        suppressProgressFor = nil
        if batch != nil { closeBatch(as: .interrupted) }

        let remote = connectionLabel.isEmpty ? "远程桌面" : connectionLabel
        var job = TransferJob(kind: .download,
                              sourceName: count == 1 ? "RDP 文件接收（1 项）"
                                                     : "RDP 文件接收（\(count) 项）",
                              destination: "本机粘贴板",
                              totalBytes: totalBytes)
        job.state = .running
        job.startedAt = Date()
        job.sourceConnectionID = connectionID
        job.targetConnectionID = connectionID
        job.sourceLabel = "\(remote) · 远程剪贴板"
        job.targetLabel = "本机粘贴板"
        job.applyOrigin(.connection(.rdp), fallback: .rdp)
        let id = manager.registerExternalJob(job)
        batch = Batch(jobID: id, direction: .download,
                      total: totalBytes, transferred: 0, transferID: transferID)
        registerCancelHandler(id)
    }

    /// 统一进度 / 终态入口（上传与下载共用）。
    func handle(_ event: RDPFileTransferEvent) {
        switch event.state {
        case .progress:
            applyProgress(event)
        case .completed:
            finish(event, state: .done)
        case .cancelled:
            finish(event, state: .cancelled)
        case .failed:
            finish(event, state: .failed(event.message ?? "传输失败"))
        }
    }

    /// 当前是否有活动批次（工作区据此决定是否显示取消按钮）。
    var hasActiveBatch: Bool { batch != nil }

    /// 取消当前批次（供传输中心与工作区顶部提示共用）。
    /// `direction` 用于批次尚未建立时也能停止引擎侧传输。
    func cancelActiveTransfer(direction: RDPFileTransferEvent.Direction? = nil) {
        let resolved = batch?.direction ?? direction
        if batch != nil { closeBatch(as: .cancelled) }
        announced = nil
        suppressProgressFor = resolved
        if let resolved { onCancelRequested?(resolved) }
    }

    /// 连接断开 / 会话关闭：未收尾的批次按中断记账（可重试），不静默消失。
    func connectionClosed() {
        closeBatch(as: .interrupted)
        announced = nil
        suppressProgressFor = nil
        connectionID = nil
        connectionLabel = ""
    }

    // MARK: 内部

    private func applyProgress(_ event: RDPFileTransferEvent) {
        // 取消后协议端可能还有一拍残留进度：忽略，不能再复活任务行。
        if batch == nil, suppressProgressFor == event.direction { return }
        // 方向切换 = 新批次；旧批次如实收尾。
        if let current = batch, current.direction != event.direction {
            closeBatch(as: .interrupted)
        }
        // 同方向但总量变了 = 新一批内容（例如进度回调晚于新通告到达）。
        if let current = batch, event.total > 0, current.total > 0,
           current.total != event.total {
            closeBatch(as: .interrupted)
        }
        if batch == nil {
            switch event.direction {
            case .upload:
                createUploadJob(total: event.total)
            case .download:
                // 下载正常路径在 remoteFilesAvailable 已建任务；这里只兜底。
                createDownloadJob(total: event.total, transferID: 0)
            }
        }
        guard var current = batch else { return }
        if event.total > 0 { current.total = event.total }
        if current.total > 0 {
            current.transferred = max(current.transferred, min(event.transferred, current.total))
        }
        batch = current
        manager.updateExternalProgress(id: current.jobID,
                                       transferred: current.transferred,
                                       total: current.total)
        if manager.job(current.jobID)?.state == .queued {
            manager.startExternalJob(id: current.jobID)
        }
    }

    private func createUploadJob(total: UInt64) {
        let count = announced?.count ?? 0
        let remote = connectionLabel.isEmpty ? "远程桌面" : connectionLabel
        var job = TransferJob(kind: .upload,
                              sourceName: count > 0 ? Self.uploadTitle(count: count)
                                                    : "RDP 文件发送",
                              destination: "\(remote) · 远程桌面粘贴",
                              totalBytes: total)
        job.state = .running
        job.startedAt = Date()
        job.sourceConnectionID = connectionID
        job.targetConnectionID = connectionID
        job.sourceLabel = count > 0 ? "本机粘贴板（\(count) 项）" : "本机粘贴板"
        job.targetLabel = "\(remote) · 远程桌面"
        job.applyOrigin(.connection(.rdp), fallback: .rdp)
        let id = manager.registerExternalJob(job)
        batch = Batch(jobID: id, direction: .upload,
                      total: total, transferred: 0, transferID: 0)
        registerCancelHandler(id)
    }

    private func createDownloadJob(total: UInt64, transferID: Int) {
        let remote = connectionLabel.isEmpty ? "远程桌面" : connectionLabel
        var job = TransferJob(kind: .download,
                              sourceName: "RDP 文件接收",
                              destination: "本机粘贴板",
                              totalBytes: total)
        job.state = .running
        job.startedAt = Date()
        job.sourceConnectionID = connectionID
        job.targetConnectionID = connectionID
        job.sourceLabel = "\(remote) · 远程剪贴板"
        job.targetLabel = "本机粘贴板"
        job.applyOrigin(.connection(.rdp), fallback: .rdp)
        let id = manager.registerExternalJob(job)
        batch = Batch(jobID: id, direction: .download,
                      total: total, transferred: 0, transferID: transferID)
        registerCancelHandler(id)
    }

    private func finish(_ event: RDPFileTransferEvent, state: TransferJob.State) {
        guard let current = batch, current.direction == event.direction else { return }
        batch = nil
        announced = nil
        if suppressProgressFor == event.direction { suppressProgressFor = nil }
        if state == .done, event.total > 0 {
            // 完成态按协议终态的真实总量收口（不估算剩余字节）。
            manager.updateExternalProgress(id: current.jobID,
                                           transferred: event.total, total: event.total)
        }
        manager.finishExternalJob(id: current.jobID, state: state)
    }

    private func registerCancelHandler(_ id: UUID) {
        manager.setExternalCancelHandler(for: id) { [weak self] in
            self?.cancelActiveTransfer()
        }
    }

    private func closeBatch(as state: TransferJob.State) {
        guard let current = batch else { return }
        batch = nil
        manager.finishExternalJob(id: current.jobID, state: state)
    }

    private static func uploadTitle(count: Int) -> String {
        count == 1 ? "RDP 文件发送（1 项）" : "RDP 文件发送（\(count) 项）"
    }
}
