import SwiftUI
import AppKit

// MARK: - 文件工作区底部传输列表（截图版）
//
// 三点约束不变：
//  1. 数据只来自 `TransferManager.jobs`（统一传输系统），不建第二套队列；
//  2. 所有操作直接调用 TransferManager（pause/resume/cancel/retry），不另建状态机；
//  3. 进度/速率/剩余时间全部取任务真实字段，未知就不显示（不造数）。
//
// 布局：拖动条 → 卡片（标题行 + 列头 + 任务行）。
// 列：名称 | 状态 | 大小 | 发送路径 | 接收路径 | 操作。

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
            card
        }
        .frame(height: layout.collapsed ? headerHeight : layout.resolvedHeight)
    }

    /// 卡片（截图版）：白色圆角面板 + 细边框
    private var card: some View {
        VStack(spacing: 0) {
            header
            if !layout.collapsed {
                columnHeader
                list
            }
        }
        .background(TermFlowPalette.panelBackground)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(TermFlowPalette.divider, lineWidth: 0.5)
        )
    }

    private var headerHeight: CGFloat { 44 }

    // MARK: 拖动分隔线

    private var resizeHandle: some View {
        ZStack {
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

    // MARK: 标题行

    private var header: some View {
        HStack(spacing: 8) {
            Text("传输列表")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(TermFlowPalette.textPrimary)

            Text(summaryText)
                .font(.system(size: 11))
                .foregroundStyle(TermFlowPalette.textTertiary)
                .lineLimit(1)
                .truncationMode(.tail)
                .fixedSize()

            Spacer(minLength: 8)

            if !layout.collapsed {
                filterMenu
                bulkButton("全部开始", icon: "play.circle", enabled: hasResumable) { resumeAll() }
                bulkButton("全部暂停", icon: "pause.circle", enabled: hasPausable) { pauseAll() }
                bulkButton("全部取消", icon: "xmark.circle", enabled: hasCancellable) { cancelAll() }
                bulkButton("清除完成任务", icon: "trash", enabled: hasFinished) { clearFinished() }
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

    /// 截图里的计数口径：已完成条数（「已传输 N 个文件」）
    private var summaryText: String {
        let done = allJobs.filter { $0.state == .done }.count
        let running = allJobs.filter { $0.state == .running }.count
        var parts = ["已传输 \(done) 个文件"]
        if running > 0 { parts.append("\(running) 进行中") }
        return parts.joined(separator: " · ")
    }

    /// 筛选（原分段控件收进菜单，截图标题行只放批量按钮）
    private var filterMenu: some View {
        Menu {
            ForEach(TransferFilter.allCases, id: \.self) { item in
                Button {
                    filter = item
                } label: {
                    let count = allJobs.filter { item.matches($0) }.count
                    if filter == item {
                        Label("\(item.rawValue)（\(count)）", systemImage: "checkmark")
                    } else {
                        Text("\(item.rawValue)（\(count)）")
                    }
                }
            }
        } label: {
            Image(systemName: filter == .all ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill")
                .font(.system(size: 11))
                .foregroundStyle(filter == .all ? TermFlowPalette.textSecondary : TermFlowPalette.accent)
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .menuIndicator(.hidden)
        .clickableCursor()
        .help("筛选：\(filter.rawValue)")
    }

    private func bulkButton(_ title: String,
                            icon: String,
                            enabled: Bool,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 9.5))
                Text(title)
                    .font(.system(size: 10.5))
            }
            .foregroundStyle(enabled ? TermFlowPalette.textSecondary : TermFlowPalette.textTertiary.opacity(0.55))
            .padding(.horizontal, 7)
            .frame(height: 24)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(TermFlowPalette.panelBackground)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(TermFlowPalette.divider, lineWidth: 0.5)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .clickableCursor()
        .help(title)
    }

    // MARK: 批量动作可用性（全部来自任务真实状态）

    private var hasResumable: Bool { allJobs.contains { $0.state.isResumable } }
    private var hasPausable: Bool { allJobs.contains { $0.state.isPausable || $0.state == .queued } }
    private var hasCancellable: Bool { allJobs.contains { $0.state.isCancellable } }
    private var hasFinished: Bool { allJobs.contains { $0.isTerminal } }

    private func resumeAll() {
        for job in allJobs where job.state.isResumable {
            manager.resume(job.id)
        }
    }

    private func pauseAll() {
        for job in allJobs where job.state.isPausable || job.state == .queued {
            manager.pause(job.id)
        }
    }

    private func cancelAll() {
        for job in allJobs where job.state.isCancellable {
            manager.cancel(job.id)
        }
    }

    private func clearFinished() {
        manager.clearFinished(scope: .workspace, workspaceID: workspaceID)
    }

    // MARK: 列头

    private static let stateWidth: CGFloat = 124
    private static let sizeWidth: CGFloat = 84
    private static let actionWidth: CGFloat = 64

    private var columnHeader: some View {
        HStack(spacing: 10) {
            Text("名称")
                .frame(maxWidth: .infinity, alignment: .leading)
            Text("状态")
                .frame(width: Self.stateWidth, alignment: .leading)
            Text("大小")
                .frame(width: Self.sizeWidth, alignment: .trailing)
            Text("发送路径")
                .frame(maxWidth: .infinity, alignment: .leading)
            Text("接收路径")
                .frame(maxWidth: .infinity, alignment: .leading)
            Text("操作")
                .frame(width: Self.actionWidth, alignment: .trailing)
        }
        .font(.system(size: 10.5))
        .foregroundStyle(TermFlowPalette.textSecondary)
        .padding(.horizontal, 12)
        .frame(height: 26)
        .background(TermFlowPalette.panelSubBackground)
        .overlay(alignment: .bottom) {
            Rectangle().fill(TermFlowPalette.divider).frame(height: 0.5)
        }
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
                Text("\(scan.phaseLabel)：\(scan.rootName)")
                    .font(.system(size: 10.5))
                    .foregroundStyle(TermFlowPalette.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)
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
        .frame(height: 34)
        .overlay(alignment: .bottom) {
            Rectangle().fill(TermFlowPalette.divider.opacity(0.5)).frame(height: 0.5)
        }
    }

    private func row(_ job: TransferJob) -> some View {
        HStack(spacing: 10) {
            HStack(spacing: 6) {
                FileGlyph(name: job.sourceName,
                          isDirectory: job.isDirectory,
                          isSymlink: false,
                          size: 12)
                    .frame(width: 14)
                Text(job.sourceName)
                    .font(.system(size: 11))
                    .foregroundStyle(TermFlowPalette.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .help(job.sourceName)

            statusCell(job)
                .frame(width: Self.stateWidth, alignment: .leading)

            Text(sizeText(job))
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(TermFlowPalette.textTertiary)
                .frame(width: Self.sizeWidth, alignment: .trailing)

            pathCell(pathText(job, isSource: true), isRemote: sourceIsRemote(job))
                .frame(maxWidth: .infinity, alignment: .leading)

            pathCell(pathText(job, isSource: false), isRemote: targetIsRemote(job))
                .frame(maxWidth: .infinity, alignment: .leading)

            actions(job)
                .frame(width: Self.actionWidth, alignment: .trailing)
        }
        .padding(.horizontal, 12)
        .frame(height: 34)
        .overlay(alignment: .bottom) {
            Rectangle().fill(TermFlowPalette.divider.opacity(0.5)).frame(height: 0.5)
        }
    }

    // MARK: 单元格

    /// 状态：进行中显示迷你进度条 + 百分比；终态显示图标 + 真实文案
    @ViewBuilder
    private func statusCell(_ job: TransferJob) -> some View {
        switch job.state {
        case .running, .pausing, .cancelling, .queued:
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 4) {
                    Text(job.state.label)
                        .font(.system(size: 10))
                        .foregroundStyle(TermFlowPalette.textSecondary)
                    Text(percentText(job))
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                    if job.state == .running, job.bytesPerSecond > 0 {
                        Text("\(MonitorFormatting.bytesText(UInt64(job.bytesPerSecond)))/s")
                            .font(.system(size: 9, design: .monospaced))
                            .foregroundStyle(TermFlowPalette.textTertiary)
                            .lineLimit(1)
                    }
                }
                ProgressView(value: job.progress)
                    .progressViewStyle(.linear)
                    .controlSize(.mini)
            }
        default:
            HStack(spacing: 4) {
                Image(systemName: stateIcon(job.state))
                    .font(.system(size: 10))
                    .foregroundStyle(stateColor(job.state))
                Text(stateText(job))
                    .font(.system(size: 10.5))
                    .foregroundStyle(job.state.isFailed ? TermFlowPalette.statusError : TermFlowPalette.textSecondary)
                    .lineLimit(1)
            }
            .help(failureDetail(job))
        }
    }

    /// 路径单元格：远端/本机徽标 + 中间截断路径（真实路径，不缩写）
    private func pathCell(_ text: String, isRemote: Bool) -> some View {
        HStack(spacing: 4) {
            Text(isRemote ? "远端" : "本机")
                .font(.system(size: 9, weight: .medium))
                .foregroundStyle(.white)
                .padding(.horizontal, 4)
                .padding(.vertical, 1)
                .background(
                    RoundedRectangle(cornerRadius: 3, style: .continuous)
                        .fill(isRemote ? TermFlowPalette.statusOK : TermFlowPalette.textTertiary)
                )
                .fixedSize()
            Text(text.isEmpty ? "—" : text)
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(TermFlowPalette.textTertiary)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(text)
        }
    }

    private func percentText(_ job: TransferJob) -> String {
        guard job.totalBytes != nil else { return "" }
        return "\(Int((job.progress * 100).rounded()))%"
    }

    private func sizeText(_ job: TransferJob) -> String {
        if let total = job.totalBytes {
            return MonitorFormatting.bytesText(total)
        }
        if job.transferredBytes > 0 {
            return MonitorFormatting.bytesText(job.transferredBytes)
        }
        return "--"
    }

    /// 源/目标侧是否远端（由方向推导，不猜）
    private func sourceIsRemote(_ job: TransferJob) -> Bool {
        switch job.kind {
        case .upload, .localCopy: return false
        case .download, .remoteToRemote: return true
        }
    }

    private func targetIsRemote(_ job: TransferJob) -> Bool {
        switch job.kind {
        case .download, .localCopy: return false
        case .upload, .remoteToRemote: return true
        }
    }

    private func pathText(_ job: TransferJob, isSource: Bool) -> String {
        if isSource {
            return job.sourcePath ?? (job.sourceLabel.isEmpty ? job.localPath ?? "" : job.sourceLabel)
        }
        return job.targetPath ?? (job.targetLabel.isEmpty ? job.destination : job.targetLabel)
    }

    /// 终态文案按方向区分（截图口径：下载完成为「已接收」）
    private func stateText(_ job: TransferJob) -> String {
        guard job.state == .done else { return job.state.label }
        switch job.kind {
        case .download: return "已接收"
        case .upload: return "已发送"
        case .remoteToRemote: return "已送达"
        case .localCopy: return "已复制"
        }
    }

    private func stateIcon(_ state: TransferJob.State) -> String {
        switch state {
        case .done: return "checkmark.circle.fill"
        case .failed: return "exclamationmark.circle.fill"
        case .cancelled: return "slash.circle.fill"
        case .paused: return "pause.circle.fill"
        case .interrupted: return "bolt.horizontal.circle.fill"
        default: return "circle"
        }
    }

    private func stateColor(_ state: TransferJob.State) -> Color {
        if state == .done { return TermFlowPalette.statusOK }
        if state.isFailed { return TermFlowPalette.statusError }
        if state == .cancelled { return TermFlowPalette.textTertiary }
        return TermFlowPalette.textSecondary
    }

    /// 失败详情：类别 + 原始原因（tooltip）
    private func failureDetail(_ job: TransferJob) -> String {
        if case .failed(let message) = job.state {
            return TransferErrorCategory.describe(message)
        }
        return job.state.label
    }

    // MARK: 操作（全部走 TransferManager，不新增状态机）

    private func actions(_ job: TransferJob) -> some View {
        HStack(spacing: 2) {
            if let localPath = localRevealPath(job) {
                iconButton("folder", help: "在 Finder 中显示") {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: localPath)])
                }
            } else {
                Color.clear.frame(width: 20, height: 20)
            }
            if job.isTerminal {
                iconButton("trash", help: "从列表移除") {
                    manager.removeJob(job.id)
                }
            } else if job.state.isFailed {
                iconButton("arrow.clockwise", help: "重试") {
                    manager.retry(job.id, session: nil)
                }
            } else {
                Color.clear.frame(width: 20, height: 20)
            }
        }
    }

    /// 只在任务确实落在本机时提供定位（远端路径没有 Finder 语义）
    private func localRevealPath(_ job: TransferJob) -> String? {
        let candidate: String?
        switch job.kind {
        case .upload: candidate = job.sourcePath ?? job.localPath
        case .download: candidate = job.targetPath
        case .localCopy: candidate = job.targetPath ?? job.sourcePath
        case .remoteToRemote: candidate = nil
        }
        guard let path = candidate, path.hasPrefix("/") else { return nil }
        return path
    }

    private func iconButton(_ systemName: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 10, weight: .semibold))
                .frame(width: 20, height: 20)
                .termFlowIconHover(cornerRadius: 4)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .clickableCursor()
        .help(help)
    }
}
