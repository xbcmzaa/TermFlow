import SwiftUI

// MARK: - 传输中心（TF-TRANSFER-CENTER-SIMPLIFICATION）
//
// 定位：**唯一的文件传输任务列表**。打开「传输」直接看到本页，不再经过摘要层，
// 也不再区分当前工作区 / 全部活动 / 历史记录。
//
// 数据纪律：
//  - 直接读取 `TransferManager.jobs`（唯一数据源），不维护第二份任务状态；
//  - 任务生命周期独立于本视图，关闭浮层不会暂停/取消任何传输；
//  - 列表始终是全应用任务，不按当前选中会话过滤。

/// 状态筛选。
///
/// `.attention` 仅为兼容既有测试与历史语义保留，**不在界面展示**；
/// 界面严格按截图展示六项：全部 / 传输中 / 等待中 / 已完成 / 失败 / 已取消。
enum TransferFilter: String, CaseIterable {
    case all = "全部"
    case running = "传输中"
    case queued = "等待中"
    case attention = "需要关注"
    case done = "已完成"
    case failed = "失败"
    case cancelled = "已取消"

    /// 传输中心实际展示的筛选项（顺序与截图一致）
    static let visibleCases: [TransferFilter] = [
        .all, .running, .queued, .done, .failed, .cancelled
    ]

    func matches(_ job: TransferJob) -> Bool {
        switch self {
        case .all: return true
        case .running:
            switch job.state {
            // 暂停/取消中仍是「未结束的活动任务」，归入传输中，避免任务消失
            case .running, .pausing, .cancelling, .paused: return true
            default: return false
            }
        case .queued:
            return job.state == .queued
        case .attention:
            switch job.state {
            case .failed, .interrupted: return true
            default: return false
            }
        case .done: return job.state == .done
        case .failed: return job.state.isFailed
        case .cancelled: return job.state == .cancelled
        }
    }
}

/// 排序：真实创建时间倒序（最新优先），时间相同用 id 作稳定次级键。
enum TransferSortOrder: String, CaseIterable {
    case newest = "最新优先"
    case oldest = "最早优先"

    func sorted(_ jobs: [TransferJob]) -> [TransferJob] {
        jobs.sorted { lhs, rhs in
            if lhs.createdAt != rhs.createdAt {
                return self == .newest ? lhs.createdAt > rhs.createdAt : lhs.createdAt < rhs.createdAt
            }
            return lhs.id.uuidString < rhs.id.uuidString
        }
    }
}

struct TransferCenterView: View {
    @ObservedObject private var manager: TransferManager
    var onClose: () -> Void

    @State private var filter: TransferFilter = .all
    @State private var sortOrder: TransferSortOrder = .newest
    @State private var hoveredJobID: UUID?
    @State private var expandedJobID: UUID?
    @State private var clearConfirm = false
    /// 深链定位（保留以兼容既有调用点）
    private let focusJobID: UUID?

    /// `appState` / `initialScope` / `workspaceRegistry` 仅为兼容既有调用点保留，
    /// 简化后的传输中心不再按工作区或历史作用域过滤。
    init(appState: AppState,
         onClose: @escaping () -> Void,
         manager: TransferManager = .shared,
         focusJobID: UUID? = nil,
         initialScope: TransferScope = .workspace,
         workspaceRegistry: TransferWorkspaceRegistry = .shared) {
        self._manager = ObservedObject(wrappedValue: manager)
        self.onClose = onClose
        self.focusJobID = focusJobID
    }

    private var allJobs: [TransferJob] { manager.jobs }

    private var runningCount: Int {
        allJobs.filter { $0.state == .running }.count
    }
    private var queuedCount: Int {
        allJobs.filter { $0.state == .queued }.count
    }
    private var doneCount: Int {
        allJobs.filter { $0.state == .done }.count
    }
    private var failedCount: Int {
        allJobs.filter { $0.state.isFailed }.count
    }
    /// 可被「清空历史」删除的条数：完成 / 失败 / 已取消（与 clearHistory 语义一致）
    private var clearableCount: Int {
        allJobs.filter { $0.isTerminal }.count
    }

    /// 当前筛选 + 排序后的任务（唯一展示入口）
    private var visibleJobs: [TransferJob] {
        sortOrder.sorted(allJobs.filter { filter.matches($0) })
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            filterBar
            jobList
            footer
        }
        .frame(width: 720, height: 576)
        .background(TermFlowPalette.panelBackground)
        .onAppear { manager.ensureBootstrap() }
        .alert("清空历史记录", isPresented: $clearConfirm) {
            Button("删除", role: .destructive) {
                _ = manager.clearHistory(includingFailed: true)
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将删除 \(clearableCount) 条已完成 / 失败 / 已取消记录。正在传输和等待中的任务不受影响。")
        }
        // Esc 关闭（隐藏按钮承载快捷键）
        .background(
            Button("") { onClose() }
                .keyboardShortcut(.cancelAction)
                .opacity(0).frame(width: 0, height: 0).accessibilityHidden(true)
        )
    }

    // MARK: 标题

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: "arrow.up.arrow.down")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(TermFlowPalette.accent)
            VStack(alignment: .leading, spacing: 2) {
                Text("传输中心")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(TermFlowPalette.textPrimary)
                Text(subtitleText)
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                    .lineLimit(1)
            }
            Spacer()
            TermFlowIconButton(systemImage: "xmark", size: .compact, help: "关闭（Esc）", action: onClose)
        }
        .padding(.horizontal, 18)
        .frame(height: 48)
        .background(TermFlowPalette.panelBackground)
        .overlay(alignment: .bottom) { Rectangle().fill(TermFlowPalette.divider).frame(height: 1) }
    }

    private var subtitleText: String {
        let speed = allJobs.filter { $0.state == .running }.reduce(0.0) { $0 + $1.bytesPerSecond }
        let speedText = speed > 0 ? "\(MonitorFormatting.bytesText(UInt64(speed)))/s" : "—"
        return "\(runningCount) 个进行中 · \(speedText) · \(queuedCount) 等待"
    }

    // MARK: 筛选 + 排序

    private var filterBar: some View {
        HStack(spacing: 6) {
            HStack(spacing: 4) {
                ForEach(TransferFilter.visibleCases, id: \.self) { item in
                    filterChip(item, count: allJobs.filter { item.matches($0) }.count)
                }
            }
            Spacer(minLength: 0)
            Button {
                sortOrder = sortOrder == .newest ? .oldest : .newest
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "arrow.up.arrow.down")
                        .font(.system(size: 11, weight: .regular))
                    Text(sortOrder == .newest ? "倒序" : "正序")
                        .font(.system(size: 10))
                }
                .foregroundStyle(TermFlowPalette.textSecondary)
                .padding(.horizontal, 8)
                .frame(height: 26)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .clickableCursor()
            .help(sortOrder == .newest ? "当前最新任务在前" : "当前最早任务在前")
        }
        .padding(.horizontal, 14)
        .frame(height: 44)
        .overlay(alignment: .bottom) { Rectangle().fill(TermFlowPalette.divider).frame(height: 1) }
    }

    private func filterChip(_ item: TransferFilter, count: Int) -> some View {
        let isActive = filter == item
        return Button {
            filter = item
        } label: {
            HStack(spacing: 5) {
                Text(item.rawValue)
                    .font(.system(size: 10, weight: isActive ? .medium : .regular))
                Text("\(count)")
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundStyle(isActive ? TermFlowPalette.accent.opacity(0.8)
                                              : TermFlowPalette.textTertiary)
            }
            .foregroundStyle(isActive ? TermFlowPalette.accent : TermFlowPalette.textSecondary)
            .padding(.horizontal, 10)
            .frame(height: 26)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(isActive ? TermFlowPalette.accent.opacity(0.10) : Color.clear)
            )
        }
        .buttonStyle(.plain).clickableCursor()
    }

    // MARK: 列表

    @ViewBuilder
    private var jobList: some View {
        let visible = visibleJobs
        if visible.isEmpty && manager.scans.isEmpty {
            emptyState(hasAnyJob: !allJobs.isEmpty)
        } else {
            listContent(visible: visible)
        }
    }

    private func emptyState(hasAnyJob: Bool) -> some View {
        VStack(spacing: 8) {
            Image(systemName: hasAnyJob ? "line.3.horizontal.decrease.circle" : "tray")
                .font(.system(size: 30, weight: .light))
                .foregroundStyle(TermFlowPalette.textTertiary)
                .padding(.bottom, 4)
            Text(hasAnyJob ? "没有符合条件的任务" : "暂无传输任务")
                .font(.system(size: 13))
                .foregroundStyle(TermFlowPalette.textSecondary)
            if !hasAnyJob {
                Text("在终端或 SFTP 中下载/上传文件后，任务会显示在这里")
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                    .multilineTextAlignment(.center)
            }
        }
        .padding(.horizontal, 20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func listContent(visible: [TransferJob]) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(manager.scans) { scan in
                        scanRow(scan)
                        Rectangle().fill(TermFlowPalette.divider.opacity(0.6)).frame(height: 0.5)
                    }
                    ForEach(visible) { job in
                        jobBlock(job)
                    }
                }
                .padding(.bottom, 4)
            }
            .frame(maxHeight: .infinity)
            .onAppear {
                guard let focusJobID else { return }
                expandedJobID = focusJobID
                proxy.scrollTo(focusJobID, anchor: .center)
            }
        }
    }

    @ViewBuilder
    private func jobBlock(_ job: TransferJob) -> some View {
        row(job)
        if expandedJobID == job.id {
            TransferJobDetailView(job: job)
        }
        Rectangle().fill(TermFlowPalette.divider.opacity(0.6)).frame(height: 0.5)
    }

    private func scanRow(_ scan: TransferScanActivity) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass.circle")
                .font(.system(size: 15))
                .foregroundStyle(TermFlowPalette.statusInfo)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text("\(scan.phaseLabel)：\(scan.rootName)")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(TermFlowPalette.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(scan.kindLabel)
                        .font(.system(size: 9))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                    Spacer(minLength: 4)
                }
                Text(scan.summaryLine)
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                ProgressView()
                    .progressViewStyle(.linear)
                    .controlSize(.small)
                    .frame(height: 3)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }

    private func row(_ job: TransferJob) -> some View {
        let hovering = hoveredJobID == job.id
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 10) {
                Image(systemName: iconName(job))
                    .font(.system(size: 15))
                    .foregroundStyle(iconColor(job))
                    .frame(width: 18)

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(job.sourceName)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(TermFlowPalette.textPrimary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text(job.displayStateLabel)
                            .font(.system(size: 9))
                            .foregroundStyle(stateColor(job))
                        Spacer(minLength: 4)
                        Text(speedText(job))
                            .font(.system(size: 9, design: .monospaced))
                            .foregroundStyle(TermFlowPalette.textTertiary)
                    }

                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule().fill(TermFlowPalette.panelSubBackground)
                            Capsule().fill(job.state.isFailed ? TermFlowPalette.statusError
                                                             : TermFlowPalette.accent)
                                .frame(width: geo.size.width * job.progress)
                        }
                    }
                    .frame(height: 3)

                    HStack(spacing: 6) {
                        if !(job.stage != nil && job.totalBytes == nil) {
                            Text("\(MonitorFormatting.bytesText(job.transferredBytes)) / \(job.totalBytes.map { MonitorFormatting.bytesText($0) } ?? "—")")
                                .font(.system(size: 9, design: .monospaced))
                                .foregroundStyle(TermFlowPalette.textTertiary)
                            if let eta = job.etaSeconds {
                                Text("· 剩余 \(etaText(eta))")
                                    .font(.system(size: 9, design: .monospaced))
                                    .foregroundStyle(TermFlowPalette.textTertiary)
                            }
                        }
                        Spacer(minLength: 4)
                        if hovering {
                            actions(job)
                        } else {
                            Text(job.protocolKind.label)
                                .font(.system(size: 8, weight: .medium))
                                .foregroundStyle(TermFlowPalette.textTertiary)
                                .padding(.horizontal, 4)
                                .padding(.vertical, 1)
                                .background(Capsule().fill(TermFlowPalette.panelSubBackground))
                            Text(job.kindLabel)
                                .font(.system(size: 9))
                                .foregroundStyle(TermFlowPalette.textTertiary)
                        }
                    }

                    if let stage = job.stage, job.state == .running, job.totalBytes == nil {
                        Text(job.stageNote ?? stage.label)
                            .font(.system(size: 9))
                            .foregroundStyle(TermFlowPalette.textTertiary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }

                    if case .failed(let message) = job.state {
                        Text(message)
                            .font(.system(size: 9))
                            .foregroundStyle(TermFlowPalette.statusError)
                            .lineLimit(2)
                            .truncationMode(.middle)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(hovering ? TermFlowPalette.rowHover : Color.clear)
        .contentShape(Rectangle())
        .onTapGesture {
            expandedJobID = expandedJobID == job.id ? nil : job.id
        }
        .onHover { hoveredJobID = $0 ? job.id : (hoveredJobID == job.id ? nil : hoveredJobID) }
        .help(tooltip(job))
    }

    @ViewBuilder
    private func actions(_ job: TransferJob) -> some View {
        HStack(spacing: 4) {
            if job.state.isPausable {
                actionButton("pause", "暂停") { manager.pause(job.id) }
            }
            if job.state == .paused || job.state == .interrupted {
                actionButton("play", "继续") { manager.resume(job.id) }
            }
            if job.state.isRetryable || job.state == .cancelled {
                actionButton("arrow.clockwise", "重试") { manager.retry(job.id) }
            }
            if job.state.isCancellable {
                actionButton("xmark", "取消") { manager.cancel(job.id) }
            }
        }
    }

    private func actionButton(_ symbol: String, _ help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 9, weight: .semibold))
                .frame(width: 20, height: 18)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(TermFlowPalette.textSecondary)
        .clickableCursor()
        .help(help)
    }

    // MARK: 底部

    private var footer: some View {
        HStack(spacing: 14) {
            stat("checkmark.circle", TermFlowPalette.statusOK, "完成 \(doneCount)")
            stat("exclamationmark.circle", TermFlowPalette.statusError, "失败 \(failedCount)")
            let doneBytes = allJobs.filter { $0.state == .done }.reduce(UInt64(0)) { $0 + $1.transferredBytes }
            Text("累计 \(doneBytes > 0 ? MonitorFormatting.bytesText(doneBytes) : "-")")
                .font(.system(size: 10))
                .foregroundStyle(TermFlowPalette.textTertiary)
            Spacer(minLength: 8)
            Button {
                clearConfirm = true
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "trash")
                        .font(.system(size: 10))
                    Text("清空历史")
                        .font(.system(size: 10))
                }
                .foregroundStyle(clearableCount == 0 ? TermFlowPalette.textTertiary.opacity(0.5)
                                                     : TermFlowPalette.textSecondary)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .clickableCursor()
            .disabled(clearableCount == 0)
            .help("只删除已完成 / 失败 / 已取消的任务，进行中与等待中的任务保留")
        }
        .padding(.horizontal, 18)
        .frame(height: 46)
        .background(TermFlowPalette.panelBackground)
        .overlay(alignment: .top) { Rectangle().fill(TermFlowPalette.divider).frame(height: 1) }
    }

    private func stat(_ icon: String, _ color: Color, _ text: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon)
                .font(.system(size: 10))
                .foregroundStyle(color)
            Text(text)
                .font(.system(size: 9.5))
                .foregroundStyle(TermFlowPalette.textSecondary)
        }
    }

    // MARK: 辅助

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

    private func stateColor(_ job: TransferJob) -> Color {
        switch job.state {
        case .done: return TermFlowPalette.statusOK
        case .failed: return TermFlowPalette.statusError
        case .running: return TermFlowPalette.accent
        case .queued: return TermFlowPalette.textTertiary
        case .cancelling, .pausing, .paused: return TermFlowPalette.statusWarn
        case .cancelled, .interrupted: return TermFlowPalette.textTertiary
        }
    }

    private func speedText(_ job: TransferJob) -> String {
        guard job.state == .running, job.bytesPerSecond > 0 else { return "" }
        return "\(MonitorFormatting.bytesText(UInt64(job.bytesPerSecond)))/s"
    }

    private func etaText(_ seconds: Double) -> String {
        if seconds < 60 { return "\(Int(seconds)) 秒" }
        if seconds < 3600 { return "\(Int(seconds / 60)) 分" }
        return String(format: "%.1f 时", seconds / 3600)
    }

    private func tooltip(_ job: TransferJob) -> String {
        var lines = ["\(job.sourceLabel) → \(job.targetLabel)"]
        if case .failed(let message) = job.state { lines.append("错误：\(message)") }
        return lines.joined(separator: "\n")
    }
}

// MARK: - 任务展示辅助

private extension TransferJob {
    var kindLabel: String {
        switch kind {
        case .upload: return "上传"
        case .download: return "下载"
        case .remoteToRemote: return "主机间中继"
        case .localCopy: return "本机复制"
        }
    }
}

