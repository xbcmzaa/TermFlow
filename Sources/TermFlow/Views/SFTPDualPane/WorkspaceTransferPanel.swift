import SwiftUI
import AppKit

// MARK: - 文件工作区底部传输列表（P8-A / P8-B 基础）
//
// 三点约束：
//  1. 数据只来自 `TransferManager.jobs`（统一传输系统），不建第二套队列；
//  2. 所有操作直接调用 TransferManager（pause/resume/cancel/retry），不另建状态机；
//  3. 进度/速率/剩余时间全部取任务真实字段，未知就不显示（不造数）。
//
// 布局：顶部拖动条（调整高度）→ 标题与筛选 → 任务行。收起时只留标题条。

struct WorkspaceTransferPanel: View {

    @Binding var layout: TransferPanelLayout

    @ObservedObject private var manager: TransferManager

    @State private var filter: TransferFilter = .all
    /// 拖动起点高度（DragGesture 的 translation 是累计值，必须自己记基线）
    @State private var dragBaseHeight: CGFloat?

    /// 所属工作区（P8-G）：底栏只显示本工作区的任务，全局任务去传输中心看
    var workspaceID: String?

    init(layout: Binding<TransferPanelLayout>,
         workspaceID: String? = nil,
         manager: TransferManager = .shared) {
        self._layout = layout
        self.workspaceID = workspaceID
        self._manager = ObservedObject(wrappedValue: manager)
    }

    /// 本工作区的活动任务（成功/取消不进底栏，已归入历史）
    private var allJobs: [TransferJob] {
        workspaceID == nil ? manager.jobs : manager.jobs(scope: .workspace, workspaceID: workspaceID)
    }

    private var visibleJobs: [TransferJob] {
        allJobs.filter { filter.matches($0) }.sorted(by: Self.ordering)
    }

    /// 进行中 → 排队 → 暂停/中断 → 失败 → 终态；同级按创建时间倒序（时间相同用 id 稳定次级键）
    private static func ordering(_ a: TransferJob, _ b: TransferJob) -> Bool {
        let ra = rank(a.state)
        let rb = rank(b.state)
        if ra != rb { return ra < rb }
        if a.createdAt != b.createdAt { return a.createdAt > b.createdAt }
        return a.id.uuidString < b.id.uuidString
    }

    private static func rank(_ state: TransferJob.State) -> Int {
        switch state {
        case .running, .pausing, .cancelling: return 0
        case .queued: return 1
        case .paused, .interrupted: return 2
        case .failed: return 3
        case .done, .cancelled: return 4
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            if !layout.collapsed {
                resizeHandle
            }
            header
            if !layout.collapsed {
                Divider().overlay(TermFlowPalette.divider)
                list
            }
        }
        .frame(height: layout.collapsed ? headerHeight : layout.resolvedHeight)
        .background(TermFlowPalette.panelBackground)
        .overlay(alignment: .top) { Rectangle().fill(TermFlowPalette.divider).frame(height: 1) }
    }

    private var headerHeight: CGFloat { 34 }

    // MARK: 拖动分隔线

    private var resizeHandle: some View {
        ZStack {
            Rectangle().fill(TermFlowPalette.panelSubBackground)
            Capsule()
                .fill(TermFlowPalette.textTertiary.opacity(0.45))
                .frame(width: 34, height: 2.5)
        }
        .frame(height: 7)
        .contentShape(Rectangle())
        .onHover { inside in
            if inside { NSCursor.resizeUpDown.push() } else { NSCursor.pop() }
        }
        .gesture(
            DragGesture(minimumDistance: 1)
                .onChanged { value in
                    let base = dragBaseHeight ?? layout.height
                    if dragBaseHeight == nil { dragBaseHeight = base }
                    // 向上拖 = 传输区变高
                    layout.height = TransferPanelLayout.clamp(base - value.translation.height)
                }
                .onEnded { _ in dragBaseHeight = nil }
        )
        .help("拖动调整传输列表高度")
    }

    // MARK: 标题

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: "arrow.up.arrow.down")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(TermFlowPalette.accent)

            Text("传输列表")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(TermFlowPalette.textPrimary)

            Text(summaryText)
                .font(.system(size: 9, design: .monospaced))
                .foregroundStyle(TermFlowPalette.textTertiary)

            Spacer(minLength: 6)

            if !layout.collapsed {
                ForEach(TransferFilter.allCases, id: \.self) { item in
                    filterChip(item)
                }
            }

            TermFlowIconButton(
                systemImage: layout.collapsed ? "chevron.up" : "chevron.down",
                size: .compact,
                help: layout.collapsed ? "展开传输列表" : "收起传输列表"
            ) {
                layout.toggleCollapsed()
            }
        }
        .padding(.horizontal, 12)
        .frame(height: headerHeight)
    }

    private var summaryText: String {
        let running = allJobs.filter { $0.state == .running }.count
        let queued = allJobs.filter { $0.state == .queued }.count
        let failed = allJobs.filter { $0.state.isFailed }.count
        var parts = ["\(allJobs.count) 项"]
        if running > 0 { parts.append("\(running) 进行中") }
        if queued > 0 { parts.append("\(queued) 排队") }
        if failed > 0 { parts.append("\(failed) 失败") }
        return parts.joined(separator: " · ")
    }

    private func filterChip(_ item: TransferFilter) -> some View {
        let isActive = filter == item
        let count = allJobs.filter { item.matches($0) }.count
        return Button {
            filter = item
        } label: {
            Text("\(item.rawValue)\(count > 0 ? " \(count)" : "")")
                .font(.system(size: 9.5))
                .foregroundStyle(isActive ? TermFlowPalette.accent : TermFlowPalette.textSecondary)
                .padding(.horizontal, 7)
                .frame(height: 20)
                .background(
                    Capsule().fill(isActive ? TermFlowPalette.accent.opacity(TermFlowControlTokens.fillAlpha)
                                            : TermFlowPalette.panelSubBackground)
                )
                .overlay(
                    Capsule().strokeBorder(isActive ? TermFlowPalette.accent.opacity(0.4)
                                                    : TermFlowPalette.divider, lineWidth: 0.5)
                )
        }
        .buttonStyle(.plain)
        .clickableCursor()
    }

    // MARK: 列表

    private var list: some View {
        Group {
            if visibleJobs.isEmpty && manager.scans.isEmpty {
                VStack(spacing: 4) {
                    Text(allJobs.isEmpty ? "暂无传输任务" : "当前筛选无任务")
                        .font(.system(size: 10))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        // P8-D6：入队前目录扫描活动（与中心/摘要同一数据源）
                        ForEach(manager.scans) { scan in
                            scanRow(scan)
                        }
                        ForEach(visibleJobs) { job in
                            row(job)
                        }
                    }
                }
            }
        }
        .frame(maxHeight: .infinity)
    }

    /// 扫描活动行（紧凑版；枚举结束即消失）
    private func scanRow(_ scan: TransferScanActivity) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass.circle")
                .font(.system(size: 12))
                .foregroundStyle(TermFlowPalette.statusInfo)
                .frame(width: 16)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text("\(scan.phaseLabel)：\(scan.rootName)")
                        .font(.system(size: 10.5))
                        .foregroundStyle(TermFlowPalette.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Text(scan.summaryLine)
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            ProgressView()
                .progressViewStyle(.linear)
                .controlSize(.small)
                .frame(width: 96)
        }
        .padding(.horizontal, 12)
        .frame(height: 44)
        .overlay(alignment: .bottom) {
            Rectangle().fill(TermFlowPalette.divider.opacity(0.5)).frame(height: 0.5)
        }
    }

    private func row(_ job: TransferJob) -> some View {
        HStack(spacing: 8) {
            Image(systemName: directionIcon(job.kind))
                .font(.system(size: 12))
                .foregroundStyle(directionColor(job.kind))
                .frame(width: 16)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(job.sourceName)
                        .font(.system(size: 10.5))
                        .foregroundStyle(TermFlowPalette.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if job.isDirectory {
                        Text("目录")
                            .font(.system(size: 8))
                            .foregroundStyle(TermFlowPalette.textTertiary)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(TermFlowPalette.panelSubBackground))
                    }
                }
                Text(endpointText(job))
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer(minLength: 8)

            progressCell(job)

            Text(byteText(job))
                .font(.system(size: 9, design: .monospaced))
                .foregroundStyle(TermFlowPalette.textTertiary)
                .frame(width: 128, alignment: .trailing)

            Text(speedText(job))
                .font(.system(size: 9, design: .monospaced))
                .foregroundStyle(TermFlowPalette.textTertiary)
                .frame(width: 78, alignment: .trailing)

            Text(job.state.label)
                .font(.system(size: 9, weight: .medium))
                .foregroundStyle(job.state.isFailed ? TermFlowPalette.statusError : TermFlowPalette.textSecondary)
                .frame(width: 56, alignment: .trailing)

            actions(job)
                .frame(width: 76, alignment: .trailing)
        }
        .padding(.horizontal, 12)
        .frame(height: 44)
        .overlay(alignment: .bottom) {
            Rectangle().fill(TermFlowPalette.divider.opacity(0.5)).frame(height: 0.5)
        }
    }

    // MARK: 单元格

    /// 有总字节才画确定进度；没有就画「不确定」条——不编造百分比
    @ViewBuilder
    private func progressCell(_ job: TransferJob) -> some View {
        if job.totalBytes == nil {
            ProgressView()
                .progressViewStyle(.linear)
                .controlSize(.small)
                .frame(width: 96)
                .opacity(job.state == .running ? 1 : 0.25)
        } else {
            ProgressView(value: job.progress)
                .progressViewStyle(.linear)
                .controlSize(.small)
                .tint(job.state.isFailed ? TermFlowPalette.statusError : TermFlowPalette.accent)
                .frame(width: 96)
        }
    }

    private func byteText(_ job: TransferJob) -> String {
        let done = MonitorFormatting.bytesText(job.transferredBytes)
        guard let total = job.totalBytes else { return done }
        return "\(done) / \(MonitorFormatting.bytesText(total))"
    }

    private func speedText(_ job: TransferJob) -> String {
        guard job.state == .running, job.bytesPerSecond > 0 else { return "—" }
        return "\(MonitorFormatting.bytesText(UInt64(job.bytesPerSecond)))/s"
    }

    private func endpointText(_ job: TransferJob) -> String {
        let source = job.sourceLabel.isEmpty ? job.sourcePath ?? job.sourceName : job.sourceLabel
        let target = job.targetLabel.isEmpty ? job.targetPath ?? job.destination : job.targetLabel
        return "\(source) → \(target)"
    }

    private func directionIcon(_ kind: TransferJob.Kind) -> String {
        switch kind {
        case .upload: return "arrow.up.circle.fill"
        case .download: return "arrow.down.circle.fill"
        case .remoteToRemote: return "arrow.left.arrow.right.circle.fill"
        case .localCopy: return "arrow.triangle.2.circlepath.circle.fill"
        }
    }

    private func directionColor(_ kind: TransferJob.Kind) -> Color {
        switch kind {
        case .upload: return TermFlowPalette.chartYellow
        case .download: return TermFlowPalette.statusInfo
        case .remoteToRemote: return TermFlowPalette.accent
        case .localCopy: return TermFlowPalette.chartGreen
        }
    }

    // MARK: 操作（全部走 TransferManager，不新增状态机）

    @ViewBuilder
    private func actions(_ job: TransferJob) -> some View {
        HStack(spacing: 4) {
            if job.state.isPausable {
                iconButton("pause.fill", help: "暂停") { manager.pause(job.id) }
            } else if job.state.isResumable {
                iconButton("play.fill", help: "继续") { manager.resume(job.id) }
            } else if job.state.isFailed {
                iconButton("arrow.clockwise", help: "重试") {
                    manager.retry(job.id, session: nil)
                }
            }

            if job.state.isCancellable {
                iconButton("xmark", help: "取消") { manager.cancel(job.id) }
            }
        }
    }

    private func iconButton(_ systemName: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(TermFlowPalette.textSecondary)
                .frame(width: 20, height: 20)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .clickableCursor()
        .help(help)
    }
}
