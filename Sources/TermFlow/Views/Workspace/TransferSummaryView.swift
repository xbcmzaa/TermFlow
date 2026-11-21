import SwiftUI

// MARK: - 主页传输摘要（P8-D7）
//
// 纪律：
//  - **直接读取 `TransferManager.jobs`**——不建第二个队列、第二份数据库或独立任务缓存；
//  - 只承担摘要职责（计数 + 最近任务），完整管理在传输中心；
//  - 点击任务 → 回调 `onOpenJob`（主页切换到完整中心并定位）；点击底部 → `onOpenCenter`；
//  - 数字与传输中心/工作区面板完全一致（同一数据源、同一筛选语义）。

struct TransferSummaryView: View {

    @ObservedObject private var manager: TransferManager
    var onOpenCenter: () -> Void
    var onOpenJob: (UUID) -> Void

    /// 摘要展示的最近任务条数
    static let recentLimit = 5

    init(manager: TransferManager = .shared,
         onOpenCenter: @escaping () -> Void,
         onOpenJob: @escaping (UUID) -> Void) {
        self._manager = ObservedObject(wrappedValue: manager)
        self.onOpenCenter = onOpenCenter
        self.onOpenJob = onOpenJob
    }

    private var allJobs: [TransferJob] { manager.jobs }

    /// 统计（与 TransferFilter 同一映射语义）
    private var runningCount: Int { allJobs.filter { TransferFilter.running.matches($0) }.count }
    private var queuedCount: Int { allJobs.filter { TransferFilter.queued.matches($0) }.count }
    private var attentionCount: Int { allJobs.filter { TransferFilter.attention.matches($0) }.count }
    private var recentJobs: [TransferJob] {
        Array(allJobs.prefix(Self.recentLimit))
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            if allJobs.isEmpty && manager.scans.isEmpty {
                emptyState
            } else {
                statRow
                if !manager.scans.isEmpty {
                    scanSection
                }
                recentSection
                footer
            }
        }
        .frame(width: 460)
        .background(TermFlowPalette.panelBackground)
        .onAppear { manager.ensureBootstrap() }
    }

    // MARK: 标题

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: "arrow.up.arrow.down")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(TermFlowPalette.accent)
            VStack(alignment: .leading, spacing: 2) {
                Text("传输")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(TermFlowPalette.textPrimary)
                Text(subtitle)
                    .font(.system(size: 9))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                    .lineLimit(1)
            }
            Spacer()
        }
        .padding(.horizontal, 12)
        .frame(height: 44)
        .background(TermFlowPalette.panelSubBackground)
        .overlay(alignment: .bottom) { Rectangle().fill(TermFlowPalette.divider).frame(height: 1) }
    }

    private var subtitle: String {
        if allJobs.isEmpty && manager.scans.isEmpty { return "没有传输任务" }
        let speed = allJobs.filter { $0.state == .running }.reduce(0.0) { $0 + $1.bytesPerSecond }
        var parts: [String] = []
        if speed > 0 { parts.append("\(MonitorFormatting.bytesText(UInt64(speed)))/s") }
        if attentionCount > 0 { parts.append("\(attentionCount) 个需要关注") }
        return parts.isEmpty ? "正在处理传输任务" : parts.joined(separator: " · ")
    }

    // MARK: 计数

    private var statRow: some View {
        HStack(spacing: 8) {
            statCard(icon: "arrow.up.arrow.down.circle.fill",
                     color: TermFlowPalette.accent,
                     count: runningCount,
                     title: "进行中")
            statCard(icon: "clock.circle.fill",
                     color: TermFlowPalette.textTertiary,
                     count: queuedCount,
                     title: "排队中")
            statCard(icon: "exclamationmark.circle.fill",
                     color: attentionCount > 0 ? TermFlowPalette.statusError : TermFlowPalette.textTertiary,
                     count: attentionCount,
                     title: "需要关注")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    private func statCard(icon: String, color: Color, count: Int, title: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: icon)
                .font(.system(size: 12))
                .foregroundStyle(color)
            Text("\(count)")
                .font(.system(size: 14, weight: .semibold, design: .monospaced))
                .foregroundStyle(TermFlowPalette.textPrimary)
            Text(title)
                .font(.system(size: 9.5))
                .foregroundStyle(TermFlowPalette.textSecondary)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .frame(height: 34)
        .frame(maxWidth: .infinity)
        .background(RoundedRectangle(cornerRadius: 6).fill(TermFlowPalette.panelSubBackground))
    }

    // MARK: 扫描活动

    private var scanSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(manager.scans) { scan in
                HStack(spacing: 6) {
                    ProgressView()
                        .controlSize(.mini)
                    Text("\(scan.phaseLabel)：\(scan.rootName)")
                        .font(.system(size: 10))
                        .foregroundStyle(TermFlowPalette.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 4)
                    Text(scan.summaryLine)
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                        .lineLimit(1)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
    }

    // MARK: 最近任务

    private var recentSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("最近任务")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 4)
            ForEach(recentJobs) { job in
                Button {
                    onOpenJob(job.id)
                } label: {
                    summaryRow(job)
                }
                .buttonStyle(.plain)
                .clickableCursor()
                Rectangle().fill(TermFlowPalette.divider.opacity(0.6)).frame(height: 0.5)
            }
        }
    }

    private func summaryRow(_ job: TransferJob) -> some View {
        HStack(spacing: 8) {
            Image(systemName: iconName(job))
                .font(.system(size: 12))
                .foregroundStyle(iconColor(job))
                .frame(width: 16)
            Text(job.sourceName)
                .font(.system(size: 10.5))
                .foregroundStyle(TermFlowPalette.textPrimary)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 8)
            if job.state.isFailed {
                Text("失败")
                    .font(.system(size: 9, weight: .medium))
                    .foregroundStyle(TermFlowPalette.statusError)
            } else if job.state == .running, job.bytesPerSecond > 0 {
                Text("\(MonitorFormatting.bytesText(UInt64(job.bytesPerSecond)))/s")
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundStyle(TermFlowPalette.textTertiary)
            }
            Text(job.state.label)
                .font(.system(size: 9))
                .foregroundStyle(job.state.isFailed ? TermFlowPalette.statusError : TermFlowPalette.textSecondary)
                .frame(width: 48, alignment: .trailing)
        }
        .padding(.horizontal, 12)
        .frame(height: 30)
        .contentShape(Rectangle())
    }

    // MARK: 底部入口

    private var footer: some View {
        HStack {
            Spacer(minLength: 0)
            Button {
                onOpenCenter()
            } label: {
                Label("打开传输中心", systemImage: "arrow.right.circle")
                    .font(.system(size: 10))
            }
            .buttonStyle(TermFlowPageButtonStyle(kind: .standard))
            .controlSize(.small)
            .clickableCursor()
        }
        .padding(.horizontal, 12)
        .frame(height: 38)
        .background(TermFlowPalette.panelSubBackground)
        .overlay(alignment: .top) { Rectangle().fill(TermFlowPalette.divider).frame(height: 1) }
    }

    // MARK: 空状态

    private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: "tray")
                .font(.system(size: 26, weight: .light))
                .foregroundStyle(TermFlowPalette.textTertiary)
            Text("暂无传输任务")
                .font(.system(size: 11))
                .foregroundStyle(TermFlowPalette.textSecondary)
            Text("上传 / 下载 / 复制文件时，进度会显示在这里")
                .font(.system(size: 9))
                .foregroundStyle(TermFlowPalette.textTertiary)
        }
        .frame(maxWidth: .infinity)
        .frame(height: 150)
    }

    // MARK: 辅助（与传输中心一致的图标语义）

    private func iconName(_ job: TransferJob) -> String {
        switch job.kind {
        case .upload: return "arrow.up.circle"
        case .download: return "arrow.down.circle"
        case .remoteToRemote: return "arrow.left.arrow.right.circle"
        case .localCopy: return "arrow.triangle.2.circlepath.circle"
        }
    }

    private func iconColor(_ job: TransferJob) -> Color {
        switch job.kind {
        case .upload: return TermFlowPalette.chartYellow
        case .download: return TermFlowPalette.statusInfo
        case .remoteToRemote: return TermFlowPalette.accent
        case .localCopy: return TermFlowPalette.chartGreen
        }
    }
}
