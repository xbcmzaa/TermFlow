import SwiftUI

// MARK: - 传输任务详情（P8-D5）
//
// 纪律：
//  - 所有数字来自任务真实字段；模型没有的字段（文件数、失败阶段、冲突状态）**不展示**，
//    不用 0 或估算值冒充；
//  - 总字节数未知时：进行中显示「计算中」，终态显示「不可用」——不显示假的 0；
//  - 速度 / 剩余时间只在有真实采样（running 且 bytesPerSecond > 0 / etaSeconds 非 nil）时展示；
//  - 与任务列表共用同一 TransferJob 快照，不另建数据源。

// MARK: 可测试的行模型

/// 详情行（纯数据；视图与单测共用，保证「详情与列表一致」有唯一实现）
struct TransferJobDetailRow: Equatable, Identifiable {
    enum Kind: Equatable { case plain, mono, error, warning }
    let id: String
    let label: String
    let value: String
    var kind: Kind = .plain
}

enum TransferJobDetailContent {

    /// 基础信息（名称/类型/状态/方向/时间）
    static func basics(for job: TransferJob, now: Date = Date()) -> [TransferJobDetailRow] {
        var rows: [TransferJobDetailRow] = []
        rows.append(TransferJobDetailRow(id: "name", label: "名称", value: job.sourceName))
        rows.append(TransferJobDetailRow(id: "kind", label: "类型", value: kindText(job)))
        rows.append(TransferJobDetailRow(id: "state", label: "状态", value: job.state.label))
        // 分阶段任务（文件夹智能上传）：阶段是运行期真实状态，不是估算进度
        if let stage = job.stage {
            rows.append(TransferJobDetailRow(id: "stage", label: "阶段",
                                             value: job.stageNote.map { "\(stage.label) · \($0)" } ?? stage.label))
        }
        // P8-G：协议与归属是任务属性，直接展示创建时记录的事实
        rows.append(TransferJobDetailRow(id: "protocol", label: "协议",
                                         value: job.protocolKind.label))
        rows.append(TransferJobDetailRow(id: "origin", label: "发起",
                                         value: originText(job)))
        rows.append(TransferJobDetailRow(id: "direction", label: "方向",
                                         value: "\(sourceTitle(job)) → \(targetTitle(job))"))
        rows.append(TransferJobDetailRow(id: "created", label: "创建时间",
                                         value: TransferJobFormatting.timeText(job.createdAt)))
        rows.append(TransferJobDetailRow(id: "started", label: "开始时间",
                                         value: job.startedAt.map { TransferJobFormatting.timeText($0) } ?? "未开始"))
        if job.finishedAt == nil && !job.isTerminal {
            // 未结束：不显示完成时间行，避免误导
        } else {
            rows.append(TransferJobDetailRow(id: "finished", label: "完成时间",
                                             value: job.finishedAt.map { TransferJobFormatting.timeText($0) } ?? "未正常收尾"))
        }
        return rows
    }

    /// 发起位置：工作区名 + 栏位。旧任务没有归属记录时如实说「未记录」，不猜。
    static func originText(_ job: TransferJob) -> String {
        guard let workspace = job.workspaceID, !workspace.isEmpty else {
            return "未记录（早于归属功能的任务）"
        }
        let pane: String
        switch job.originPane {
        case "left": pane = "左栏"
        case "right": pane = "右栏"
        default: pane = "非栏位发起"
        }
        let label = job.workspaceLabel.isEmpty ? "工作区" : job.workspaceLabel
        return "\(label) · \(pane)"
    }

    /// 来源与目标（主机标签 + 完整路径；本机端点如实标注）
    static func endpoints(for job: TransferJob) -> [TransferJobDetailRow] {
        var rows: [TransferJobDetailRow] = []
        rows.append(TransferJobDetailRow(id: "source", label: "来源",
                                         value: sourceTitle(job), kind: .mono))
        if let path = job.sourcePath {
            rows.append(TransferJobDetailRow(id: "sourcePath", label: "来源路径", value: path, kind: .mono))
        }
        rows.append(TransferJobDetailRow(id: "target", label: "目标",
                                         value: targetTitle(job), kind: .mono))
        if let path = job.targetPath ?? nonEmpty(job.destination) {
            rows.append(TransferJobDetailRow(id: "targetPath", label: "目标路径", value: path, kind: .mono))
        }
        return rows
    }

    /// 传输统计（只展示真实可得字段）
    static func stats(for job: TransferJob, now: Date = Date()) -> [TransferJobDetailRow] {
        var rows: [TransferJobDetailRow] = []
        rows.append(TransferJobDetailRow(id: "transferred", label: "已传输",
                                         value: MonitorFormatting.bytesText(job.transferredBytes), kind: .mono))
        let totalText: String
        if let total = job.totalBytes {
            totalText = MonitorFormatting.bytesText(total)
        } else if job.state == .running || job.isDirectory {
            totalText = "计算中"   // 扫描/分块尚未确定总量，不冒充 0
        } else {
            totalText = "不可用"
        }
        rows.append(TransferJobDetailRow(id: "total", label: "总大小", value: totalText, kind: .mono))
        if job.state == .running, job.bytesPerSecond > 0 {
            rows.append(TransferJobDetailRow(id: "speed", label: "当前速度",
                                             value: "\(MonitorFormatting.bytesText(UInt64(job.bytesPerSecond)))/s", kind: .mono))
        }
        if let eta = job.etaSeconds {
            rows.append(TransferJobDetailRow(id: "eta", label: "剩余时间",
                                             value: TransferJobFormatting.etaText(eta), kind: .mono))
        }
        if job.startedAt != nil {
            let end = job.finishedAt ?? now
            let elapsed = max(0, end.timeIntervalSince(job.startedAt ?? job.createdAt))
            rows.append(TransferJobDetailRow(id: "elapsed", label: "已耗时",
                                             value: TransferJobFormatting.elapsedText(elapsed), kind: .mono))
        }
        if job.resumeOffset > 0 {
            rows.append(TransferJobDetailRow(id: "resume", label: "断点续传位置",
                                             value: MonitorFormatting.bytesText(job.resumeOffset), kind: .mono))
        }
        return rows
    }

    /// 异常信息（无异常时为空，不展示空节）
    static func issues(for job: TransferJob) -> [TransferJobDetailRow] {
        var rows: [TransferJobDetailRow] = []
        if case .failed(let message) = job.state {
            rows.append(TransferJobDetailRow(id: "error", label: "错误原因", value: message, kind: .error))
        }
        if job.state.isRetryable {
            rows.append(TransferJobDetailRow(id: "retryable", label: "可重试", value: "是"))
        }
        if job.retryCount > 0 {
            rows.append(TransferJobDetailRow(id: "retries", label: "重试次数", value: "\(job.retryCount)"))
        }
        if !job.atomicReplace {
            rows.append(TransferJobDetailRow(id: "atomic", label: "原子替换",
                                             value: "目标不支持原子替换，已降级为备份式替换", kind: .warning))
        }
        return rows
    }

    // MARK: 辅助

    private static func kindText(_ job: TransferJob) -> String {
        let base: String
        switch job.kind {
        case .upload: base = "上传"
        case .download: base = "下载"
        case .remoteToRemote: base = "主机间中继"
        case .localCopy: base = "本机复制"
        }
        return job.isDirectory ? "\(base) · 目录" : "\(base) · 文件"
    }

    /// 主机标题：有连接标识用标签解析；空标签按本机处理（与分组层同一语义）
    private static func sourceTitle(_ job: TransferJob) -> String {
        TransferEndpointIdentity.source(of: job).title
    }

    private static func targetTitle(_ job: TransferJob) -> String {
        TransferEndpointIdentity.target(of: job).title
    }

    private static func nonEmpty(_ text: String) -> String? { text.isEmpty ? nil : text }
}

// MARK: 展示格式（详情专用；与列表共享 MonitorFormatting 的字节格式）

enum TransferJobFormatting {
    static func timeText(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter.string(from: date)
    }

    static func etaText(_ seconds: Double) -> String {
        if seconds < 60 { return "\(Int(seconds)) 秒" }
        if seconds < 3600 { return "\(Int(seconds / 60)) 分" }
        return String(format: "%.1f 小时", seconds / 3600)
    }

    static func elapsedText(_ seconds: Double) -> String {
        if seconds < 60 { return "\(Int(seconds)) 秒" }
        let minutes = Int(seconds) / 60
        let rest = Int(seconds) % 60
        if minutes < 60 { return "\(minutes) 分 \(rest) 秒" }
        return "\(minutes / 60) 时 \(minutes % 60) 分"
    }
}

// MARK: 视图

/// 任务详情：内联展开区域（点击任务行展开），原生 macOS 紧凑行式布局
struct TransferJobDetailView: View {
    let job: TransferJob

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            section("基础信息", rows: TransferJobDetailContent.basics(for: job))
            section("来源与目标", rows: TransferJobDetailContent.endpoints(for: job))
            section("传输统计", rows: TransferJobDetailContent.stats(for: job))
            let issues = TransferJobDetailContent.issues(for: job)
            if !issues.isEmpty {
                section("异常信息", rows: issues)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(TermFlowPalette.panelSubBackground.opacity(0.6))
    }

    @ViewBuilder
    private func section(_ title: String, rows: [TransferJobDetailRow]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(TermFlowPalette.textSecondary)
            ForEach(rows) { row in
                HStack(alignment: .top, spacing: 8) {
                    Text(row.label)
                        .font(.system(size: 9.5))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                        .frame(width: 72, alignment: .leading)
                    Text(row.value)
                        .font(.system(size: 9.5, design: row.kind == .plain ? .default : .monospaced))
                        .foregroundStyle(color(for: row))
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
            }
        }
    }

    private func color(for row: TransferJobDetailRow) -> Color {
        switch row.kind {
        case .plain, .mono: return TermFlowPalette.textPrimary
        case .error: return TermFlowPalette.statusError
        case .warning: return TermFlowPalette.statusWarn
        }
    }
}
