import Foundation
import OSLog

// MARK: - RDP 文件传输适配器（P8-G）
//
// 定位：**适配层**，不是第二套传输体系。
//
// RDP 的文件剪贴板（CLIPRDR）由 FreeRDP 自己搬字节：
//  - 本机 → 远程：服务器按块请求文件内容，C 层读本地文件回包，并按「已读到最大偏移」
//    累计进度（完成时 `served >= total` 打一次 completed 回调）；
//  - 远程 → 本机：服务器把文件列表挂到本机粘贴板，Finder 粘贴时才逐项下载。
//
// 因此这里只做一件事：把引擎回调翻译成 `TransferManager` 里的一条真实任务，
// 让它在同一个传输中心可见（协议 = RDP、有真实进度、可进历史）。
// 不新队列、不新数据库、不伪造进度——远程→本机方向没有逐字节回调，就不登记
// 「进度未知却显示百分比」的任务（见最终报告「已知限制」）。

@MainActor
final class RDPTransferAdapter {

    static let shared = RDPTransferAdapter(manager: .shared)

    private let manager: TransferManager

    /// 当前批次（一次远程粘贴 = 一批）
    private struct Batch {
        let jobID: UUID
        var total: UInt64
        var transferred: UInt64
    }

    private var batch: Batch?
    /// 任务归属的连接身份（供任务行与历史里认出是哪台机器）
    private var connectionID: UUID?
    private var connectionLabel: String = ""

    init(manager: TransferManager) {
        self.manager = manager
    }

    // MARK: 引擎回调入口

    /// 本机文件已复制（已向服务器通告格式列表）。
    /// 只是「已就绪」，真正传输要等用户在远程粘贴——所以任务登记为排队态，
    /// 收到第一块内容请求（进度回调）后才转 running。
    func localFilesAnnounced(count: Int, totalBytes: UInt64,
                            connectionID: UUID?, connectionLabel: String) {
        guard count > 0 else { return }
        self.connectionID = connectionID
        self.connectionLabel = connectionLabel

        // 同一批重复通告（粘贴板变更通知可能连发）不重复建任务
        if let batch, batch.transferred == 0,
           batch.total == totalBytes,
           manager.job(batch.jobID)?.state == .queued {
            return
        }
        closeBatch(as: .interrupted)

        var job = TransferJob(kind: .upload,
                              sourceName: Self.batchTitle(count: count),
                              destination: "\(connectionLabel) · 远程桌面粘贴",
                              totalBytes: totalBytes > 0 ? totalBytes : nil)
        job.state = .queued
        job.sourceConnectionID = connectionID
        job.targetConnectionID = connectionID
        job.sourceLabel = "本机粘贴板（\(count) 项）"
        job.targetLabel = "\(connectionLabel) · 远程桌面"
        job.applyOrigin(.connection(.rdp), fallback: .rdp)
        let id = manager.registerExternalJob(job)
        batch = Batch(jobID: id, total: totalBytes, transferred: 0)
    }

    /// 本机 → 远程 的字节进度（C 层每 150ms 或完成时回调一次）
    func uploadProgress(sent: UInt64, total: UInt64) {
        guard total > 0 else { return }

        // 批次判定只认「总字节变化」：
        //  - C 层在空闲 1.5s 后才把 servedBytes 归零，同一批内 offset 可能乱序/重复，
        //    用 sent < transferred 判新批次会把正常的乱序回调误判成新批次；
        //  - 换了文件集合必然换总量；总量相同的重复粘贴发生在上一批已完成之后
        //    （那时 batch 已是 nil），仍然会新建任务。
        if batch != nil, total != batch?.total {
            closeBatch(as: .interrupted)
        }
        // 没有前置通告（例如通告回调丢失）时补一条任务，仍以真实字节为准
        if batch == nil {
            var job = TransferJob(kind: .upload,
                                  sourceName: "RDP 文件发送",
                                  destination: "\(connectionLabel.isEmpty ? "远程桌面" : connectionLabel) · 远程桌面粘贴",
                                  totalBytes: total)
            job.state = .running
            job.startedAt = Date()
            job.sourceConnectionID = connectionID
            job.targetConnectionID = connectionID
            job.sourceLabel = "本机粘贴板"
            job.targetLabel = connectionLabel.isEmpty ? "远程桌面" : "\(connectionLabel) · 远程桌面"
            job.applyOrigin(.connection(.rdp), fallback: .rdp)
            let id = manager.registerExternalJob(job)
            batch = Batch(jobID: id, total: total, transferred: 0)
        }
        guard var current = batch else { return }
        current.total = total
        current.transferred = max(current.transferred, min(sent, total))
        batch = current

        manager.updateExternalProgress(id: current.jobID,
                                       transferred: current.transferred,
                                       total: total)
        // 排队 → 传输中（第一块内容真的到了才转，不让"已复制"冒充进度）
        if manager.job(current.jobID)?.state == .queued {
            manager.startExternalJob(id: current.jobID)
        }
        if current.transferred >= total {
            manager.finishExternalJob(id: current.jobID, state: .done)
            batch = nil
        }
    }

    /// 远程文件已挂到本机粘贴板（远程 → 本机方向）。
    /// 这个方向的内容由 Finder 在粘贴时逐项拉取，引擎没有逐字节回调，
    /// 因此**不登记带进度的任务**（避免伪造）；只保留 RDP 窗口里的提示。
    func remoteFilesAvailable(count: Int) {
        guard count > 0 else { return }
        RDPTransferLog.notice("rdp: 远程 \(count) 项文件在粘贴板，粘贴时由系统拉取（无进度回调）")
    }

    /// 连接断开 / 会话关闭：未收尾的批次按中断记账（可重试），不静默消失
    func connectionClosed() {
        closeBatch(as: .interrupted)
        connectionID = nil
        connectionLabel = ""
    }

    // MARK: 内部

    private func closeBatch(as state: TransferJob.State) {
        guard let current = batch else { return }
        batch = nil
        manager.finishExternalJob(id: current.jobID, state: state)
    }

    private static func batchTitle(count: Int) -> String {
        count == 1 ? "RDP 文件发送（1 项）" : "RDP 文件发送（\(count) 项）"
    }
}

private enum RDPTransferLog {
    static let logger = Logger(subsystem: "com.termflow.app", category: "rdp-transfer")
    static func notice(_ message: String) { logger.notice("\(message, privacy: .public)") }
}
