import SwiftUI

// MARK: - 传输中心浮层（v0.28.9）
// 用户反馈（截图_20261109_173615_552）：底部全局状态条与快捷命令栏移除后，
// 传输进度入口移到左侧导航栏按钮，点击以浮层弹窗展示——样式参照用户提供的
// 参考截图：标题区（图标+标题+统计+关闭）/ 筛选标签（全部·传输中·等待中·
// 已完成·失败 + 倒序）/ 任务列表（文件名/进度条/字节/状态/速率）/ 空态 /
// 底部统计（完成·失败·累计 + 清空历史）。
// 数据源：主窗口 tabs 的 SFTP 文件会话 + 独立 SFTP 浏览器窗口的会话
// （appState.sidebarFileSessions）去重聚合；任务行持有 @ObservedObject 会话，
// transfers 为 @Published → 进度/速率实时刷新。

/// 筛选标签（参考截图的 6 类去掉「已取消」——现有 TransferJob.State 无此态，
/// 不虚构功能；排队中 → 展示文案「等待中」对齐参考截图）
enum TransferFilter: String, CaseIterable {
    case all = "全部"
    case running = "传输中"
    case queued = "等待中"
    case done = "已完成"
    case failed = "失败"

    func matches(_ job: TransferJob) -> Bool {
        switch self {
        case .all: return true
        case .running: return job.state == .running
        case .queued: return job.state == .queued
        case .done: return job.state == .done
        case .failed: return job.state.isFailed
        }
    }
}

struct TransferCenterView: View {
    @ObservedObject var appState: AppState
    var onClose: () -> Void

    @State private var filter: TransferFilter = .all
    /// 默认倒序（新任务在前；参考截图「倒序」为默认激活态）
    @State private var reverseOrder = true

    /// 聚合的文件会话（tabs + 独立窗口，按会话 id 去重）
    private var fileSessions: [SFTPSession] {
        let fromTabs = appState.openTabs.compactMap {
            if case .files(let s) = $0 { return s } else { return nil }
        }
        let fromWindows = Array(appState.sidebarFileSessions.values)
        var seen = Set<UUID>()
        var sessions: [SFTPSession] = []
        for session in fromTabs + fromWindows where !seen.contains(session.id) {
            seen.insert(session.id)
            sessions.append(session)
        }
        return sessions
    }

    private var allJobs: [TransferJob] {
        fileSessions.flatMap(\.transfers)
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            filterBar
            jobList
            footer
        }
        .frame(width: 420)
        // v0.28.132：作为系统 Popover 的内容展示，边框/圆角/阴影由系统 popover 提供，
        // 这里只铺内容底色（自绘描边会与 popover 边框重叠成双线）
        .background(TermFlowPalette.panelBackground)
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
            closeButton
        }
        .padding(.horizontal, 12)
        .frame(height: 44)
        .background(TermFlowPalette.panelSubBackground)
        .overlay(alignment: .bottom) { Rectangle().fill(TermFlowPalette.divider).frame(height: 1) }
    }

    private var subtitleText: String {
        let jobs = allJobs
        let running = jobs.filter { $0.state == .running }.count
        let queued = jobs.filter { $0.state == .queued }.count
        let totalSpeed = jobs.reduce(0.0) { $0 + $1.bytesPerSecond }
        return "\(running) 个进行中 · \(MonitorFormatting.bytesText(UInt64(totalSpeed)))/s · \(queued) 等待"
    }

    private var closeButton: some View {
        TermFlowIconButton(systemImage: "xmark", size: .compact, help: "关闭（Esc）", action: onClose)
    }

    // MARK: 筛选标签

    private var filterBar: some View {
        HStack(spacing: 6) {
            // 筛选标签数量随任务数增长（如「已完成 128」），窄浮层里会挤掉右侧按钮；
            // 改为横向滚动，按钮固定在最右。
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(TransferFilter.allCases, id: \.self) { item in
                        let count = allJobs.filter { item.matches($0) }.count
                        filterChip(item, count: count)
                    }
                }
            }
            reverseButton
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
                    Capsule().fill(isActive ? TermFlowPalette.accent.opacity(TermFlowControlTokens.fillAlpha) : TermFlowPalette.panelSubBackground)
                )
                .overlay(Capsule().strokeBorder(isActive ? TermFlowPalette.accent.opacity(0.4) : TermFlowPalette.divider, lineWidth: 0.5))
        }
        .buttonStyle(.plain).clickableCursor()
    }

    private var reverseButton: some View {
        TermFlowIconButton(systemImage: "arrow.up.arrow.down",
                           size: .compact,
                           isActive: reverseOrder,
                           help: reverseOrder ? "当前新任务在前（点击改正序）" : "当前旧任务在前（点击改倒序）") {
            reverseOrder.toggle()
        }
    }

    // MARK: 任务列表 / 空态

    @ViewBuilder
    private var jobList: some View {
        let visible = fileSessions.filter { session in
            session.transfers.contains { filter.matches($0) }
        }
        if visible.isEmpty {
            VStack(spacing: 8) {
                Image(systemName: "folder")
                    .font(.system(size: 28, weight: .light))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                Text("暂无传输任务")
                    .font(.system(size: 12))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                Text("在终端或 SFTP 中下载/上传文件后，任务会显示在这里")
                    .font(.system(size: 9))
                    .foregroundStyle(TermFlowPalette.textTertiary)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 170)
        } else {
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(visible) { session in
                        TransferCenterSessionSection(session: session, filter: filter, reverseOrder: reverseOrder)
                    }
                }
                .padding(.vertical, 4)
            }
            // 列表高度按可见任务数收缩，超过上限再滚动：
            // 固定 maxHeight 会让少量任务也留出大片空白，同时超出部分被直接裁掉。
            .frame(height: listHeight)
        }
    }

    /// 单行约 48pt；最少 48（一行），最多 320（约 6 行）
    private var listHeight: CGFloat {
        let count = fileSessions.reduce(0) { partial, session in
            partial + session.transfers.filter { filter.matches($0) }.count
        }
        return min(CGFloat(count) * 48 + 8, 320)
    }

    // MARK: 底部统计

    private var footer: some View {
        HStack(spacing: 12) {
            HStack(spacing: 4) {
                Image(systemName: "checkmark.circle")
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.statusOK)
                Text("完成 \(allJobs.filter { $0.state == .done }.count)")
                    .font(.system(size: 9.5))
                    .foregroundStyle(TermFlowPalette.textSecondary)
            }
            HStack(spacing: 4) {
                Image(systemName: "exclamationmark.circle")
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.statusError)
                Text("失败 \(allJobs.filter { $0.state.isFailed }.count)")
                    .font(.system(size: 9.5))
                    .foregroundStyle(TermFlowPalette.textSecondary)
            }
            Text("累计 \(MonitorFormatting.bytesText(allJobs.reduce(0) { $0 + $1.transferredBytes }))")
                .font(.system(size: 9.5))
                .foregroundStyle(TermFlowPalette.textTertiary)
            Spacer(minLength: 8)
            clearHistoryButton
        }
        .padding(.horizontal, 12)
        // 30pt 高度装不下 28pt 按钮，且圆角会切掉按钮下沿；抬高到底部留白充足
        .frame(height: 40)
        .background(TermFlowPalette.panelSubBackground)
        .overlay(alignment: .top) { Rectangle().fill(TermFlowPalette.divider).frame(height: 1) }
    }

    private var clearHistoryButton: some View {
        Button(role: .destructive) {
            fileSessions.forEach { $0.clearFinishedTransfers() }
        } label: {
            Label("清空历史", systemImage: "trash")
                .font(.system(size: 10))
        }
        .buttonStyle(TermFlowPageButtonStyle(kind: .standard))
        .controlSize(.small)
        .clickableCursor()
        .help("移除已完成/失败的历史任务（传输中的保留）")
    }
}

// MARK: - 会话分组（@ObservedObject 会话 → transfers @Published 实时刷新；
// 多会话任务并列平铺，不画分组头——传输中心以任务为主体）

private struct TransferCenterSessionSection: View {
    @ObservedObject var session: SFTPSession
    let filter: TransferFilter
    let reverseOrder: Bool

    var body: some View {
        let jobs = session.transfers.filter { filter.matches($0) }
        let ordered = reverseOrder ? Array(jobs.reversed()) : jobs
        ForEach(ordered) { job in
            TransferCenterJobRow(job: job)
        }
    }
}

// MARK: - 单条任务行

private struct TransferCenterJobRow: View {
    let job: TransferJob

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: job.kind == .upload ? "arrow.up.circle" : "arrow.down.circle")
                .font(.system(size: 15))
                .foregroundStyle(job.kind == .upload ? TermFlowPalette.chartYellow : TermFlowPalette.statusInfo)

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(job.sourceName)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(TermFlowPalette.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(job.state.label)
                        .font(.system(size: 9))
                        .foregroundStyle(stateColor)
                    Spacer()
                    Text(speedText)
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                }
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(TermFlowPalette.panelSubBackground)
                        Capsule().fill(job.state.isFailed ? TermFlowPalette.statusError : TermFlowPalette.accent)
                            .frame(width: geo.size.width * job.progress)
                    }
                }
                .frame(height: 3)
                HStack(spacing: 4) {
                    Text("\(MonitorFormatting.bytesText(job.transferredBytes)) / \(job.totalBytes.map { MonitorFormatting.bytesText($0) } ?? "—")")
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
    }

    private var stateColor: Color {
        switch job.state {
        case .done: return TermFlowPalette.statusOK
        case .failed: return TermFlowPalette.statusError
        case .running: return TermFlowPalette.accent
        case .queued: return TermFlowPalette.textTertiary
        }
    }

    private var speedText: String {
        guard job.state == .running, job.bytesPerSecond > 0 else { return "" }
        return "\(MonitorFormatting.bytesText(UInt64(job.bytesPerSecond)))/s"
    }
}
