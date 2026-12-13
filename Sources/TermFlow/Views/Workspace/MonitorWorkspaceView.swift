import SwiftUI

// MARK: - 右侧 Server Monitor（V2.0 §5：常驻监控面板）
// v0.12.0：彻底清除演示数据——无真实会话时显示空态（不再渲染 Mock 曲线/进程/磁盘）。
// 真实数据：活跃终端会话 → RealMonitorContent（MonitorSession SSH exec 采集，无值如实未知）。

struct MonitorWorkspaceView: View {
    @ObservedObject var context: WorkspaceContextModel
    @ObservedObject var appState: AppState
    @ObservedObject var monitor: MonitorManager
    /// 右栏内容是否真实可见：自定义面板据此决定是否占用采集连接
    var isVisible: Bool = true
    @State private var monitorTab: MonitorTab = .performance
    /// 监控表面：跟随当前 SSH 会话 / 用户自定义的多主机面板
    @AppStorage("termflow.monitor.surface.v1") private var surface: MonitorPanelSurface = .live

    enum MonitorTab: String, CaseIterable, Identifiable {
        case performance = "性能"
        case processes = "进程"
        case disks = "磁盘"
        var id: String { rawValue }
        var icon: String {
            switch self {
            case .performance: return "chart.xyaxis.line"
            case .processes: return "list.bullet.rectangle"
            case .disks: return "internaldrive"
            }
        }
    }

    /// 当前活动标签对应的监控模式（V2.0 阶段 3：只认当前标签，不串用其他连接的数据）
    private var mode: MonitorPanelMode {
        MonitorPanelMode.resolve(activeID: context.activeServerID ?? appState.activeTabID,
                                 tabs: appState.openTabs)
    }

    /// 精确按运行时 id 取终端会话——不做任何「同配置/上一个连接」的回退
    private func terminalSession(id: UUID) -> TerminalSession? {
        appState.openTabs.compactMap {
            if case .terminal(let s) = $0, s.id == id { return s } else { return nil }
        }.first
    }

    var body: some View {
        VStack(spacing: 0) {
            surfacePicker
            if surface == .live {
                liveContent
            } else {
                MonitorPanelWorkspaceView(appState: appState, monitor: monitor, isVisible: isVisible)
            }
        }
    }

    private var surfacePicker: some View {
        TermFlowSegmentedPicker(
            items: MonitorPanelSurface.allCases,
            selection: $surface,
            title: { $0.rawValue },
            icon: { $0.icon },
            glass: true
        )
        .padding(.horizontal, 10)
        .padding(.top, 8)
        .padding(.bottom, 4)
    }

    @ViewBuilder
    private var liveContent: some View {
        switch mode {
        case .ssh(let runtimeSessionID, _):
            if let session = terminalSession(id: runtimeSessionID) {
                // 不同 SSH 连接彻底重建视图，避免上一个连接的瞬时状态残留
                RealMonitorContent(session: session, monitor: monitor,
                                   monitorTab: $monitorTab)
                    .id(session.id)
            } else {
                emptyState
            }
        case .remoteDesktop(let proto):
            unsupportedProtocolState(proto)
        case .files:
            filesState
        case .none:
            emptyState
        }
    }

    private func panelHeader(_ subtitle: String) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 1) {
                Text("实时监控")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(TermFlowPalette.textPrimary)
                Text(subtitle)
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textTertiary)
            }
            Spacer()
        }
        .padding(.horizontal, 10)
        .frame(height: 44)
        // v0.28.97：头部不再铺灰底，与面板白色底连成一片
        .overlay(alignment: .bottom) { Rectangle().fill(TermFlowPalette.divider).frame(height: 1) }
    }

    private func capabilityMessage(icon: String, title: String, reason: String, hint: String) -> some View {
        VStack(spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 26, weight: .light))
                .foregroundStyle(TermFlowPalette.textTertiary)
            Text(title)
                .font(.system(size: 12))
                .foregroundStyle(TermFlowPalette.textSecondary)
                .multilineTextAlignment(.center)
            Text(reason)
                .font(.system(size: 10))
                .foregroundStyle(TermFlowPalette.textTertiary)
                .multilineTextAlignment(.center)
            Text(hint)
                .font(.system(size: 10))
                .foregroundStyle(TermFlowPalette.textTertiary)
                .multilineTextAlignment(.center)
        }
        .padding(.horizontal, 18)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var emptyState: some View {
        VStack(spacing: 0) {
            panelHeader("未连接")
            capabilityMessage(icon: "chart.line.uptrend.xyaxis",
                              title: "暂无监控数据",
                              reason: "设备监控跟随 SSH 终端连接。",
                              hint: "连接一台服务器后，这里显示它的实时性能 / 进程 / 磁盘")
        }
    }

    /// RDP / VNC：协议本身不提供设备监控能力（不创建 Provider、不读取任何 SSH 数据）
    private func unsupportedProtocolState(_ proto: SessionProtocol) -> some View {
        VStack(spacing: 0) {
            panelHeader("\(proto.label) · 不支持监控")
            capabilityMessage(icon: proto == .rdp ? "display" : "rectangle.on.rectangle",
                              title: "当前连接协议不支持设备监控",
                              reason: "设备监控通过独立 SSH 通道读取系统指标，\(proto.label) 远程桌面会话不提供该能力。",
                              hint: "登录同一台服务器的 SSH 连接后，即可在这里查看实时性能、进程与磁盘。")
        }
    }

    /// SFTP 文件标签：只承载文件传输，设备监控跟随该服务器的 SSH 终端
    private var filesState: some View {
        VStack(spacing: 0) {
            panelHeader("文件会话")
            capabilityMessage(icon: "folder",
                              title: "文件会话不采集设备监控",
                              reason: "SFTP 文件标签只承载文件传输，不建立监控连接。",
                              hint: "切换到该服务器的 SSH 终端标签即可查看实时性能、进程与磁盘。")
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

// MARK: - 真实监控（V2.0 阶段 2）：数据来自应用级 MonitorManager
// 监控属于具体 SSH 连接（键 = SessionConfig.id）：面板折叠、标签切换、窗口关闭
// 都不会停止采集；本视图只读取 Manager 的快照，不再持有 MonitorSession。

struct RealMonitorContent: View {
    @ObservedObject var session: TerminalSession
    @ObservedObject var monitor: MonitorManager
    @Binding var monitorTab: MonitorWorkspaceView.MonitorTab

    private var entry: MonitorEntry? { monitor.entry(for: session.config.id) }

    var body: some View {
        if let entry {
            MonitorLiveContent(entry: entry, terminal: session, monitor: monitor,
                               monitorTab: $monitorTab)
                .id(entry.session.id)
        } else {
            placeholder
        }
    }

    /// 会话已连接但监控 Provider 尚未就绪（凭据解析 / 建立独立 SSH 连接中）
    private var placeholder: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("实时监控")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(TermFlowPalette.textPrimary)
                    Text(placeholderSubtitle)
                        .font(.system(size: 9))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                }
                Spacer()
                if session.phase == .connected {
                    Button("重试") {
                        Task { await monitor.retry(using: session) }
                    }
                    .buttonStyle(TermFlowPageButtonStyle(kind: .standard)).clickableCursor()
                    .controlSize(.regular)
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 44)
            .background(TermFlowPalette.panelBackground)
            .overlay(alignment: .bottom) {
                Rectangle().fill(TermFlowPalette.divider).frame(height: 1)
            }

            MonitorLoadingRow(text: placeholderText)
            Spacer(minLength: 0)
        }
    }

    private var placeholderSubtitle: String { "未采集" }

    private var placeholderText: String {
        switch session.phase {
        case .connected: return "监控连接建立中…"
        case .connecting, .reconnecting: return "等待 SSH 连接完成…"
        case .failed: return "会话连接失败，暂不采集"
        default: return "会话未连接，暂不采集"
        }
    }
}

private struct MonitorLoadingRow: View {
    let text: String

    var body: some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text(text)
                .font(.system(size: 10))
                .foregroundStyle(TermFlowPalette.textSecondary)
        }
        .frame(maxWidth: .infinity, alignment: .center)
        .padding(.vertical, 16)
    }
}

/// 真实监控内容：头部（标题/更新时间/间隔/暂停）+ 概览卡 + 三 Tab
/// 只观察 Manager 持有的条目与会话，不承担任何采集生命周期。
struct MonitorLiveContent: View {
    @ObservedObject var entry: MonitorEntry
    @ObservedObject var terminal: TerminalSession
    @ObservedObject var monitor: MonitorManager
    @ObservedObject var live: MonitorSession
    @Binding var monitorTab: MonitorWorkspaceView.MonitorTab

    init(entry: MonitorEntry, terminal: TerminalSession, monitor: MonitorManager,
         monitorTab: Binding<MonitorWorkspaceView.MonitorTab>) {
        self.entry = entry
        self.terminal = terminal
        self.monitor = monitor
        self._live = ObservedObject(wrappedValue: entry.session)
        self._monitorTab = monitorTab
    }

    var body: some View {
        VStack(spacing: 0) {
            realHeader
            overviewCard
            realTabRow
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if let stale = entry.stale {
                        // 断开：保留最后一次成功数据，但明确标记过期、断开时间与最后更新时间
                        staleBanner(stale)
                    }
                    if live.lastUpdated == nil {
                        if case .failed(let message) = live.phase, entry.stale == nil {
                            monitorFailureCard(message)
                        } else if entry.stale != nil {
                            staleEmptyHint
                        } else {
                            MonitorLoadingRow(text: loadingText)
                        }
                    } else {
                        monitorTabContent
                    }
                }
                .padding(10)
            }
        }
    }

    @ViewBuilder
    private var monitorTabContent: some View {
        switch monitorTab {
        case .performance:
            RealPerformanceTab(monitor: live)
        case .processes:
            RealProcessTab(monitor: live)
        case .disks:
            RealDiskTab(monitor: live)
        }
    }

    private var staleEmptyHint: some View {
        Text("暂无历史数据（连接断开前尚未完成首轮采集）")
            .font(.system(size: 10))
            .foregroundStyle(TermFlowPalette.textTertiary)
            .frame(maxWidth: .infinity, alignment: .center)
            .padding(.vertical, 12)
    }

    private var loadingText: String {
        if entry.isUserPaused { return "监控已暂停" }
        switch live.phase {
        case .connecting, .idle: return "正在建立监控连接…"
        case .closed: return "监控已停止"
        default: return "正在等待首轮采集…"
        }
    }

    /// 头部：只保留「实时监控」标题与右侧采集控制（间隔/暂停/刷新）
    private var realHeader: some View {
        HStack(spacing: 6) {
            Image(systemName: "waveform.path.ecg")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(TermFlowPalette.textSecondary)
            Text("实时监控")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(TermFlowPalette.textPrimary)
            Spacer(minLength: 2)
        }
        .padding(.horizontal, 10)
        .frame(height: 44)
        .background(TermFlowPalette.panelBackground)
    }

    /// 主机信息卡（v0.28.1：参照实时监控设计——服务器图标 + IP + 登录地址 + 属性行；
    /// 数据来自 probeScript 段 9 + /proc/uptime；缺项如实显示「未知」不用模拟数据）
    private var overviewCard: some View {
        let m: MonitorSession.Metrics? = live.lastUpdated == nil ? nil : live.metrics
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 8) {
                Image(systemName: "server.rack")
                    .font(.system(size: 18, weight: .light))
                    .foregroundStyle(TermFlowPalette.accent)
                    .frame(width: 34, height: 34)
                    .background(TermFlowPalette.accent.opacity(0.12))
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                VStack(alignment: .leading, spacing: 1) {
                    // 标题显示会话名称（与「会话」列表一致：有自定义名为名称，否则为主机地址）；
                    // 远端主机名在下方「主机名」行单独展示
                    Text(terminal.config.name.isEmpty ? terminal.config.host : terminal.config.name)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(TermFlowPalette.textPrimary)
                        .lineLimit(1)
                    Text("\(terminal.config.username)@\(terminal.config.host):\(String(terminal.config.port))")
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
            hostAttrRow("CPU", m?.host.modelName ?? "未知")
            hostAttrRow("主机名", m?.host.hostname ?? "未知")
            hostAttrRow("IP", "\(terminal.config.host)")
            hostAttrRow("架构", m?.host.arch ?? "未知")
            hostAttrRow("启动", m?.host.bootTime ?? "未知")
            if let up = m?.uptimeSeconds {
                hostAttrRow("运行时长", MonitorFormatting.uptimeText(up), valueColor: TermFlowPalette.statusOK)
            } else {
                hostAttrRow("运行时长", "未知（非 Linux 或未上报）")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(TermFlowPalette.cardBackground)
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(TermFlowPalette.divider))
        // 与下方 Tab 行 / 性能卡片共用同一左右内缩（各 10pt），保证上下宽度一致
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

    /// 状态取自监控会话本身（而非终端会话）——暂停/断开/失败要如实显示
    private var realStatusLabel: String {
        if entry.isUserPaused { return "已暂停" }
        if entry.stale != nil { return "已断开" }
        switch live.phase {
        case .connected: return "采集正常"
        case .connecting: return "连接中"
        case .failed: return "采集失败"
        case .closed: return "已停止"
        case .idle: return "未启动"
        }
    }

    private var monitorStatusColor: Color {
        if entry.isUserPaused { return TermFlowPalette.textTertiary }
        if entry.stale != nil { return TermFlowPalette.statusWarn }
        switch live.phase {
        case .connected: return TermFlowPalette.statusOK
        case .connecting: return TermFlowPalette.statusWarn
        case .failed: return TermFlowPalette.statusError
        case .closed, .idle: return TermFlowPalette.textTertiary
        }
    }

    private func timeText(_ date: Date) -> String {
        date.formatted(date: .omitted, time: .standard)
    }

    private func lastUpdatedText(_ date: Date?) -> String {
        guard let date else { return "无历史数据" }
        return "最后数据 \(timeText(date))"
    }

    /// 断开说明：原因 + 断开时刻 + 最后成功采集时刻（旧数据不得再当作实时数据）
    private func staleDetail(_ stale: MonitorEntry.StaleInfo) -> String {
        var parts: [String] = []
        if !stale.reason.isEmpty { parts.append(stale.reason) }
        parts.append("断开于 \(timeText(stale.since))")
        parts.append(lastUpdatedText(stale.lastUpdated))
        return parts.joined(separator: " · ")
    }

    /// 断开提示：保留最后一次成功数据，并明确标记过期与最后更新时间
    private func staleBanner(_ stale: MonitorEntry.StaleInfo) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: "wifi.exclamationmark")
                .font(.system(size: 10))
                .foregroundStyle(TermFlowPalette.statusWarn)
            VStack(alignment: .leading, spacing: 2) {
                Text("监控连接已断开 · 数据非实时")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(TermFlowPalette.textPrimary)
                Text(staleDetail(stale))
                    .font(.system(size: 9))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            Button("重试") {
                Task { await monitor.retry(using: terminal) }
            }
            .buttonStyle(TermFlowPageButtonStyle(kind: .standard)).clickableCursor()
            .controlSize(.regular)
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(TermFlowPalette.statusWarn.opacity(0.08))
        .overlay(RoundedRectangle(cornerRadius: 6)
            .strokeBorder(TermFlowPalette.statusWarn.opacity(0.3)))
        .clipShape(RoundedRectangle(cornerRadius: 6))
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
                Task { await monitor.retry(using: terminal) }
            }
            .buttonStyle(TermFlowPageButtonStyle(kind: .standard)).clickableCursor()
            .controlSize(.regular)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(TermFlowPalette.cardBackground)
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(TermFlowPalette.divider))
    }


    private var realTabRow: some View {
        TermFlowSegmentedPicker(
            items: MonitorWorkspaceView.MonitorTab.allCases,
            selection: $monitorTab,
            title: { $0.rawValue },
            icon: { $0.icon },
            // 与运维页签一致：白底玻璃轨道 + 按住/拖动时的液态玻璃透镜与边缘折射
            glass: true
        )
        .padding(.top, 8)
        .padding(.horizontal, 10)
    }
}

// MARK: 真实监控三 Tab（数据源 MonitorSession.metrics；无值如实显示未知）

struct RealPerformanceTab: View {
    @ObservedObject var monitor: MonitorSession
    /// 每核心列表默认展示 5 个，其余展开
    @State private var showAllCores = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            cpuCard
            memoryCard
            networkCard
            diskIOCard
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var cpuCard: some View {
        MonitorCard(title: "CPU 使用率", systemImage: "cpu.fill", tint: TermFlowPalette.chartBlue) {
            if let cpu = monitor.metrics.cpuPercent {
                let cores = monitor.metrics.cpuCores
                let peak = chartPeak(monitor.cpuHistory)
                HStack(alignment: .top, spacing: 8) {
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        Text(String(format: "%.1f", cpu))
                            .font(.system(size: 30, weight: .semibold, design: .rounded))
                            .foregroundStyle(cpuColor(cpu))
                        Text("%")
                            .font(.system(size: 13))
                            .foregroundStyle(TermFlowPalette.textSecondary)
                    }
                    Spacer(minLength: 4)
                    VStack(alignment: .trailing, spacing: 3) {
                        Text(cpuStatusText(cpu))
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(cpuColor(cpu))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(cpuColor(cpu).opacity(0.12)))
                        if let count = monitor.metrics.cpuCount {
                            Text("\(count) 核心 · 均 \(String(format: "%.1f", cores.isEmpty ? cpu : cores.reduce(0, +) / Double(cores.count)))%")
                                .font(.system(size: 9))
                                .foregroundStyle(TermFlowPalette.textTertiary)
                        }
                        Text("量程 0%-\(String(format: "%.0f", peak))%")
                            .font(.system(size: 9))
                            .foregroundStyle(TermFlowPalette.textTertiary)
                    }
                }
                MetricChart(values: monitor.cpuHistory, color: cpuColor(cpu))
                    .frame(height: 46)

                if !cores.isEmpty {
                    Divider().overlay(TermFlowPalette.divider)
                    coreSection(cores)
                }
            } else {
                Text("CPU 差分待第二轮采集（Linux /proc/stat）")
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textSecondary)
            }
        }
    }

    /// 每核心使用率：默认 5 个，可展开全部
    private func coreSection(_ cores: [Double]) -> some View {
        let visible = showAllCores ? cores : Array(cores.prefix(5))
        let maxIndex = cores.indices.max { cores[$0] < cores[$1] } ?? 0
        let minIndex = cores.indices.min { cores[$0] < cores[$1] } ?? 0
        return VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text("每核心使用率")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(TermFlowPalette.textPrimary)
                Spacer()
                Text("max C\(maxIndex) \(corePercentText(cores[maxIndex])) · min C\(minIndex) \(corePercentText(cores[minIndex]))")
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundStyle(TermFlowPalette.textTertiary)
            }
            ForEach(Array(visible.enumerated()), id: \.offset) { index, value in
                HStack(spacing: 8) {
                    Text("C\(index)")
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundStyle(TermFlowPalette.textSecondary)
                        .frame(width: 22, alignment: .leading)
                    coreTickBar(value)
                    Text(corePercentText(value))
                        .font(.system(size: 9, weight: .medium, design: .rounded))
                        .foregroundStyle(cpuColor(value))
                        .frame(width: 30, alignment: .trailing)
                }
            }
            if cores.count > 5 {
                Button {
                    withAnimation(.easeInOut(duration: 0.15)) { showAllCores.toggle() }
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: showAllCores ? "chevron.up" : "chevron.down")
                            .font(.system(size: 7, weight: .semibold))
                        Text(showAllCores ? "收起" : "展开")
                            .font(.system(size: 9))
                    }
                    .foregroundStyle(TermFlowPalette.textSecondary)
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.plain)
                .clickableCursor()
            }
        }
    }

    /// 每核心百分比文案：不足 1% 时保留一位小数（0.4%），避免「0% 却亮格」的歧义
    private func corePercentText(_ value: Double) -> String {
        if value > 0 && value < 1 {
            return String(format: "%.1f%%", value)
        }
        return String(format: "%.0f%%", value)
    }

    /// 24 格刻度条：按使用率点亮（绿色为主，60%/80% 以上沿用警示色）。
    /// 低占用放大：0–10% 一一对应 10 格（1% 亮 1 格、2% 亮 2 格），
    /// 10–100% 线性映射到剩余 14 格；任意非零占用至少亮 1 格。
    private func coreTickBar(_ percent: Double) -> some View {
        let total = 24
        let clamped = min(100, max(0, percent))
        let cells: Double
        if clamped <= 10 {
            cells = clamped                                  // 1% → 1 格，10% → 10 格
        } else {
            cells = 10 + (clamped - 10) / 90 * Double(total - 10)
        }
        var active = Int(cells.rounded())
        if clamped > 0 { active = max(1, active) }
        active = min(total, active)
        return HStack(spacing: 2) {
            ForEach(0..<total, id: \.self) { index in
                RoundedRectangle(cornerRadius: 1)
                    .fill(index < active ? coreTickColor(percent)
                                         : TermFlowPalette.textTertiary.opacity(0.16))
                    .frame(height: 7)
            }
        }
    }

    /// 刻度点亮色：常规绿色，高占用与数字/状态徽标保持同一套警示语义
    private func coreTickColor(_ value: Double) -> Color {
        if value >= 80 { return TermFlowPalette.statusError }
        if value >= 60 { return TermFlowPalette.statusWarn }
        return TermFlowPalette.statusOK
    }

    private func chartPeak(_ values: [Double]) -> Double {
        let raw = max(values.max() ?? 0, 1)
        let step = raw <= 5 ? 5.0 : ceil(raw / 5) * 5
        return min(100, step)
    }

    private func cpuStatusText(_ value: Double) -> String {
        if value >= 80 { return "过高" }
        if value >= 60 { return "偏高" }
        return "正常"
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
        MonitorCard(title: "内存使用", systemImage: "memorychip.fill", tint: TermFlowPalette.chartPurple) {
            if let total = monitor.metrics.memTotalBytes, total > 0 {
                let used = min(monitor.metrics.memUsedBytes ?? 0, total)
                let cached = min(monitor.metrics.memCachedBytes ?? 0, total - used)
                let free = total > (used + cached) ? total - used - cached : 0
                // 可用 = MemAvailable = 剩余 + 可回收缓存（即 total - used）；
                // 不等于「剩余」，否则会把 2.6GB 缓存误报成只剩 125MB
                let available = total - used
                let percent = Double(used) / Double(total) * 100
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .top) {
                        HStack(alignment: .firstTextBaseline, spacing: 4) {
                            Text(String(format: "%.1f", percent))
                                .font(.system(size: 30, weight: .semibold, design: .rounded))
                                .foregroundStyle(TermFlowPalette.statusOK)
                            Text("%")
                                .font(.system(size: 13))
                                .foregroundStyle(TermFlowPalette.textSecondary)
                        }
                        Spacer(minLength: 4)
                        VStack(alignment: .trailing, spacing: 3) {
                            Text("\(MonitorFormatting.bytesText(used)) / \(MonitorFormatting.bytesText(total))")
                                .font(.system(size: 9, design: .monospaced))
                                .foregroundStyle(TermFlowPalette.textTertiary)
                                .lineLimit(1)
                                .minimumScaleFactor(0.75)
                            Text("可用 \(MonitorFormatting.bytesText(available))")
                                .font(.system(size: 9))
                                .foregroundStyle(TermFlowPalette.textTertiary)
                                .lineLimit(1)
                                .minimumScaleFactor(0.75)
                        }
                    }

                    SegmentBar(segments: [
                        (Double(used) / Double(total), TermFlowPalette.statusOK, "在用 \(MonitorFormatting.bytesText(used))"),
                        (Double(cached) / Double(total), TermFlowPalette.chartBlue, "缓存 \(MonitorFormatting.bytesText(cached))"),
                        (Double(free) / Double(total), TermFlowPalette.textTertiary.opacity(0.3), "剩余 \(MonitorFormatting.bytesText(free))"),
                    ])

                    Divider().overlay(TermFlowPalette.divider)

                    HStack {
                        Text("内存分布")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(TermFlowPalette.textPrimary)
                        Spacer()
                        Text("\(MonitorFormatting.bytesText(used)) / \(MonitorFormatting.bytesText(total))")
                            .font(.system(size: 9, design: .monospaced))
                            .foregroundStyle(TermFlowPalette.textSecondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)
                    }
                    legendRow(segments: [
                        (TermFlowPalette.statusOK, "在用 \(MonitorFormatting.bytesText(used))"),
                        (TermFlowPalette.chartBlue, "缓存 \(MonitorFormatting.bytesText(cached))"),
                        (TermFlowPalette.textTertiary.opacity(0.5), "剩余 \(MonitorFormatting.bytesText(free))"),
                    ])

                    if let sw = monitor.metrics.swapTotalBytes, sw > 0 {
                        Divider().overlay(TermFlowPalette.divider)
                        HStack {
                            Text("Swap 交换分区")
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(TermFlowPalette.textPrimary)
                            Spacer()
                            Text("\(MonitorFormatting.bytesText(monitor.metrics.swapUsedBytes ?? 0)) / \(MonitorFormatting.bytesText(sw))")
                                .font(.system(size: 9, design: .monospaced))
                                .foregroundStyle(TermFlowPalette.textSecondary)
                                .lineLimit(1)
                                .minimumScaleFactor(0.75)
                        }
                        SegmentBar(segments: [
                            (Double(monitor.metrics.swapUsedBytes ?? 0) / Double(sw),
                             TermFlowPalette.chartPurple, "Swap 已用"),
                        ])
                    }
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
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                }
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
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

// MARK: 进程 Tab（v0.33.8：去掉无意义的 CPU/内存切换；CPU 降序 + 双指标条 + 峰值摘要）

struct RealProcessTab: View {
    @ObservedObject var monitor: MonitorSession

    /// 远端脚本已按 CPU 降序取前 50；这里再排一次兜底（老快照/回退路径不保证顺序）
    private var displayList: [MonitorSession.ProcessSample] {
        let base = monitor.metrics.processes.isEmpty ? monitor.metrics.topByCPU : monitor.metrics.processes
        return base.sorted { $0.cpu > $1.cpu }
    }

    private var cpuPeak: MonitorSession.ProcessSample? {
        displayList.max { $0.cpu < $1.cpu }
    }

    /// 内存峰值优先取独立采集的内存榜（低 CPU、高内存的进程也可能不在 CPU 前 50 里）
    private var memPeak: MonitorSession.ProcessSample? {
        let pool = monitor.metrics.topByMem.isEmpty ? displayList : monitor.metrics.topByMem
        return pool.max { $0.mem < $1.mem }
    }

    var body: some View {
        MonitorCard(title: "运行进程", systemImage: "list.bullet.rectangle", tint: TermFlowPalette.chartBlue) {
            let list = displayList
            if list.isEmpty {
                Text("暂无数据（等待采集）")
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textSecondary)
            } else {
                VStack(alignment: .leading, spacing: 7) {
                    summary(list)
                    header
                    VStack(spacing: 1) {
                        ForEach(Array(list.enumerated()), id: \.element.id) { index, process in
                            processRow(process, rank: index + 1)
                        }
                    }
                    footer(list)
                }
            }
        }
    }

    // MARK: 摘要

    private func summary(_ list: [MonitorSession.ProcessSample]) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text("\(monitor.metrics.processCount ?? list.count) 个运行进程")
                    .font(.system(size: 9, weight: .medium))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                Text("· 按 CPU 降序")
                    .font(.system(size: 8))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                Spacer()
                Text("显示前 \(list.count)")
                    .font(.system(size: 8, design: .monospaced))
                    .foregroundStyle(TermFlowPalette.textTertiary)
            }
            HStack(spacing: 6) {
                if let peak = cpuPeak, peak.cpu > 0 {
                    peakChip(icon: "cpu", label: "CPU", value: peak.cpu,
                             name: peak.command, color: cpuColor(peak.cpu))
                }
                if let peak = memPeak, peak.mem > 0 {
                    peakChip(icon: "memorychip", label: "内存", value: peak.mem,
                             name: peak.command, color: memColor(peak.mem))
                }
                Spacer(minLength: 0)
            }
        }
    }

    private func peakChip(icon: String, label: String, value: Double,
                          name: String, color: Color) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon)
                .font(.system(size: 8, weight: .semibold))
                .foregroundStyle(color)
            Text(label)
                .font(.system(size: 8))
                .foregroundStyle(TermFlowPalette.textTertiary)
            Text(String(format: "%.1f%%", value))
                .font(.system(size: 9, weight: .semibold, design: .monospaced))
                .foregroundStyle(color)
            Text(name)
                .font(.system(size: 8, design: .monospaced))
                .foregroundStyle(TermFlowPalette.textSecondary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        .background(Capsule().fill(color.opacity(0.09)))
        .overlay(Capsule().strokeBorder(color.opacity(0.18), lineWidth: 0.5))
        .accessibilityLabel("\(label)峰值 \(String(format: "%.1f", value))%，\(name)")
    }

    // MARK: 表头与行

    // 300pt 窄面板下仍要保留可读的进程名：压缩排名/PID/指标列，把余量留给命令列。
    private var header: some View {
        HStack(spacing: 4) {
            Color.clear.frame(width: 14, height: 1)
            Text("PID")
                .font(.system(size: 8, weight: .semibold))
                .foregroundStyle(TermFlowPalette.textTertiary)
                .frame(width: 36, alignment: .leading)
            Text("进程")
                .font(.system(size: 8, weight: .semibold))
                .foregroundStyle(TermFlowPalette.textTertiary)
            Spacer(minLength: 4)
            Text("CPU ↓")
                .font(.system(size: 8, weight: .semibold))
                .foregroundStyle(TermFlowPalette.chartBlue.opacity(0.85))
                .frame(width: 64, alignment: .trailing)
            Text("内存")
                .font(.system(size: 8, weight: .semibold))
                .foregroundStyle(TermFlowPalette.textTertiary)
                .frame(width: 64, alignment: .trailing)
        }
        .padding(.horizontal, 5)
    }

    private func processRow(_ p: MonitorSession.ProcessSample, rank: Int) -> some View {
        HStack(spacing: 4) {
            Text("\(rank)")
                .font(.system(size: 9, weight: rank <= 3 ? .semibold : .regular,
                              design: .monospaced))
                .foregroundStyle(rankColor(rank))
                .frame(width: 14, alignment: .trailing)
            Text(String(p.pid))
                .font(.system(size: 9, design: .monospaced))
                .foregroundStyle(TermFlowPalette.textTertiary)
                .frame(width: 36, alignment: .leading)
            Text(p.command)
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(p.cpu > 0 || p.mem > 0
                                 ? TermFlowPalette.textPrimary : TermFlowPalette.textSecondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
                .help(p.command)
            metricMeter(value: p.cpu, color: cpuColor(p.cpu))
            metricMeter(value: p.mem, color: memColor(p.mem))
        }
        .padding(.horizontal, 5)
        .frame(height: 22)
        .background(rowBackground(rank))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("第 \(rank) 名，\(p.command)，PID \(p.pid)，CPU \(String(format: "%.1f", p.cpu))%，内存 \(String(format: "%.1f", p.mem))%")
    }

    /// 指标条：长度表达相对占用，数值仍保留精确到 0.1%（窄面板压缩到 64pt）
    private func metricMeter(value: Double, color: Color) -> some View {
        HStack(spacing: 4) {
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(TermFlowPalette.segmentTrack)
                    if value > 0 {
                        Capsule()
                            .fill(color.opacity(0.9))
                            .frame(width: max(2, geo.size.width * min(value, 100) / 100))
                    }
                }
            }
            .frame(width: 31, height: 4)
            Text(String(format: "%.1f", value))
                .font(.system(size: 9, design: .monospaced))
                .foregroundStyle(value > 0 ? color : TermFlowPalette.textTertiary)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .frame(width: 29, alignment: .trailing)
        }
        .frame(width: 64, alignment: .trailing)
    }

    private func footer(_ list: [MonitorSession.ProcessSample]) -> some View {
        HStack(spacing: 5) {
            if list.allSatisfy({ $0.cpu == 0 && $0.mem == 0 }) {
                Image(systemName: "moon.zzz")
                    .font(.system(size: 8))
                Text("本轮采样占用均接近 0，系统可能处于空闲状态")
            } else {
                Text("仅展示占用最高的 \(list.count) 个进程，随监控刷新")
            }
            Spacer()
        }
        .font(.system(size: 8))
        .foregroundStyle(TermFlowPalette.textTertiary)
    }

    // MARK: 颜色

    private func rankColor(_ rank: Int) -> Color {
        switch rank {
        case 1: return TermFlowPalette.statusError
        case 2: return TermFlowPalette.statusWarn
        case 3: return TermFlowPalette.chartBlue
        default: return TermFlowPalette.textTertiary
        }
    }

    private func rowBackground(_ rank: Int) -> some View {
        RoundedRectangle(cornerRadius: 5, style: .continuous)
            .fill(rank == 1
                  ? TermFlowPalette.statusError.opacity(0.06)
                  : (rank.isMultiple(of: 2)
                     ? TermFlowPalette.panelSubBackground.opacity(0.35)
                     : Color.clear))
    }

    private func cpuColor(_ value: Double) -> Color {
        if value >= 80 { return TermFlowPalette.statusError }
        if value >= 50 { return TermFlowPalette.statusWarn }
        return TermFlowPalette.chartBlue
    }

    private func memColor(_ value: Double) -> Color {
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
    @State private var expanded = false

    private var tint: Color {
        if disk.percent >= 85 { return TermFlowPalette.statusError }
        if disk.percent >= 70 { return TermFlowPalette.statusWarn }
        return TermFlowPalette.chartGreen
    }

    private var fraction: Double {
        disk.totalBytes > 0 ? min(Double(disk.usedBytes) / Double(disk.totalBytes), 1) : 0
    }

    private var availableBytes: UInt64 {
        disk.totalBytes > disk.usedBytes ? disk.totalBytes - disk.usedBytes : 0
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                withAnimation(.easeInOut(duration: 0.16)) { expanded.toggle() }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 8, weight: .semibold))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                        .frame(width: 10)
                    Image(systemName: "internaldrive.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(tint)
                    Text(disk.mount)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(TermFlowPalette.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 6)
                    Text("\(String(format: "%.1f", disk.percent))%")
                        .font(.system(size: 11, weight: .semibold, design: .rounded))
                        .foregroundStyle(tint)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .clickableCursor()
            .help(expanded ? "收起磁盘详情" : "查看磁盘详情")

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(TermFlowPalette.textTertiary.opacity(0.15))
                    Capsule().fill(tint)
                        .frame(width: geo.size.width * CGFloat(fraction))
                }
            }
            .frame(height: 6)

            HStack {
                Text("\(MonitorFormatting.bytesText(disk.usedBytes)) / \(MonitorFormatting.bytesText(disk.totalBytes))")
                Spacer()
                Text("可用 \(MonitorFormatting.bytesText(availableBytes))")
            }
            .font(.system(size: 9, design: .monospaced))
            .foregroundStyle(TermFlowPalette.textSecondary)

            if expanded {
                LazyVGrid(columns: [GridItem(.flexible(), alignment: .leading),
                                    GridItem(.flexible(), alignment: .leading)],
                          alignment: .leading, spacing: 5) {
                    detailPair("文件系统", disk.device, mono: true)
                    detailPair("类型", disk.fstype.isEmpty ? "未知" : disk.fstype)
                    detailPair("总容量", MonitorFormatting.bytesText(disk.totalBytes))
                    detailPair("已使用", MonitorFormatting.bytesText(disk.usedBytes), tint: tint)
                    detailPair("可用", MonitorFormatting.bytesText(availableBytes))
                    detailPair("使用率", String(format: "%.1f%%", disk.percent), tint: tint)
                }
                .padding(.top, 2)
            }
        }
        .padding(.vertical, 5)
    }

    private func detailPair(_ label: String, _ value: String, mono: Bool = true, tint: Color? = nil) -> some View {
        HStack(spacing: 4) {
            Text(label)
                .font(.system(size: 9))
                .foregroundStyle(TermFlowPalette.textTertiary)
            Spacer(minLength: 2)
            Text(value)
                .font(.system(size: 9, weight: tint == nil ? .regular : .semibold,
                              design: mono ? .monospaced : .default))
                .foregroundStyle(tint ?? TermFlowPalette.textSecondary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }
}
