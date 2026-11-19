import SwiftUI

// MARK: - 传输中心浮层（v0.28.9；TF-FMTS 升级）
//
// 数据源已从「各会话 transfers 聚合」切换为 `TransferManager.jobs`：
//  - 任务生命周期独立于会话/视图，关闭本浮层不影响传输；
//  - 多会话统一展示；失败/取消的任务可单独重试；
//  - 历史来自 SQLite（重启后仍可查），不再依赖会话是否存活。
//
// `appState` 保留在签名中用于既有调用点兼容；任务数据不再从会话聚合。

/// 筛选标签（新增「已取消」；paused/interrupted 归入「等待中」）
enum TransferFilter: String, CaseIterable {
    case all = "全部"
    case running = "传输中"
    case queued = "等待中"
    case done = "已完成"
    case failed = "失败"
    case cancelled = "已取消"

    func matches(_ job: TransferJob) -> Bool {
        switch self {
        case .all: return true
        case .running:
            switch job.state {
            case .running, .pausing, .cancelling: return true
            default: return false
            }
        case .queued:
            switch job.state {
            case .queued, .paused, .interrupted: return true
            default: return false
            }
        case .done: return job.state == .done
        case .failed: return job.state.isFailed
        case .cancelled: return job.state == .cancelled
        }
    }
}

struct TransferCenterView: View {
    @ObservedObject var appState: AppState
    @ObservedObject private var manager: TransferManager
    var onClose: () -> Void

    @State private var filter: TransferFilter = .all
    /// 默认倒序（新任务在前）
    @State private var reverseOrder = true
    @State private var hoveredJobID: UUID?
    /// 按创建日期分组（今天/昨天/…）；关闭时退化为平铺列表
    @State private var groupByDate = true
    /// 解除隔离被拒时的说明（不静默失败）
    @State private var quarantineError: String?

    /// `manager` 可注入：快照测试与预览需要一份带样例任务、不启动传输的实例
    init(appState: AppState,
         onClose: @escaping () -> Void,
         manager: TransferManager = .shared) {
        self.appState = appState
        self._manager = ObservedObject(wrappedValue: manager)
        self.onClose = onClose
    }

    private var allJobs: [TransferJob] { manager.jobs }

    var body: some View {
        VStack(spacing: 0) {
            header
            filterBar
            quarantineSection
            jobList
            footer
        }
        .frame(width: 460)
        .background(TermFlowPalette.panelBackground)
        .onAppear { manager.ensureBootstrap() }
        // Esc 关闭（隐藏按钮承载快捷键）
        .background(
            Button("") { onClose() }
                .keyboardShortcut(.cancelAction)
                .opacity(0).frame(width: 0, height: 0).accessibilityHidden(true)
        )
    }

    // MARK: 标题区

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: "arrow.up.arrow.down")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(TermFlowPalette.accent)
            VStack(alignment: .leading, spacing: 2) {
                Text("传输中心")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(TermFlowPalette.textPrimary)
                Text(subtitleText)
                    .font(.system(size: 9))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                    .lineLimit(1)
            }
            Spacer()
            TermFlowIconButton(systemImage: "xmark", size: .compact, help: "关闭（Esc）", action: onClose)
        }
        .padding(.horizontal, 12)
        .frame(height: 44)
        .background(TermFlowPalette.panelSubBackground)
        .overlay(alignment: .bottom) { Rectangle().fill(TermFlowPalette.divider).frame(height: 1) }
    }

    private var subtitleText: String {
        let jobs = allJobs
        let running = jobs.filter { $0.state == .running }.count
        let queued = jobs.filter { $0.state == .queued || $0.state == .paused }.count
        let totalSpeed = jobs.filter { $0.state == .running }.reduce(0.0) { $0 + $1.bytesPerSecond }
        return "\(running) 个进行中 · \(MonitorFormatting.bytesText(UInt64(totalSpeed)))/s · \(queued) 等待"
    }

    // MARK: 筛选

    private var filterBar: some View {
        HStack(spacing: 6) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(TransferFilter.allCases, id: \.self) { item in
                        filterChip(item, count: allJobs.filter { item.matches($0) }.count)
                    }
                }
            }
            TermFlowIconButton(systemImage: "calendar",
                               size: .compact,
                               isActive: groupByDate,
                               help: groupByDate ? "当前按日期分组" : "当前平铺显示") {
                groupByDate.toggle()
            }
            TermFlowIconButton(systemImage: "arrow.up.arrow.down",
                               size: .compact,
                               isActive: reverseOrder,
                               help: reverseOrder ? "当前新任务在前" : "当前旧任务在前") {
                reverseOrder.toggle()
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 36)
        .overlay(alignment: .bottom) { Rectangle().fill(TermFlowPalette.divider).frame(height: 1) }
    }

    private func filterChip(_ item: TransferFilter, count: Int) -> some View {
        let isActive = filter == item
        return Button {
            filter = item
        } label: {
            Text("\(item.rawValue) \(count)")
                .font(.system(size: 10))
                .foregroundStyle(isActive ? TermFlowPalette.accent : TermFlowPalette.textSecondary)
                .padding(.horizontal, TermFlowControlTokens.gapMD)
                .frame(height: TermFlowControlTokens.controlStandard)
                .background(
                    Capsule().fill(isActive ? TermFlowPalette.accent.opacity(TermFlowControlTokens.fillAlpha)
                                            : TermFlowPalette.panelSubBackground)
                )
                .overlay(Capsule().strokeBorder(isActive ? TermFlowPalette.accent.opacity(0.4)
                                                         : TermFlowPalette.divider, lineWidth: 0.5))
        }
        .buttonStyle(.plain).clickableCursor()
    }

    // MARK: 隔离目标（D-3）

    /// 目标级隔离的可见入口：为什么隔离、哪台服务器、哪个任务、
    /// 以及「解除」按钮 —— 解除需要证明旧连接已关闭，拿不到证据就拒绝并说明原因。
    @ViewBuilder
    private var quarantineSection: some View {
        if !manager.quarantines.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.shield")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(TermFlowPalette.statusError)
                    Text("已隔离的目标（\(manager.quarantines.count)）")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(TermFlowPalette.textPrimary)
                    Spacer()
                }
                ForEach(manager.quarantines) { record in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(record.displayTitle)
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(TermFlowPalette.textPrimary)
                            .lineLimit(2)
                            .textSelection(.enabled)
                        Text(record.reason)
                            .font(.system(size: 9))
                            .foregroundStyle(TermFlowPalette.textSecondary)
                            .lineLimit(2)
                        HStack(spacing: 6) {
                            Text(record.restoredFromPreviousRun ? "上次运行遗留" : "本运行触发")
                                .font(.system(size: 8))
                                .foregroundStyle(TermFlowPalette.textTertiary)
                            Spacer()
                            Button("解除隔离") {
                                let session = record.sessionConfigID.flatMap { appState.sidebarFiles(for: $0) }
                                if let reason = manager.releaseQuarantine(record.id, session: session) {
                                    quarantineError = reason
                                } else {
                                    quarantineError = nil
                                }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                        }
                    }
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 6).fill(TermFlowPalette.panelSubBackground))
                    .overlay(RoundedRectangle(cornerRadius: 6)
                        .strokeBorder(TermFlowPalette.statusError.opacity(0.35), lineWidth: 0.5))
                }
                if let quarantineError {
                    Text(quarantineError)
                        .font(.system(size: 9))
                        .foregroundStyle(TermFlowPalette.statusError)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .overlay(alignment: .bottom) { Rectangle().fill(TermFlowPalette.divider).frame(height: 1) }
        }
    }

    // MARK: 列表

    @ViewBuilder
    private var jobList: some View {
        let visible = allJobs.filter { filter.matches($0) }
        let ordered = reverseOrder ? visible : Array(visible.reversed())
        if ordered.isEmpty {
            VStack(spacing: 8) {
                Image(systemName: "folder")
                    .font(.system(size: 28, weight: .light))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                Text("暂无传输任务")
                    .font(.system(size: 12))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                Text("在终端或 SFTP 中上传/下载文件后，任务会显示在这里")
                    .font(.system(size: 9))
                    .foregroundStyle(TermFlowPalette.textTertiary)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 170)
        } else if groupByDate {
            let groups = TransferDateGrouping.groups(ordered)
            ScrollView {
                LazyVStack(spacing: 0, pinnedViews: [.sectionHeaders]) {
                    ForEach(groups) { group in
                        Section {
                            ForEach(group.jobs) { job in
                                row(job)
                                Rectangle()
                                    .fill(TermFlowPalette.divider.opacity(0.6))
                                    .frame(height: 0.5)
                            }
                        } header: {
                            groupHeader(group.title, count: group.jobs.count)
                        }
                    }
                }
                .padding(.bottom, 4)
            }
            .frame(height: listHeight(count: ordered.count))
        } else {
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(Array(ordered.enumerated()), id: \.element.id) { _, job in
                        row(job)
                        Rectangle().fill(TermFlowPalette.divider.opacity(0.6)).frame(height: 0.5)
                    }
                }
                .padding(.vertical, 4)
            }
            .frame(height: listHeight(count: ordered.count))
        }
    }

    /// 日期分组标题（吸顶；带该组任务数）
    private func groupHeader(_ title: String, count: Int) -> some View {
        HStack(spacing: 6) {
            Text(title)
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(TermFlowPalette.textSecondary)
            Text("\(count)")
                .font(.system(size: 9, design: .monospaced))
                .foregroundStyle(TermFlowPalette.textTertiary)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
        .background(TermFlowPalette.panelSubBackground)
        .overlay(alignment: .bottom) {
            Rectangle().fill(TermFlowPalette.divider.opacity(0.6)).frame(height: 0.5)
        }
    }

    private func listHeight(count: Int) -> CGFloat {
        min(CGFloat(count) * 58 + 8, 340)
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
                        Text(job.state.label)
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
                        Text("\(MonitorFormatting.bytesText(job.transferredBytes)) / \(job.totalBytes.map { MonitorFormatting.bytesText($0) } ?? "—")")
                            .font(.system(size: 9, design: .monospaced))
                            .foregroundStyle(TermFlowPalette.textTertiary)
                        if let eta = job.etaSeconds {
                            Text("· 剩余 \(etaText(eta))")
                                .font(.system(size: 9, design: .monospaced))
                                .foregroundStyle(TermFlowPalette.textTertiary)
                        }
                        Spacer(minLength: 4)
                        if hovering {
                            actions(job)
                        } else {
                            Text(job.kindLabel)
                                .font(.system(size: 9))
                                .foregroundStyle(TermFlowPalette.textTertiary)
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(hovering ? TermFlowPalette.rowHover : Color.clear)
        .contentShape(Rectangle())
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
        HStack(spacing: 12) {
            stat("checkmark.circle", TermFlowPalette.statusOK,
                 "完成 \(allJobs.filter { $0.state == .done }.count)")
            stat("exclamationmark.circle", TermFlowPalette.statusError,
                 "失败 \(allJobs.filter { $0.state.isFailed }.count)")
            Text("累计 \(MonitorFormatting.bytesText(allJobs.filter { $0.state == .done }.reduce(UInt64(0)) { $0 + $1.transferredBytes }))")
                .font(.system(size: 9.5))
                .foregroundStyle(TermFlowPalette.textTertiary)
            Spacer(minLength: 8)
            Button(role: .destructive) {
                manager.clearFinished()
            } label: {
                Label("清空历史", systemImage: "trash")
                    .font(.system(size: 10))
            }
            .buttonStyle(TermFlowPageButtonStyle(kind: .standard))
            .controlSize(.small)
            .clickableCursor()
            .help("移除已完成/失败/已取消的任务（进行中保留）")
        }
        .padding(.horizontal, 12)
        .frame(height: 40)
        .background(TermFlowPalette.panelSubBackground)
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
        }
    }

    private func iconColor(_ job: TransferJob) -> Color {
        switch job.kind {
        case .upload: return TermFlowPalette.chartYellow
        case .download: return TermFlowPalette.statusInfo
        case .remoteToRemote: return TermFlowPalette.accent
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
        if !job.atomicReplace { lines.append("注意：目标文件系统不支持原子替换，已降级") }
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
        }
    }
}
