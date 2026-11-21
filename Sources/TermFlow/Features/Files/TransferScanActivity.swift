import Foundation

// MARK: - 目录扫描活动（P8-D6）
//
// 传输核心的目录任务在「任务存在」之前有一个**入队前扫描阶段**：
//  - 上传目录：collectTree 整树枚举完成后才批量建任务；
//  - 本机复制目录：LocalFileCopier.scan 同理。
// 枚举期间队列里没有任何任务可见，用户会误以为「点了没反应 / 卡住」。
//
// TransferScanActivity 是这一阶段的**瞬态**观测记录：
//  - 只活在内存（`TransferManager.scans`），不落库——扫描被中断不会产生任何任务，
//    不存在「恢复扫描状态」的需求，因此 schema v22 保持不变（无迁移）；
//  - 所有数字（文件数/目录数/字节数）来自真实枚举结果，逐项累加；
//  - 枚举完成或取消后记录即移除，随后任务按真实 totalBytes 入队。
//
// 下载 / 跨主机中继的目录递归是**边列举边建任务**（expandDownload / expandRelay），
// 队列会随列举逐步增长，不存在不可见的整体扫描阶段，因此不产生扫描活动。

/// 一次目录扫描的实时观测（MainActor 发布；枚举在工作线程逐批回调）
struct TransferScanActivity: Identifiable, Equatable, Sendable {
    let id: UUID
    /// 阶段标题（如「正在扫描目录」）
    var phaseLabel: String
    /// 顶层条目名（扫描根）
    var rootName: String
    /// 传输类型展示名（上传 / 本机复制）
    var kindLabel: String
    /// 已枚举到的真实文件数
    var scannedFiles: Int
    /// 已发现的真实子目录数
    var scannedDirectories: Int
    /// 已发现文件的真实字节总和（来自文件系统属性，非估算）
    var discoveredBytes: UInt64
    var startedAt: Date

    /// 单行摘要（传输中心 / 面板 / 主页摘要共用，避免各处拼串不一致）
    var summaryLine: String {
        "已扫描 \(scannedFiles) 个文件 · \(scannedDirectories) 个目录 · \(MonitorFormatting.bytesText(discoveredBytes))"
    }
}

/// 枚举线程 → MainActor 的进度快照（collectTree / scan 的回调载荷）
struct TransferScanProgress: Sendable, Equatable {
    let files: Int
    let directories: Int
    let bytes: UInt64
}

/// 扫描回调节流参数（nonisolated：枚举线程也要读取）
enum TransferScanTuning {
    static let reportInterval = 128
}
