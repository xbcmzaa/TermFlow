import SwiftUI

// MARK: - 底部全局状态条（V2.0 §2.1：TransferQueue / ConnectionStatus / Notifications）
// v0.11.1 修正（用户反馈"看不出改进"盘点产物）：本栏此前残留大量 Mock 假数据——
// 假"已连接 生产-数据库"、假"12ms"、假通知角标"3"、假传输任务，与真实会话状态混在一起
// 直接误导判断。现全部改为真实数据：
//   1) 右下角常显运行时版本号（读 CFBundleShortVersionString/CFBundleVersion，永不写死）；
//   2) 无真实会话时如实显示"未连接"，不再回退演示服务器状态；
//   3) 传输队列聚合真实 SFTP 标签的 TransferJob（进度条 + 字节 + 状态），空则如实提示；
//   4) 通知铃铛无真实通知系统前不挂假角标。

struct GlobalBottomBar: View {
    @ObservedObject var context: WorkspaceContextModel
    @ObservedObject var appState: AppState
    @State private var showTransfers = false

    var body: some View {
        HStack(spacing: 0) {
            // 传输队列入口（真实 SFTP 传输聚合）
            Button {
                showTransfers.toggle()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "arrow.up.arrow.down")
                        .font(.system(size: 11))
                    Text(transferSummary)
                        .font(.system(size: 11))
                    if let running = runningProgress {
                        GeometryReader { geo in
                            ZStack(alignment: .leading) {
                                Capsule().fill(TermFlowPalette.railBackground)
                                Capsule().fill(TermFlowPalette.accent)
                                    .frame(width: geo.size.width * running)
                            }
                        }
                        .frame(width: 64, height: 3)
                    }
                }
                .foregroundStyle(TermFlowPalette.textPrimary)
                .padding(.horizontal, 10)
                .frame(height: TermFlowPalette.bottomBarHeight)
            }
            .buttonStyle(.plain)
            .popover(isPresented: $showTransfers, arrowEdge: .top) {
                TransferQueuePopover(transfers: realTransfers)
            }
            .help("传输队列（真实 SFTP 上传/下载任务）")

            Rectangle().fill(TermFlowPalette.divider).frame(width: 1, height: 14)

            // 连接状态（真实会话；无连接如实显示未连接）
            HStack(spacing: 6) {
                Circle().fill(statusColor).frame(width: 6, height: 6)
                Text(connectionText)
                    .font(.system(size: 11))
                    .foregroundStyle(TermFlowPalette.textSecondary)
            }
            .padding(.horizontal, 10)
            .frame(height: TermFlowPalette.bottomBarHeight)
            .help("连接状态")

            Spacer()

            // 版本标识（运行时读取，所见即所跑）
            Text(versionText)
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(TermFlowPalette.textTertiary)
                .padding(.horizontal, 10)
                .help("当前运行版本（来自应用 Info.plist）")

            // 通知（真实通知系统接入前不挂角标）
            Image(systemName: "bell")
                .font(.system(size: 12))
                .foregroundStyle(TermFlowPalette.textSecondary)
                .frame(width: 28, height: TermFlowPalette.bottomBarHeight)
                .help("活动与通知")
        }
        .frame(height: TermFlowPalette.bottomBarHeight)
        .background(
            TermFlowPalette.bottomBarBackground
                .overlay(alignment: .top) { Rectangle().fill(TermFlowPalette.divider).frame(height: 1) }
        )
    }

    // MARK: 版本（v0.11.1：界面常显，杜绝"看不出跑的哪个版本"）

    private var versionText: String {
        let v = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        let b = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        switch (v, b) {
        case let (v?, b?): return "TermFlow v\(v) · build \(b)"
        case let (v?, nil): return "TermFlow v\(v)"
        default: return "TermFlow（开发运行）"
        }
    }

    // MARK: 数据摘要

    /// 活跃真实终端会话
    private var activeRealSession: TerminalSession? {
        appState.openTabs.compactMap { if case .terminal(let s) = $0 { return s } else { return nil } }
            .first { $0.id == context.activeServerID }
    }

    private var realPhaseLabel: String {
        guard let s = activeRealSession else { return "" }
        switch s.phase {
        case .connected: return "已连接"
        case .connecting: return "连接中…"
        case .reconnecting(let n): return "重连中（第 \(n) 次）"
        case .failed: return "连接失败"
        case .idle: return s.isRestored ? "待连接（恢复）" : "未连接"
        case .closed: return "已断开"
        }
    }

    private var statusColor: Color {
        guard let real = activeRealSession else { return TermFlowPalette.textTertiary }
        switch real.phase {
        case .connected: return TermFlowPalette.statusOK
        case .connecting, .reconnecting: return TermFlowPalette.statusWarn
        case .failed: return TermFlowPalette.statusError
        case .idle, .closed: return TermFlowPalette.textTertiary
        }
    }

    private var connectionText: String {
        if let real = activeRealSession {
            return "\(real.config.displayName) · \(real.config.username)@\(real.config.host) · \(realPhaseLabel)"
        }
        return "未连接"
    }

    // MARK: 真实传输（聚合所有 SFTP 文件标签）

    private var realTransfers: [TransferJob] {
        appState.openTabs.compactMap { if case .files(let s) = $0 { return s } else { return nil } }
            .flatMap(\.transfers)
    }

    private var transferSummary: String {
        let running = realTransfers.filter { $0.state == .running }.count
        let total = realTransfers.filter { $0.state != .done }.count
        if total == 0 { return "无传输任务" }
        return "\(total) 项任务\(running > 0 ? " · \(running) 传输中" : "")"
    }

    private var runningProgress: Double? {
        realTransfers.first { $0.state == .running }?.progress
    }
}

// MARK: - 传输队列 Popover（真实 TransferJob；进度与状态实时）

private struct TransferQueuePopover: View {
    let transfers: [TransferJob]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("传输队列")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(TermFlowPalette.textPrimary)
                Spacer()
                Text("\(transfers.filter { $0.state != .done }.count) 项进行中")
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textSecondary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)

            Divider().overlay(TermFlowPalette.divider)

            if transfers.isEmpty {
                Text("暂无传输任务——在 SFTP 浏览器中上传/下载，任务与实时进度会显示在这里")
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                    .padding(12)
            } else {
                ForEach(transfers) { job in
                    TransferJobRow(job: job)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 4)
                }
            }
        }
        .frame(width: 320)
        .background(TermFlowPalette.controlBackground)
    }
}

private struct TransferJobRow: View {
    let job: TransferJob

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: job.kind == .upload ? "arrow.up.circle" : "arrow.down.circle")
                .font(.system(size: 16))
                .foregroundStyle(job.kind == .upload ? TermFlowPalette.chartYellow : TermFlowPalette.statusInfo)

            VStack(alignment: .leading, spacing: 3) {
                Text(job.sourceName)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(TermFlowPalette.textPrimary)
                    .lineLimit(1)
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(TermFlowPalette.panelSubBackground)
                        Capsule().fill(job.state.isFailed ? TermFlowPalette.statusError : TermFlowPalette.accent)
                            .frame(width: geo.size.width * job.progress)
                    }
                }
                .frame(height: 3)
            }

            Spacer(minLength: 8)

            VStack(alignment: .trailing, spacing: 2) {
                Text(job.state.label)
                    .font(.system(size: 10))
                    .foregroundStyle(job.state.isFailed ? TermFlowPalette.statusError : TermFlowPalette.textSecondary)
                Text(MonitorFormatting.bytesText(job.transferredBytes))
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(TermFlowPalette.textTertiary)
            }
        }
        .padding(.vertical, 4)
    }
}
