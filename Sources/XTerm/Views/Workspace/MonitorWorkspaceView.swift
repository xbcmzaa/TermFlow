import SwiftUI

// MARK: - 右侧 Server Monitor（V2.0 §5：常驻监控面板）
// v0.12.0：彻底清除演示数据——无真实会话时显示空态（不再渲染 Mock 曲线/进程/磁盘）。
// 真实数据：活跃终端会话 → RealMonitorContent（MonitorSession SSH exec 采集，无值如实未知）。

struct MonitorWorkspaceView: View {
    @ObservedObject var context: WorkspaceContextModel
    @ObservedObject var appState: AppState
    @State private var monitorTab: MonitorTab = .performance

    enum MonitorTab: String, CaseIterable, Identifiable {
        case performance = "性能"
        case processes = "进程"
        case disks = "磁盘"
        var id: String { rawValue }
        var icon: String {
            switch self {
            case .performance: return "chart.xyaxis"
            case .processes: return "list.bullet.rectangle"
            case .disks: return "internaldrive"
            }
        }
    }

    /// 活跃真实终端会话（无则不显示任何监控内容）
    private var activeRealSession: TerminalSession? {
        appState.openTabs.compactMap { if case .terminal(let s) = $0 { return s } else { return nil } }
            .first { $0.id == context.activeServerID }
    }

    var body: some View {
        VStack(spacing: 0) {
            if let real = activeRealSession {
                RealMonitorContent(appState: appState, session: real, monitorTab: $monitorTab)
            } else {
                emptyState
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 1) {
                    Text("服务器监控")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(TermFlowPalette.textPrimary)
                    Text("未连接")
                        .font(.system(size: 10))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                }
                Spacer()
            }
            .padding(.horizontal, 10)
            .frame(height: 44)
            .background(TermFlowPalette.panelSubBackground)
            .overlay(alignment: .bottom) { Rectangle().fill(TermFlowPalette.divider).frame(height: 1) }

            VStack(spacing: 8) {
                Image(systemName: "chart.line.uptrend.xyaxis")
                    .font(.system(size: 26, weight: .light))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                Text("暂无监控数据")
                    .font(.system(size: 12))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                Text("连接一台服务器后，这里显示它的实时性能 / 进程 / 磁盘")
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

// MARK: - 卡片容器（v0.19.0：标题图标化——数据类型一眼可辨）

struct MonitorCard<Content: View>: View {
    let title: String
    var systemImage: String? = nil
    var tint: Color = TermFlowPalette.textSecondary
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 4) {
                if let systemImage {
                    Image(systemName: systemImage)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(tint)
                }
                Text(title)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(TermFlowPalette.textSecondary)
            }
            content()
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(TermFlowPalette.cardBackground)
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(TermFlowPalette.divider))
    }
}

// MARK: - CPU 分段条（用户/系统/IO/空闲）

struct CpuSegmentBar: View {
    let user: Double
    let system: Double
    let ioWait: Double
    let idle: Double

    private var segments: [(Double, Color, String)] {
        [
            (user, TermFlowPalette.chartBlue, "用户态"),
            (system, TermFlowPalette.chartPurple, "系统态"),
            (ioWait, TermFlowPalette.statusWarn, "IO Wait"),
            (idle, TermFlowPalette.textTertiary.opacity(0.35), "空闲"),
        ]
    }

    var body: some View {
        GeometryReader { geo in
            HStack(spacing: 0) {
                ForEach(Array(segments.enumerated()), id: \.offset) { _, seg in
                    Rectangle()
                        .fill(seg.1)
                        .frame(width: geo.size.width * CGFloat(seg.0 / 100))
                }
            }
        }
        .frame(height: 8)
        .clipShape(Capsule())
        .overlay(Capsule().strokeBorder(TermFlowPalette.divider, lineWidth: 0.5))
        .accessibilityLabel("CPU 构成")
    }
}

// MARK: - 用量行（标签 + 条 + 明细；内存/Swap/磁盘共用）

struct UsageRow: View {
    let label: String
    var icon: String? = nil
    var iconTint: Color = TermFlowPalette.textTertiary
    let used: Double
    let total: Double
    let detail: String
    var barColor: Color = TermFlowPalette.chartGreen

    private var fraction: Double { total > 0 ? min(used / total, 1) : 0 }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 4) {
                if let icon {
                    Image(systemName: icon)
                        .font(.system(size: 9))
                        .foregroundStyle(iconTint)
                }
                Text(label)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(TermFlowPalette.textPrimary)
                Spacer()
                Text(detail)
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundStyle(TermFlowPalette.textSecondary)
            }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(TermFlowPalette.textTertiary.opacity(0.15))
                    Capsule().fill(barColor)
                        .frame(width: geo.size.width * CGFloat(fraction))
                }
            }
            .frame(height: 6)
        }
    }
}

// MARK: - 真实监控（Phase 3）：绑定活跃会话的 MonitorSession（SSH exec 采集）

/// 真实会话的监控绑定器：活跃会话切换时重建 MonitorSession（凭据经 makeMonitorSession
/// 异步解析，Touch ID 不阻塞 UI）；离开/销毁时停止采集。
@MainActor
final class RealMonitorBinder: ObservableObject {
    @Published private(set) var monitor: MonitorSession?
    @Published var interval: TimeInterval = 5
    @Published private(set) var isPaused = false
    private var bindingSessionID: UUID?

    func bind(to session: TerminalSession, via appState: AppState) async {
        stop()
        guard session.phase == .connected || session.phase == .connecting else {
            // 恢复占位/失败会话不采集，避免无意义连接
            return
        }
        bindingSessionID = session.id
        let m = await appState.makeMonitorSession(session.config, credentials: session.credentials)
        guard bindingSessionID == session.id else {
            m.stop()
            return
        }
        m.interval = interval
        monitor = m
        if !isPaused { m.start() }
    }

    func stop() {
        monitor?.stop()
        monitor = nil
        bindingSessionID = nil
    }

    func pauseOrResume() {
        isPaused.toggle()
        guard let m = monitor else { return }
        if isPaused { m.stop() } else { m.start() }
    }

    func setInterval(_ value: TimeInterval) {
        interval = value
        monitor?.interval = value
    }

    func refreshNow() {
        monitor?.start()   // start 幂等（已连接则立即采一轮）
    }
}

/// 真实监控内容：头部（标题/更新时间/间隔/暂停）+ 概览卡 + 三 Tab
struct RealMonitorContent: View {
    @ObservedObject var appState: AppState
    @ObservedObject var session: TerminalSession
    @Binding var monitorTab: MonitorWorkspaceView.MonitorTab
    @StateObject private var binder = RealMonitorBinder()

    var body: some View {
        VStack(spacing: 0) {
            realHeader
            overviewCard
            realTabRow
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if let m = binder.monitor {
                        switch m.phase {
                        case .connected:
                            switch monitorTab {
                            case .performance:
                                RealPerformanceTab(monitor: m)
                            case .processes:
                                RealProcessTab(monitor: m)
                            case .disks:
                                RealDiskTab(monitor: m)
                            }
                        case .failed(let message):
                            monitorFailureCard(message)
                        case .connecting, .idle:
                            monitorLoadingRow("正在建立监控连接…")
                        case .closed:
                            monitorLoadingRow("监控已停止")
                        }
                    } else {
                        monitorLoadingRow(monitorUnavailableText)
                    }
                }
                .padding(10)
            }
        }
        // 绑定时机：会话真正 connected 后才建监控连接。
        // 旧实现只在 session.id 变化时绑定一次——恢复的占位会话/连接中的会话会被 guard 拒绝，
        // 之后连接成功也不会重绑，监控就永远停在“连接建立中”。
        .task(id: "\(session.id)-\(session.phase == .connected)") {
            if session.phase == .connected {
                await binder.bind(to: session, via: appState)
            } else {
                binder.stop()
            }
        }
        .onDisappear {
            binder.stop()
        }
    }

    private var monitorUnavailableText: String {
        switch session.phase {
        case .connected: return "监控连接建立中…"
        case .connecting, .reconnecting: return "等待 SSH 连接完成…"
        default: return "会话未连接，暂不采集"
        }
    }

    private var realHeader: some View {
        HStack(spacing: 6) {
            VStack(alignment: .leading, spacing: 1) {
                Text("服务器监控")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(TermFlowPalette.textPrimary)
                if let updated = binder.monitor?.lastUpdated {
                    Text("更新于 \(updated, style: .time)")
                        .font(.system(size: 9))
                        .foregroundStyle(TermFlowPalette.textSecondary)
                } else {
                    Text("未采集")
                        .font(.system(size: 9))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                }
            }
            Spacer()
            Menu {
                ForEach([2.0, 5.0, 10.0, 30.0], id: \.self) { seconds in
                    Button("\(Int(seconds)) 秒") { binder.setInterval(seconds) }
                }
            } label: {
                HStack(spacing: 3) {
                    Text("\(Int(binder.interval))s")
                        .font(.system(size: 10, design: .monospaced))
                    Image(systemName: "chevron.down")
                        .font(.system(size: 7, weight: .bold))
                }
                .foregroundStyle(TermFlowPalette.textSecondary)
                .padding(.horizontal, 6)
                .frame(height: 22)
                .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(TermFlowPalette.divider))
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("采集间隔（真实 exec）")

            Button {
                binder.pauseOrResume()
            } label: {
                Image(systemName: binder.isPaused ? "play.fill" : "pause.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                    .frame(width: 24, height: 22)
                    .background(RoundedRectangle(cornerRadius: 5).fill(TermFlowPalette.cardBackground))
                    .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(TermFlowPalette.divider, lineWidth: 0.5))
            }
            .buttonStyle(.plain)
            .help(binder.isPaused ? "恢复采集" : "暂停采集")

            Button {
                binder.refreshNow()
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                    .frame(width: 24, height: 22)
                    .background(RoundedRectangle(cornerRadius: 5).fill(TermFlowPalette.cardBackground))
                    .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(TermFlowPalette.divider, lineWidth: 0.5))
            }
            .buttonStyle(.plain)
            .help("立即刷新")
        }
        .padding(.horizontal, 10)
        .frame(height: 44)
        .background(TermFlowPalette.panelSubBackground)
    }

    /// 概览卡（真实：已知字段如实显示；未知字段标“未知”，不用模拟数据代替 §11.3）
    private var overviewCard: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Circle().fill(monitorStatusColor).frame(width: 6, height: 6)
                Text(session.config.displayName)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(TermFlowPalette.textPrimary)
                Spacer()
                Text(realStatusLabel)
                    .font(.system(size: 9))
                    .foregroundStyle(TermFlowPalette.textSecondary)
            }
            infoRow("账号", "\(session.config.username)@\(session.config.host):\(String(session.config.port))", icon: "person.crop.circle")
            infoRow("系统", "未知（Phase 4 接 uname 采集）", icon: "desktopcomputer")
            if let up = binder.monitor?.metrics.uptimeSeconds {
                infoRow("运行", MonitorFormatting.uptimeText(up), icon: "clock")
            } else {
                infoRow("运行", "未知（非 Linux 或未上报）", icon: "clock")
            }
            infoRow("分屏", "\(session.panes.count + 1) 格终端", icon: "rectangle.split.2x1")
        }
        .padding(10)
        .background(TermFlowPalette.cardBackground)
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(TermFlowPalette.divider))
        .padding(.horizontal, 10)
        .padding(.top, 8)
    }

    /// 状态取自监控会话本身（而非终端会话）——采集失败/超时要如实显示
    private var realStatusLabel: String {
        guard let m = binder.monitor else {
            return session.phase == .connected ? "监控准备中" : "离线"
        }
        switch m.phase {
        case .connected: return "采集正常"
        case .connecting: return "连接中"
        case .failed: return "采集失败"
        case .closed: return "已停止"
        case .idle: return "未启动"
        }
    }

    private var monitorStatusColor: Color {
        guard let m = binder.monitor else {
            return session.phase == .connected ? TermFlowPalette.statusWarn : TermFlowPalette.textTertiary
        }
        switch m.phase {
        case .connected: return TermFlowPalette.statusOK
        case .connecting: return TermFlowPalette.statusWarn
        case .failed: return TermFlowPalette.statusError
        case .closed, .idle: return TermFlowPalette.textTertiary
        }
    }

    private func monitorLoadingRow(_ text: String) -> some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text(text)
                .font(.system(size: 10))
                .foregroundStyle(TermFlowPalette.textSecondary)
        }
        .frame(maxWidth: .infinity, alignment: .center)
        .padding(.vertical, 16)
    }

    private func monitorFailureCard(_ message: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("监控采集未建立", systemImage: "exclamationmark.triangle")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(TermFlowPalette.statusError)
            Text(message)
                .font(.system(size: 10))
                .foregroundStyle(TermFlowPalette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            Button("重试") {
                Task { await binder.bind(to: session, via: appState) }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(TermFlowPalette.cardBackground)
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(TermFlowPalette.divider))
    }

    private func infoRow(_ label: String, _ value: String, icon: String? = nil) -> some View {
        HStack(spacing: 6) {
            if let icon {
                Image(systemName: icon)
                    .font(.system(size: 9))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                    .frame(width: 14, alignment: .center)
            }
            Text(label)
                .font(.system(size: 10))
                .foregroundStyle(TermFlowPalette.textSecondary)
                .frame(width: 44, alignment: .leading)
            Text(value)
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(TermFlowPalette.textPrimary)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 0)
        }
    }

    private var realTabRow: some View {
        HStack(spacing: 0) {
            ForEach(MonitorWorkspaceView.MonitorTab.allCases) { tab in
                Button {
                    monitorTab = tab
                } label: {
                    VStack(spacing: 3) {
                        HStack(spacing: 3) {
                            Image(systemName: tab.icon)
                                .font(.system(size: 9))
                            Text(tab.rawValue)
                                .font(.system(size: 11, weight: monitorTab == tab ? .semibold : .regular))
                        }
                        .foregroundStyle(monitorTab == tab ? TermFlowPalette.accent : TermFlowPalette.textSecondary)
                        RoundedRectangle(cornerRadius: 1)
                            .fill(monitorTab == tab ? TermFlowPalette.accent : Color.clear)
                            .frame(height: 2)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 6)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.top, 8)
        .padding(.horizontal, 10)
    }
}

// MARK: 真实监控三 Tab（数据源 MonitorSession.metrics；无值如实显示未知）

private struct RealPerformanceTab: View {
    @ObservedObject var monitor: MonitorSession

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            cpuCard
            memoryCard
            networkCard
        }
    }

    private var cpuCard: some View {
        MonitorCard(title: "CPU", systemImage: "cpu.fill", tint: TermFlowPalette.chartBlue) {
            if let cpu = monitor.metrics.cpuPercent {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(String(format: "%.1f", cpu))
                        .font(.system(size: 26, weight: .semibold, design: .rounded))
                        .foregroundStyle(cpuColor(cpu))
                    Text("%")
                        .font(.system(size: 12))
                        .foregroundStyle(TermFlowPalette.textSecondary)
                    Spacer()
                    if let cores = monitor.metrics.cpuCount {
                        Text("\(cores) 核")
                            .font(.system(size: 9))
                            .foregroundStyle(TermFlowPalette.textTertiary)
                    }
                }
                MetricChart(values: monitor.loadHistory, color: cpuColor(cpu))
                    .frame(height: 44)
                if let l1 = monitor.metrics.load1 {
                    HStack(spacing: 4) {
                        Image(systemName: loadGaugeIcon(l1, cores: monitor.metrics.cpuCount))
                            .font(.system(size: 10))
                            .foregroundStyle(cpuColor(cpu))
                        Text("Load \(String(format: "%.2f", l1)) · \(String(format: "%.2f", monitor.metrics.load5 ?? 0)) · \(String(format: "%.2f", monitor.metrics.load15 ?? 0))")
                            .font(.system(size: 9, design: .monospaced))
                            .foregroundStyle(TermFlowPalette.textSecondary)
                    }
                }
            } else {
                Text("CPU 差分待第二轮采集（Linux /proc/stat）")
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textSecondary)
            }
        }
    }

    /// 负载仪表图标：按 load1 / 核数分档（相对核数的负载强度）
    private func loadGaugeIcon(_ load1: Double, cores: Int?) -> String {
        let ratio = load1 / Double(max(cores ?? 4, 1))
        switch ratio {
        case ..<0.5: return "gauge.with.needle.0percent"
        case ..<1.0: return "gauge.with.needle.25percent"
        case ..<2.0: return "gauge.with.needle.50percent"
        case ..<4.0: return "gauge.with.needle.75percent"
        default: return "gauge.with.needle.100percent"
        }
    }

    private func cpuColor(_ value: Double) -> Color {
        if value >= 80 { return TermFlowPalette.statusError }
        if value >= 60 { return TermFlowPalette.statusWarn }
        return TermFlowPalette.chartBlue
    }

    private var memoryCard: some View {
        MonitorCard(title: "内存", systemImage: "memorychip.fill", tint: TermFlowPalette.chartPurple) {
            if let total = monitor.metrics.memTotalBytes {
                let used = monitor.metrics.memUsedBytes ?? 0
                UsageRow(label: "物理内存",
                         icon: "memorychip.fill",
                         iconTint: TermFlowPalette.chartBlue,
                         used: Double(used),
                         total: Double(total),
                         detail: "已用 \(MonitorFormatting.bytesText(used)) / 共 \(MonitorFormatting.bytesText(total))")
                if let sw = monitor.metrics.swapTotalBytes, sw > 0 {
                    UsageRow(label: "Swap",
                             icon: "arrow.triangle.2.circlepath",
                             iconTint: TermFlowPalette.chartPurple,
                             used: Double(monitor.metrics.swapUsedBytes ?? 0),
                             total: Double(sw),
                             detail: "已用 \(MonitorFormatting.bytesText(monitor.metrics.swapUsedBytes ?? 0)) / 共 \(MonitorFormatting.bytesText(sw))",
                             barColor: TermFlowPalette.chartPurple)
                }
            } else {
                Text("未知（非 Linux 无 /proc/meminfo）")
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textSecondary)
            }
        }
    }

    private var networkCard: some View {
        MonitorCard(title: "网络", systemImage: "network", tint: TermFlowPalette.chartBlue) {
            if let rxRate = monitor.metrics.netRxRate {
                HStack(spacing: 14) {
                    statBadge(icon: "arrowshape.down.fill", label: "RX", value: MonitorFormatting.rateText(rxRate), color: TermFlowPalette.chartBlue)
                    statBadge(icon: "arrowshape.up.fill", label: "TX", value: MonitorFormatting.rateText(monitor.metrics.netTxRate ?? 0), color: TermFlowPalette.chartRed)
                }
                if let rx = monitor.metrics.netRxBytes {
                    Text("累计 ↓ \(MonitorFormatting.bytesText(rx)) · ↑ \(MonitorFormatting.bytesText(monitor.metrics.netTxBytes ?? 0))")
                        .font(.system(size: 9))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                }
            } else {
                Text("速率待第二轮采集（排除 lo）")
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textSecondary)
            }
        }
    }

    private func statBadge(icon: String, label: String, value: String, color: Color) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon)
                .font(.system(size: 9))
                .foregroundStyle(color)
            Text(label)
                .font(.system(size: 10))
                .foregroundStyle(TermFlowPalette.textSecondary)
            Text(value)
                .font(.system(size: 12, weight: .semibold, design: .rounded))
                .foregroundStyle(TermFlowPalette.textPrimary)
        }
    }
}

private struct RealProcessTab: View {
    @ObservedObject var monitor: MonitorSession

    /// v0.19.0：CPU / 内存双榜分别展示；v0.22.0 加列名行（PID / 进程 / 单位）——
    /// 用户反馈“不知道那列是进程名还是占用、没给单位”
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            processCard(title: "CPU 占用 TOP 8",
                        systemImage: "flame.fill",
                        tint: TermFlowPalette.statusWarn,
                        items: monitor.metrics.topByCPU,
                        value: \.cpu,
                        unitLabel: "CPU%",
                        valueColor: cpuValueColor)
            processCard(title: "内存占用 TOP 8",
                        systemImage: "memorychip.fill",
                        tint: TermFlowPalette.chartPurple,
                        items: monitor.metrics.topByMem,
                        value: \.mem,
                        unitLabel: "内存%",
                        valueColor: memValueColor)
        }
    }

    private func cpuValueColor(_ value: Double) -> Color {
        if value >= 80 { return TermFlowPalette.statusError }
        if value >= 50 { return TermFlowPalette.statusWarn }
        return TermFlowPalette.chartBlue
    }

    private func memValueColor(_ value: Double) -> Color {
        if value >= 50 { return TermFlowPalette.statusError }
        if value >= 25 { return TermFlowPalette.statusWarn }
        return TermFlowPalette.chartPurple
    }

    private func processCard(title: String,
                             systemImage: String,
                             tint: Color,
                             items: [MonitorSession.ProcessSample],
                             value: KeyPath<MonitorSession.ProcessSample, Double>,
                             unitLabel: String,
                             valueColor: @escaping (Double) -> Color) -> some View {
        MonitorCard(title: title, systemImage: systemImage, tint: tint) {
            if items.isEmpty {
                Text("暂无数据（等待采集）")
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textSecondary)
            } else {
                let first = max(items.map { $0[keyPath: value] }.max() ?? 0, 0.1)
                VStack(alignment: .leading, spacing: 6) {
                    rankHeader(unit: unitLabel)
                    ForEach(items) { p in
                        ProcessRankRow(sample: p,
                                       value: p[keyPath: value],
                                       fraction: min(p[keyPath: value] / first, 1),
                                       color: valueColor(p[keyPath: value]))
                    }
                }
            }
        }
    }

    /// 列名行：与 ProcessRankRow 同列宽对齐（PID 44 / 进程自适 / 数值 56 右对齐）
    private func rankHeader(unit: String) -> some View {
        HStack(spacing: 8) {
            Text("PID")
                .font(.system(size: 8, weight: .semibold))
                .foregroundStyle(TermFlowPalette.textTertiary)
                .frame(width: 44, alignment: .leading)
            Text("进程")
                .font(.system(size: 8, weight: .semibold))
                .foregroundStyle(TermFlowPalette.textTertiary)
            Spacer(minLength: 4)
            Text(unit)
                .font(.system(size: 8, weight: .semibold))
                .foregroundStyle(TermFlowPalette.textTertiary)
                .frame(width: 56, alignment: .trailing)
        }
    }
}

/// 进程排行行：PID + 命令 + 数值，下方细比例条（相对榜首长度），层次清晰不再挤在一堆
private struct ProcessRankRow: View {
    let sample: MonitorSession.ProcessSample
    let value: Double
    let fraction: Double
    let color: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 8) {
                Text(String(sample.pid))
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                    .frame(width: 44, alignment: .leading)
                Text(sample.command)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(TermFlowPalette.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 4)
                Text(String(format: "%.1f%%", value))
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(color)
                    .frame(width: 56, alignment: .trailing)
            }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(TermFlowPalette.textTertiary.opacity(0.15))
                    Capsule().fill(color)
                        .frame(width: geo.size.width * CGFloat(fraction))
                }
            }
            .frame(height: 3)
        }
    }
}

private struct RealDiskTab: View {
    @ObservedObject var monitor: MonitorSession

    /// v0.19.0：多挂载点展示（根目录优先，伪文件系统已过滤），单行卡不再只看根分区
    var body: some View {
        MonitorCard(title: "磁盘容量", systemImage: "internaldrive.fill", tint: TermFlowPalette.chartGreen) {
            if monitor.metrics.disks.isEmpty {
                Text("未知（df 解析失败或未采集）")
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textSecondary)
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(monitor.metrics.disks) { disk in
                        DiskUsageRow(disk: disk)
                    }
                }
            }
        }
    }
}

/// 单挂载点行：图标 + 挂载点/设备名 + 用量明细 + 百分比 + 用量比例条
private struct DiskUsageRow: View {
    let disk: MonitorSession.DiskUsage

    private var tint: Color {
        if disk.percent >= 85 { return TermFlowPalette.statusError }
        if disk.percent >= 70 { return TermFlowPalette.statusWarn }
        return TermFlowPalette.chartGreen
    }

    private var fraction: Double {
        disk.totalBytes > 0 ? min(Double(disk.usedBytes) / Double(disk.totalBytes), 1) : 0
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .top, spacing: 5) {
                Image(systemName: "internaldrive.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(tint)
                    .padding(.top, 1)
                VStack(alignment: .leading, spacing: 1) {
                    HStack {
                        Text(disk.mount)
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(TermFlowPalette.textPrimary)
                        Spacer()
                        Text("\(String(format: "%.0f", disk.percent))%")
                            .font(.system(size: 10, weight: .semibold, design: .rounded))
                            .foregroundStyle(tint)
                    }
                    HStack {
                        Text(disk.device)
                            .font(.system(size: 8, design: .monospaced))
                            .foregroundStyle(TermFlowPalette.textTertiary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: 6)
                        Text("已用 \(MonitorFormatting.bytesText(disk.usedBytes)) / 共 \(MonitorFormatting.bytesText(disk.totalBytes))")
                            .font(.system(size: 8, design: .monospaced))
                            .foregroundStyle(TermFlowPalette.textTertiary)
                            .lineLimit(1)
                    }
                }
            }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(TermFlowPalette.textTertiary.opacity(0.15))
                    Capsule().fill(tint)
                        .frame(width: geo.size.width * CGFloat(fraction))
                }
            }
            .frame(height: 5)
        }
    }
}
