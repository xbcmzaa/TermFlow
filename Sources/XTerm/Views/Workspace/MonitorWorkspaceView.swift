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
                    Text("实时监控")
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
        // v0.28.2：规格回写（CPU 核数/内存总量 → 会话库，中央服务器表格展示缓存）
        // v0.28.5：osName 一并回写（表格名称列 OS 图标数据源）
        m.onHostSpecCaptured = { [weak appState] cores, mem, osName in
            appState?.updateSessionHostSpec(configID: session.config.id, cpuCores: cores, memTotalBytes: mem, osName: osName)
        }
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
                Text("实时监控")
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

    /// 主机信息卡（v0.28.1：参照实时监控设计——服务器图标 + IP + 登录地址 + 属性行；
    /// 数据来自 probeScript 段 9 + /proc/uptime；缺项如实显示「未知」不用模拟数据）
    private var overviewCard: some View {
        let m = binder.monitor?.metrics
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 8) {
                Image(systemName: "server.rack")
                    .font(.system(size: 18, weight: .light))
                    .foregroundStyle(TermFlowPalette.accent)
                    .frame(width: 34, height: 34)
                    .background(TermFlowPalette.accent.opacity(0.12))
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                VStack(alignment: .leading, spacing: 1) {
                    Text(m?.host.hostname ?? session.config.host)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(TermFlowPalette.textPrimary)
                        .lineLimit(1)
                    Text("\(session.config.username)@\(session.config.host):\(String(session.config.port))")
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundStyle(TermFlowPalette.textSecondary)
                        .lineLimit(1)
                }
                Spacer()
                Circle().fill(monitorStatusColor).frame(width: 6, height: 6)
                Text(realStatusLabel)
                    .font(.system(size: 9))
                    .foregroundStyle(TermFlowPalette.textSecondary)
            }
            Divider().overlay(TermFlowPalette.divider)
            hostAttrRow("系统", systemText(m))
            hostAttrRow("主机名", m?.host.hostname ?? "未知")
            hostAttrRow("IP", "\(session.config.host)")
            hostAttrRow("架构", m?.host.arch ?? "未知")
            hostAttrRow("启动", m?.host.bootTime ?? "未知")
            if let up = m?.uptimeSeconds {
                hostAttrRow("运行时长", MonitorFormatting.uptimeText(up), valueColor: TermFlowPalette.statusOK)
            } else {
                hostAttrRow("运行时长", "未知（非 Linux 或未上报）")
            }
        }
        .padding(10)
        .background(TermFlowPalette.cardBackground)
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(TermFlowPalette.divider))
        .padding(.horizontal, 10)
        .padding(.top, 8)
    }

    /// 系统一行：PRETTY_NAME · 内核（两段都来自真实采集）
    private func systemText(_ m: MonitorSession.Metrics?) -> String {
        switch (m?.host.osName, m?.host.kernelRelease) {
        case let (.some(os), .some(kernel)): return "\(os) · \(kernel)"
        case let (.some(os), nil): return os
        case let (nil, .some(kernel)): return kernel
        default: return "未知"
        }
    }

    private func hostAttrRow(_ label: String, _ value: String, valueColor: Color = TermFlowPalette.textPrimary) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label)
                .font(.system(size: 9))
                .foregroundStyle(TermFlowPalette.textTertiary)
                .frame(width: 52, alignment: .leading)
            Text(value)
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(valueColor)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 0)
        }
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

struct RealPerformanceTab: View {
    @ObservedObject var monitor: MonitorSession

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            cpuCard
            memoryCard
            networkCard
            diskIOCard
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
                MetricChart(values: monitor.cpuHistory, color: cpuColor(cpu))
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

    // MARK: 内存分布（v0.28.1：分段条 在用/缓存/剩余 + 图例 + Swap；参照实时监控设计）
    // 口径：在用 = MemTotal - MemAvailable；缓存 = Cached+Buffers+SReclaimable；
    //       剩余 = Total - 在用 - 缓存（clamp ≥0，与三者自洽）

    private var memoryCard: some View {
        MonitorCard(title: "内存分布", systemImage: "memorychip.fill", tint: TermFlowPalette.chartPurple) {
            if let total = monitor.metrics.memTotalBytes, total > 0 {
                let used = monitor.metrics.memUsedBytes ?? 0
                let cached = min(monitor.metrics.memCachedBytes ?? 0, total - used)
                let free = total > (used + cached) ? total - used - cached : 0
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text("\(MonitorFormatting.bytesText(used)) / \(MonitorFormatting.bytesText(total))")
                            .font(.system(size: 12, weight: .semibold, design: .monospaced))
                            .foregroundStyle(TermFlowPalette.textPrimary)
                        Spacer()
                        Text("共 \(MonitorFormatting.bytesText(total))")
                            .font(.system(size: 9))
                            .foregroundStyle(TermFlowPalette.textTertiary)
                    }
                    SegmentBar(segments: [
                        (Double(used) / Double(total), TermFlowPalette.statusOK, "在用 \(MonitorFormatting.bytesText(used))"),
                        (Double(cached) / Double(total), TermFlowPalette.chartBlue, "缓存 \(MonitorFormatting.bytesText(cached))"),
                        (Double(free) / Double(total), TermFlowPalette.textTertiary.opacity(0.3), "剩余 \(MonitorFormatting.bytesText(free))"),
                    ])
                    legendRow(segments: [
                        (TermFlowPalette.statusOK, "在用 \(MonitorFormatting.bytesText(used))"),
                        (TermFlowPalette.chartBlue, "缓存 \(MonitorFormatting.bytesText(cached))"),
                        (TermFlowPalette.textTertiary.opacity(0.5), "剩余 \(MonitorFormatting.bytesText(free))"),
                    ])
                }
                if let sw = monitor.metrics.swapTotalBytes, sw > 0 {
                    Divider().overlay(TermFlowPalette.divider)
                    UsageRow(label: "Swap 交换分区",
                             icon: "arrow.triangle.2.circlepath",
                             iconTint: TermFlowPalette.chartPurple,
                             used: Double(monitor.metrics.swapUsedBytes ?? 0),
                             total: Double(sw),
                             detail: "\(MonitorFormatting.bytesText(monitor.metrics.swapUsedBytes ?? 0)) / \(MonitorFormatting.bytesText(sw))",
                             barColor: TermFlowPalette.chartPurple)
                }
            } else {
                Text("未知（非 Linux 无 /proc/meminfo）")
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textSecondary)
            }
        }
    }

    private func legendRow(segments: [(Color, String)]) -> some View {
        HStack(spacing: 10) {
            ForEach(Array(segments.enumerated()), id: \.offset) { _, seg in
                HStack(spacing: 3) {
                    Circle().fill(seg.0).frame(width: 5, height: 5)
                    Text(seg.1)
                        .font(.system(size: 9))
                        .foregroundStyle(TermFlowPalette.textSecondary)
                }
            }
            Spacer(minLength: 0)
        }
    }

    // MARK: 网络流量（v0.28.1：速率卡片 + 双折线 + 量程，参照实时监控设计）

    private var networkCard: some View {
        MonitorCard(title: "网络流量", systemImage: "network", tint: TermFlowPalette.chartBlue) {
            if let rxRate = monitor.metrics.netRxRate {
                VStack(alignment: .leading, spacing: 6) {
                    rateBadges(primary: (icon: "arrowshape.down.fill",
                                         label: "下行",
                                         value: MonitorFormatting.rateText(rxRate),
                                         color: TermFlowPalette.chartBlue),
                               secondary: (icon: "arrowshape.up.fill",
                                           label: "上行",
                                           value: MonitorFormatting.rateText(monitor.metrics.netTxRate ?? 0),
                                           color: TermFlowPalette.chartOrange))
                    if monitor.netHistory.count >= 2 {
                        chartFooter(range: netPeakText) {
                            DualMetricChart(primary: monitor.netHistory.map(\.rx),
                                            secondary: monitor.netHistory.map(\.tx),
                                            primaryColor: TermFlowPalette.chartBlue,
                                            secondaryColor: TermFlowPalette.chartOrange)
                                .frame(height: 44)
                        }
                    } else {
                        Text("折线待第 2 轮采集")
                            .font(.system(size: 9))
                            .foregroundStyle(TermFlowPalette.textTertiary)
                    }
                    Text("累计 ↓ \(MonitorFormatting.bytesText(monitor.metrics.netRxBytes ?? 0)) · ↑ \(MonitorFormatting.bytesText(monitor.metrics.netTxBytes ?? 0))")
                        .font(.system(size: 8))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                }
            } else {
                Text("速率待第二轮采集（排除 lo）")
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textSecondary)
            }
        }
    }

    private var netPeakText: String? {
        let peak = max(monitor.netHistory.map(\.rx).max() ?? 0,
                       monitor.netHistory.map(\.tx).max() ?? 0)
        guard peak > 0 else { return nil }
        return "量程 0-\(MonitorFormatting.rateText(peak))"
    }

    // MARK: 磁盘 I/O（v0.28.1：读/写速率卡片 + 折线 + 量程）

    private var diskIOCard: some View {
        MonitorCard(title: "磁盘 I/O", systemImage: "internaldrive.fill", tint: TermFlowPalette.chartOrange) {
            if monitor.metrics.diskReadRate != nil || monitor.metrics.diskWriteRate != nil {
                VStack(alignment: .leading, spacing: 6) {
                    rateBadges(primary: (icon: "arrowshape.down.fill",
                                         label: "读取",
                                         value: MonitorFormatting.rateText(monitor.metrics.diskReadRate ?? 0),
                                         color: TermFlowPalette.chartBlue),
                               secondary: (icon: "arrowshape.up.fill",
                                           label: "写入",
                                           value: MonitorFormatting.rateText(monitor.metrics.diskWriteRate ?? 0),
                                           color: TermFlowPalette.chartOrange))
                    if monitor.diskIOHistory.count >= 2 {
                        chartFooter(range: diskIOPeakText) {
                            DualMetricChart(primary: monitor.diskIOHistory.map(\.read),
                                            secondary: monitor.diskIOHistory.map(\.write),
                                            primaryColor: TermFlowPalette.chartBlue,
                                            secondaryColor: TermFlowPalette.chartOrange)
                                .frame(height: 44)
                        }
                    } else {
                        Text("折线待第 2 轮采集")
                            .font(.system(size: 9))
                            .foregroundStyle(TermFlowPalette.textTertiary)
                    }
                }
            } else {
                Text("速率待第二轮采集（Linux /proc/diskstats）")
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textSecondary)
            }
        }
    }

    private var diskIOPeakText: String? {
        let peak = max(monitor.diskIOHistory.map(\.read).max() ?? 0,
                       monitor.diskIOHistory.map(\.write).max() ?? 0)
        guard peak > 0 else { return nil }
        return "量程 0-\(MonitorFormatting.rateText(peak))"
    }

    // MARK: 卡内小组件

    private func rateBadges(primary: (icon: String, label: String, value: String, color: Color),
                            secondary: (icon: String, label: String, value: String, color: Color)) -> some View {
        HStack(spacing: 8) {
            rateBadge(primary)
            rateBadge(secondary)
        }
    }

    private func rateBadge(_ item: (icon: String, label: String, value: String, color: Color)) -> some View {
        HStack(spacing: 5) {
            Image(systemName: item.icon)
                .font(.system(size: 9))
                .foregroundStyle(item.color)
            VStack(alignment: .leading, spacing: 0) {
                Text(item.label)
                    .font(.system(size: 8))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                Text(item.value)
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(TermFlowPalette.textPrimary)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(item.color.opacity(0.10))
        .clipShape(RoundedRectangle(cornerRadius: 6))
    }

    @ViewBuilder
    private func chartFooter(range: String?, @ViewBuilder chart: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            chart()
            if let range {
                Text(range)
                    .font(.system(size: 8))
                    .foregroundStyle(TermFlowPalette.textTertiary)
            }
        }
    }
}

// MARK: - 分段条（v0.28.1：内存分布 在用/缓存/剩余）

struct SegmentBar: View {
    let segments: [(fraction: Double, color: Color, accessibility: String)]

    var body: some View {
        GeometryReader { geo in
            HStack(spacing: 0) {
                ForEach(Array(segments.enumerated()), id: \.offset) { _, seg in
                    Rectangle()
                        .fill(seg.color)
                        .frame(width: geo.size.width * CGFloat(min(max(seg.fraction, 0), 1)))
                }
            }
        }
        .frame(height: 10)
        .clipShape(Capsule())
        .overlay(Capsule().strokeBorder(TermFlowPalette.divider, lineWidth: 0.5))
        .accessibilityLabel(segments.map(\.accessibility).joined(separator: " · "))
    }
}

// MARK: 进程 Tab（v0.28.1：全量列表——总数 + CPU/内存可排序 + 榜首徽标；参照实时监控设计）

struct RealProcessTab: View {
    @ObservedObject var monitor: MonitorSession
    @State private var sortBy: SortKey = .cpu

    enum SortKey: String {
        case cpu = "CPU"
        case mem = "内存"
    }

    /// 展示列表：探测脚本远端已按 CPU 降序取前 50；本地再排序兜底
    ///（老快照/回退路径不保证顺序，榜首「CPU」徽标语义依赖稳定降序）
    private var displayList: [MonitorSession.ProcessSample] {
        let base = monitor.metrics.processes.isEmpty ? monitor.metrics.topByCPU : monitor.metrics.processes
        switch sortBy {
        case .cpu: return base.sorted { $0.cpu > $1.cpu }
        case .mem: return base.sorted { $0.mem > $1.mem }
        }
    }

    var body: some View {
        MonitorCard(title: "运行进程", systemImage: "list.bullet.rectangle", tint: TermFlowPalette.chartBlue) {
            let list = displayList
            if list.isEmpty {
                Text("暂无数据（等待采集）")
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textSecondary)
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text("\(monitor.metrics.processCount ?? list.count) 个运行进程")
                            .font(.system(size: 9))
                            .foregroundStyle(TermFlowPalette.textTertiary)
                        Spacer()
                        Picker("", selection: $sortBy) {
                            Text("CPU").tag(SortKey.cpu)
                            Text("内存").tag(SortKey.mem)
                        }
                        .pickerStyle(.segmented)
                        .frame(width: 96)
                        .controlSize(.mini)
                    }
                    header
                    ForEach(Array(list.enumerated()), id: \.element.id) { index, p in
                        processRow(p, isTopCPU: index == 0 && sortBy == .cpu)
                    }
                }
            }
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Text("PID")
                .font(.system(size: 8, weight: .semibold))
                .foregroundStyle(TermFlowPalette.textTertiary)
                .frame(width: 48, alignment: .leading)
            Text("进程")
                .font(.system(size: 8, weight: .semibold))
                .foregroundStyle(TermFlowPalette.textTertiary)
            Spacer(minLength: 4)
            Text("CPU%")
                .font(.system(size: 8, weight: .semibold))
                .foregroundStyle(TermFlowPalette.textTertiary)
                .frame(width: 44, alignment: .trailing)
            Text("内存%")
                .font(.system(size: 8, weight: .semibold))
                .foregroundStyle(TermFlowPalette.textTertiary)
                .frame(width: 44, alignment: .trailing)
        }
    }

    private func processRow(_ p: MonitorSession.ProcessSample, isTopCPU: Bool) -> some View {
        HStack(spacing: 8) {
            Text(String(p.pid))
                .font(.system(size: 9, design: .monospaced))
                .foregroundStyle(TermFlowPalette.textTertiary)
                .frame(width: 48, alignment: .leading)
            HStack(spacing: 4) {
                Text(p.command)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(TermFlowPalette.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if isTopCPU, p.cpu > 0 {
                    Text("CPU")
                        .font(.system(size: 7, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 3)
                        .padding(.vertical, 0.5)
                        .background(TermFlowPalette.statusError)
                        .clipShape(Capsule())
                }
            }
            Spacer(minLength: 4)
            Text(String(format: "%.1f", p.cpu))
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(cpuValueColor(p.cpu))
                .frame(width: 44, alignment: .trailing)
            Text(String(format: "%.1f", p.mem))
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(memValueColor(p.mem))
                .frame(width: 44, alignment: .trailing)
        }
        .padding(.vertical, 1.5)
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
}

struct RealDiskTab: View {
    @ObservedObject var monitor: MonitorSession

    /// v0.28.1：总用量行 + 多挂载点列表 + 磁盘 I/O（参照实时监控设计）
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            MonitorCard(title: "磁盘使用情况", systemImage: "internaldrive.fill", tint: TermFlowPalette.chartGreen) {
                if monitor.metrics.disks.isEmpty {
                    Text("未知（df 解析失败或未采集）")
                        .font(.system(size: 10))
                        .foregroundStyle(TermFlowPalette.textSecondary)
                } else {
                    let totalUsed = monitor.metrics.disks.reduce(UInt64(0)) { $0 + $1.usedBytes }
                    let totalSize = monitor.metrics.disks.reduce(UInt64(0)) { $0 + $1.totalBytes }
                    let overallPercent = totalSize > 0 ? Double(totalUsed) * 100 / Double(totalSize) : 0
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text("\(MonitorFormatting.bytesText(totalUsed)) / \(MonitorFormatting.bytesText(totalSize))")
                                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                                .foregroundStyle(TermFlowPalette.textPrimary)
                            Spacer()
                            Text("整体 \(String(format: "%.1f", overallPercent))%")
                                .font(.system(size: 10, weight: .semibold, design: .rounded))
                                .foregroundStyle(TermFlowPalette.statusOK)
                        }
                        ForEach(monitor.metrics.disks) { disk in
                            DiskUsageRow(disk: disk)
                        }
                    }
                }
            }
            diskIOSection
        }
    }

    /// 磁盘 I/O 卡（性能 Tab 同款——读/写速率 + 折线 + 量程）
    private var diskIOSection: some View {
        MonitorCard(title: "磁盘 I/O", systemImage: "arrow.up.arrow.down", tint: TermFlowPalette.chartOrange) {
            if monitor.metrics.diskReadRate != nil || monitor.metrics.diskWriteRate != nil {
                HStack(spacing: 8) {
                    diskIORateBadge(icon: "arrowshape.down.fill", label: "读取",
                                    value: MonitorFormatting.rateText(monitor.metrics.diskReadRate ?? 0),
                                    color: TermFlowPalette.chartBlue)
                    diskIORateBadge(icon: "arrowshape.up.fill", label: "写入",
                                    value: MonitorFormatting.rateText(monitor.metrics.diskWriteRate ?? 0),
                                    color: TermFlowPalette.chartOrange)
                }
                if monitor.diskIOHistory.count >= 2 {
                    DualMetricChart(primary: monitor.diskIOHistory.map(\.read),
                                    secondary: monitor.diskIOHistory.map(\.write),
                                    primaryColor: TermFlowPalette.chartBlue,
                                    secondaryColor: TermFlowPalette.chartOrange)
                        .frame(height: 44)
                    let peak = max(monitor.diskIOHistory.map(\.read).max() ?? 0,
                                   monitor.diskIOHistory.map(\.write).max() ?? 0)
                    if peak > 0 {
                        Text("量程 0-\(MonitorFormatting.rateText(peak))")
                            .font(.system(size: 8))
                            .foregroundStyle(TermFlowPalette.textTertiary)
                    }
                } else {
                    Text("折线待第 2 轮采集")
                        .font(.system(size: 9))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                }
            } else {
                Text("速率待第二轮采集（Linux /proc/diskstats）")
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textSecondary)
            }
        }
    }

    private func diskIORateBadge(icon: String, label: String, value: String, color: Color) -> some View {
        HStack(spacing: 5) {
            Image(systemName: icon)
                .font(.system(size: 9))
                .foregroundStyle(color)
            VStack(alignment: .leading, spacing: 0) {
                Text(label)
                    .font(.system(size: 8))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                Text(value)
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(TermFlowPalette.textPrimary)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(color.opacity(0.10))
        .clipShape(RoundedRectangle(cornerRadius: 6))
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
                        Text("已用 \(MonitorFormatting.bytesText(disk.usedBytes)) / 共 \(MonitorFormatting.bytesText(disk.totalBytes)) · 可用 \(MonitorFormatting.bytesText(disk.totalBytes > disk.usedBytes ? disk.totalBytes - disk.usedBytes : 0))")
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
