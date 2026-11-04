import SwiftUI

// MARK: - 底部全局状态条（V2.0 §2.1：TransferQueue / ConnectionStatus / Notifications）

struct GlobalBottomBar: View {
    @ObservedObject var context: WorkspaceContextModel
    @ObservedObject var engine: MockDataEngine
    @ObservedObject var appState: AppState
    @State private var showTransfers = false

    var body: some View {
        HStack(spacing: 0) {
            // 传输队列入口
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
                TransferQueuePopover(engine: engine)
            }
            .help("传输队列")

            Rectangle().fill(TermFlowPalette.divider).frame(width: 1, height: 14)

            // 连接状态（Phase 3：真实会话优先，无则回退 Mock 演示）
            HStack(spacing: 6) {
                Circle().fill(statusColor).frame(width: 6, height: 6)
                Text(connectionText)
                    .font(.system(size: 11))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                if activeRealSession == nil {
                    Text("12ms")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                }
            }
            .padding(.horizontal, 10)
            .frame(height: TermFlowPalette.bottomBarHeight)
            .help("连接状态")

            Spacer()

            Text("TermFlow UI Phase 1–3 · 终端/监控已接真实层")
                .font(.system(size: 10))
                .foregroundStyle(TermFlowPalette.textTertiary)
                .padding(.horizontal, 10)

            // 通知
            ZStack {
                Image(systemName: "bell")
                    .font(.system(size: 12))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                    .frame(width: 28, height: TermFlowPalette.bottomBarHeight)
                Text("3")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(.white)
                    .padding(3)
                    .background(Circle().fill(TermFlowPalette.statusError))
                    .offset(x: 8, y: -7)
            }
            .help("活动与通知")
        }
        .frame(height: TermFlowPalette.bottomBarHeight)
        .background(
            TermFlowPalette.bottomBarBackground
                .overlay(alignment: .top) { Rectangle().fill(TermFlowPalette.divider).frame(height: 1) }
        )
    }

    // MARK: 数据摘要

    /// 活跃真实终端会话（Phase 3：状态条优先显示真实连接；无则回退 Mock）
    private var activeRealSession: TerminalSession? {
        appState.openTabs.compactMap { if case .terminal(let s) = $0 { return s } else { return nil } }
            .first { $0.id == context.activeServerID }
    }

    private var activeServer: MockServer? {
        guard activeRealSession == nil else { return nil }
        guard let id = context.activeServerID ?? engine.servers.first?.id else { return nil }
        return engine.servers.first { $0.id == id }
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
        if let real = activeRealSession {
            switch real.phase {
            case .connected: return TermFlowPalette.statusOK
            case .connecting, .reconnecting: return TermFlowPalette.statusWarn
            case .failed: return TermFlowPalette.statusError
            case .idle, .closed: return TermFlowPalette.textTertiary
            }
        }
        switch activeServer?.status {
        case .connected: return TermFlowPalette.statusOK
        case .connecting: return TermFlowPalette.statusWarn
        case .failed: return TermFlowPalette.statusError
        default: return TermFlowPalette.textTertiary
        }
    }

    private var connectionText: String {
        if let real = activeRealSession {
            return "\(real.config.displayName) · \(real.config.username)@\(real.config.host) · \(realPhaseLabel)"
        }
        guard let s = activeServer else { return "未连接（演示模式）" }
        return "\(s.name) · \(s.username)@\(s.host) · \(s.status.label)"
    }

    private var transferSummary: String {
        let running = engine.transfers.filter { $0.state == .running }.count
        let total = engine.transfers.filter { $0.state != .done }.count
        if total == 0 { return "无传输任务" }
        return "\(total) 项任务\(running > 0 ? " · \(running) 传输中" : "")"
    }

    private var runningProgress: Double? {
        engine.transfers.first { $0.state == .running }?.progress
    }
}

// MARK: - 传输队列 Popover（Phase 1 展示队列视图；Phase 4 接真实 TransferJob）

private struct TransferQueuePopover: View {
    @ObservedObject var engine: MockDataEngine

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("传输队列")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(TermFlowPalette.textPrimary)
                Spacer()
                Text("\(engine.transfers.filter { $0.state != .done }.count) 项进行中")
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textSecondary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)

            Divider().overlay(TermFlowPalette.divider)

            ForEach(engine.transfers) { transfer in
                TransferRow(transfer: transfer)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)

            Divider().overlay(TermFlowPalette.divider)

            HStack(spacing: 14) {
                Button {
                    // Phase 4 接真实传输控制
                } label: {
                    Text("全部暂停")
                        .font(.system(size: 11))
                        .foregroundStyle(TermFlowPalette.textSecondary)
                }
                .buttonStyle(.plain)
                Button {
                } label: {
                    Text("清除已完成")
                        .font(.system(size: 11))
                        .foregroundStyle(TermFlowPalette.textSecondary)
                }
                .buttonStyle(.plain)
                Spacer()
                Text("并行/续传策略在 Backend Phase 4 接入")
                    .font(.system(size: 9))
                    .foregroundStyle(TermFlowPalette.textTertiary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
        .frame(width: 320)
        .background(TermFlowPalette.controlBackground)
    }
}

private struct TransferRow: View {
    let transfer: MockTransfer

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: transfer.direction ? "arrow.up.circle" : "arrow.down.circle")
                .font(.system(size: 16))
                .foregroundStyle(transfer.direction ? TermFlowPalette.chartBlue : TermFlowPalette.chartGreen)

            VStack(alignment: .leading, spacing: 3) {
                Text(transfer.filename)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(TermFlowPalette.textPrimary)
                    .lineLimit(1)
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(TermFlowPalette.panelSubBackground)
                        Capsule().fill(progressColor)
                            .frame(width: geo.size.width * transfer.progress)
                    }
                }
                .frame(height: 3)
            }

            Spacer(minLength: 8)

            VStack(alignment: .trailing, spacing: 2) {
                Text(transfer.state.label)
                    .font(.system(size: 10))
                    .foregroundStyle(stateColor)
                Text(transfer.state == .running ? transfer.speedText : "\(Int(transfer.progress * 100))%")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(TermFlowPalette.textTertiary)
            }
        }
        .padding(.vertical, 4)
    }

    private var progressColor: Color {
        switch transfer.state {
        case .running: return TermFlowPalette.accent
        case .paused: return TermFlowPalette.statusWarn
        case .queued: return TermFlowPalette.textTertiary
        case .done: return TermFlowPalette.statusOK
        }
    }

    private var stateColor: Color {
        switch transfer.state {
        case .running: return TermFlowPalette.statusInfo
        case .paused: return TermFlowPalette.statusWarn
        case .queued: return TermFlowPalette.textSecondary
        case .done: return TermFlowPalette.statusOK
        }
    }
}
