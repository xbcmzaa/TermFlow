import SwiftUI

// MARK: - 右侧 Server Monitor（V2.0 §5：常驻监控面板，UI Phase 1 / Mock 数据）
// 服务器概览卡（§5.3）→ 采集控制（§5.2）→ 三个一级 Tab：性能 / 进程 / 磁盘（§5.4）

struct MonitorWorkspaceView: View {
    @ObservedObject var engine: MockDataEngine
    @ObservedObject var context: WorkspaceContextModel
    @State private var monitorTab: MonitorTab = .performance

    enum MonitorTab: String, CaseIterable, Identifiable {
        case performance = "性能"
        case processes = "进程"
        case disks = "磁盘"
        var id: String { rawValue }
    }

    private var activeServer: MockServer? {
        if let id = context.activeServerID, let s = engine.servers.first(where: { $0.id == id }) { return s }
        return engine.servers.first { $0.status == .connected } ?? engine.servers.first
    }

    private var latestFrame: MockMetricFrame? {
        guard let server = activeServer else { return nil }
        return engine.histories[server.id]?.last
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            if let server = activeServer {
                overviewCard(server)
                tabRow
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        switch monitorTab {
                        case .performance:
                            PerformanceTab(engine: engine, server: server)
                        case .processes:
                            ProcessTopTab(engine: engine, server: server)
                        case .disks:
                            DiskTab(engine: engine, server: server)
                        }
                    }
                    .padding(10)
                }
            } else {
                Spacer()
                Text("暂无服务器")
                    .font(.system(size: 12))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                Spacer()
            }
        }
    }

    // MARK: 顶部（标题 + 采集控制 §5.2）

    private var header: some View {
        HStack(spacing: 6) {
            VStack(alignment: .leading, spacing: 1) {
                Text("服务器监控")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(TermFlowPalette.textPrimary)
                if let updated = engine.lastUpdated {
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
                ForEach([1.0, 2.0, 5.0, 10.0, 30.0], id: \.self) { seconds in
                    Button("\(Int(seconds)) 秒") { engine.interval = seconds }
                }
            } label: {
                HStack(spacing: 3) {
                    Text("\(Int(engine.interval))s")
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
            .help("采集间隔")

            monitorIconButton(system: engine.paused ? "play.fill" : "pause.fill",
                              help: engine.paused ? "恢复采集" : "暂停采集") {
                engine.paused.toggle()
            }
            monitorIconButton(system: "arrow.clockwise", help: "立即刷新") {
                engine.refreshNow()
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 44)
        .background(TermFlowPalette.panelSubBackground)
    }

    private func monitorIconButton(system: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: system)
                .font(.system(size: 10))
                .foregroundStyle(TermFlowPalette.textSecondary)
                .frame(width: 24, height: 22)
                .background(RoundedRectangle(cornerRadius: 5).fill(TermFlowPalette.cardBackground))
                .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(TermFlowPalette.divider, lineWidth: 0.5))
        }
        .buttonStyle(.plain)
        .help(help)
    }

    // MARK: 概览卡（§5.3：无法获取显示未知，不用模拟数据代替——Mock 阶段即演示值）

    private func overviewCard(_ server: MockServer) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Circle().fill(TermFlowPalette.statusOK).frame(width: 6, height: 6)
                Text(server.name)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(TermFlowPalette.textPrimary)
                Spacer()
                Text(server.status.label)
                    .font(.system(size: 9))
                    .foregroundStyle(TermFlowPalette.statusOK)
            }
            infoRow("账号", server.displayTitle)
            infoRow("系统", server.osName == "未知" ? "未知（待连接后获取）" : server.osName)
            infoRow("主机名", server.hostname)
            infoRow("内核", server.kernel)
            infoRow("架构", server.arch)
            infoRow("启动", server.bootTime)
            infoRow("运行", server.uptimeText)
        }
        .padding(10)
        .background(TermFlowPalette.cardBackground)
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(TermFlowPalette.divider))
        .padding(.horizontal, 10)
        .padding(.top, 8)
    }

    private func infoRow(_ label: String, _ value: String) -> some View {
        HStack {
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

    // MARK: Tab 行

    private var tabRow: some View {
        HStack(spacing: 0) {
            ForEach(MonitorTab.allCases) { tab in
                Button {
                    monitorTab = tab   // v0.9.0：去 withAnimation（@State 闭包内赋值实测不生效，同分屏/导航栏坑）
                } label: {
                    VStack(spacing: 3) {
                        Text(tab.rawValue)
                            .font(.system(size: 11, weight: monitorTab == tab ? .semibold : .regular))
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

// MARK: - 性能 Tab（§5.5–5.8：CPU / Memory / Disk IO / Network IO）

private struct PerformanceTab: View {
    @ObservedObject var engine: MockDataEngine
    let server: MockServer
    @State private var coresExpanded = false

    private var history: [MockMetricFrame] { engine.histories[server.id] ?? [] }
    private var frame: MockMetricFrame? { history.last }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            cpuCard
            memoryCard
            diskIOCard
            networkCard
        }
    }

    // MARK: CPU（§5.5）

    private var cpuCard: some View {
        MonitorCard(title: "CPU") {
            if let f = frame {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(String(format: "%.1f", f.cpuPercent))
                        .font(.system(size: 26, weight: .semibold, design: .rounded))
                        .foregroundStyle(cpuColor(f.cpuPercent))
                    Text("%")
                        .font(.system(size: 12))
                        .foregroundStyle(TermFlowPalette.textSecondary)
                    Spacer()
                    VStack(alignment: .trailing, spacing: 1) {
                        Text("Load \(String(format: "%.2f", f.load1)) · \(String(format: "%.2f", f.load5)) · \(String(format: "%.2f", f.load15))")
                            .font(.system(size: 9, design: .monospaced))
                            .foregroundStyle(TermFlowPalette.textSecondary)
                        HStack(spacing: 4) {
                            Text("\(f.cpuCores.count) 核")
                                .font(.system(size: 9))
                                .foregroundStyle(TermFlowPalette.textTertiary)
                            Button {
                                coresExpanded.toggle()   // v0.9.0：去 withAnimation（同上）
                            } label: {
                                Image(systemName: coresExpanded ? "chevron.up" : "chevron.down")
                                    .font(.system(size: 8, weight: .semibold))
                                    .foregroundStyle(TermFlowPalette.textSecondary)
                            }
                            .buttonStyle(.plain)
                            .help(coresExpanded ? "折叠核心列表" : "展开每核心使用率")
                        }
                    }
                }
                MetricChart(values: history.map(\.cpuPercent), color: cpuColor(f.cpuPercent))
                    .frame(height: 44)

                // 用户态/系统态/IO Wait/Idle 分段条（§5.5）
                CpuSegmentBar(user: f.cpuUser, system: f.cpuSystem, ioWait: f.cpuIOWait, idle: f.cpuIdle)

                if coresExpanded {
                    let columns = [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())]
                    LazyVGrid(columns: columns, spacing: 4) {
                        ForEach(Array(f.cpuCores.enumerated()), id: \.offset) { index, usage in
                            VStack(spacing: 2) {
                                RoundedRectangle(cornerRadius: 1)
                                    .fill(cpuColor(usage).opacity(0.35))
                                    .frame(height: 16)
                                    .overlay(alignment: .bottom) {
                                        RoundedRectangle(cornerRadius: 1)
                                            .fill(cpuColor(usage))
                                            .frame(height: 16 * CGFloat(min(usage / 100, 1)))
                                    }
                                Text("C\(index)")
                                    .font(.system(size: 8, design: .monospaced))
                                    .foregroundStyle(TermFlowPalette.textTertiary)
                            }
                        }
                    }
                }
            } else {
                Text("暂无数据")
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textSecondary)
            }
        }
    }

    private func cpuColor(_ value: Double) -> Color {
        if value >= 80 { return TermFlowPalette.statusError }
        if value >= 60 { return TermFlowPalette.statusWarn }
        return TermFlowPalette.chartBlue
    }

    // MARK: 内存（§5.6：物理与 Swap 分开；Cached 不算不可用）

    private var memoryCard: some View {
        MonitorCard(title: "内存") {
            if let f = frame {
                UsageRow(label: "物理内存",
                        used: f.memUsedGB, total: f.memTotalGB,
                        detail: "已用 \(fmt(f.memUsedGB)) / 可用 \(fmt(f.memAvailableGB)) · Cached \(fmt(f.memCachedGB)) · Buffers \(fmt(f.memBuffersGB))")
                if f.swapTotalGB > 0 {
                    UsageRow(label: "Swap", used: f.swapUsedGB, total: f.swapTotalGB,
                            detail: "已用 \(fmt(f.swapUsedGB)) / 共 \(fmt(f.swapTotalGB))",
                            barColor: TermFlowPalette.chartPurple)
                }
            } else {
                Text("暂无数据").font(.system(size: 10)).foregroundStyle(TermFlowPalette.textSecondary)
            }
        }
    }

    // MARK: 磁盘 IO（§5.7：容量与 IO 分开——容量见"磁盘"Tab）

    private var diskIOCard: some View {
        MonitorCard(title: "磁盘 IO") {
            if let f = frame {
                HStack(spacing: 14) {
                    statBadge(icon: "arrow.down.to.line", label: "读", value: String(format: "%.1f MB/s", f.diskReadMB), color: TermFlowPalette.chartBlue)
                    statBadge(icon: "arrow.up.from.line", label: "写", value: String(format: "%.1f MB/s", f.diskWriteMB), color: TermFlowPalette.chartRed)
                    statBadge(icon: "metronome", label: "IOPS", value: "\(f.diskIOPS)", color: TermFlowPalette.chartGreen)
                }
                MetricChart(values: history.map(\.diskWriteMB), color: TermFlowPalette.chartRed)
                    .frame(height: 30)
                Text("设备 /dev/\(f.diskDevice) · 容量占用见“磁盘”页")
                    .font(.system(size: 9))
                    .foregroundStyle(TermFlowPalette.textTertiary)
            }
        }
    }

    // MARK: 网络（§5.8：实时速率与累计分开）

    private var networkCard: some View {
        MonitorCard(title: "网络") {
            if let f = frame {
                HStack(spacing: 14) {
                    statBadge(icon: "arrowshape.down.fill", label: "RX", value: rateKB(f.netRxKB), color: TermFlowPalette.chartBlue)
                    statBadge(icon: "arrowshape.up.fill", label: "TX", value: rateKB(f.netTxKB), color: TermFlowPalette.chartRed)
                    Text(f.netInterface)
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                }
                DualMetricChart(
                    primary: history.map(\.netRxKB),
                    secondary: history.map(\.netTxKB),
                    primaryColor: TermFlowPalette.chartBlue,
                    secondaryColor: TermFlowPalette.chartRed
                )
                .frame(height: 30)
                Text("累计 ↓ \(countGB(f.netRxPackets * 1500)) · ↑ \(countGB(f.netTxPackets * 1500))（包 \(countK(f.netRxPackets))/\(countK(f.netTxPackets))）")
                    .font(.system(size: 9))
                    .foregroundStyle(TermFlowPalette.textTertiary)
            }
        }
    }

    // MARK: 小组件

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

    private func fmt(_ gb: Double) -> String {
        gb >= 1024 ? String(format: "%.1fTB", gb / 1024) : String(format: "%.1fG", gb)
    }

    private func rateKB(_ kb: Double) -> String {
        kb >= 1024 ? String(format: "%.1fMB/s", kb / 1024) : String(format: "%.0fKB/s", kb)
    }

    private func countGB(_ bytes: Int) -> String {
        let gb = Double(bytes) / 1_073_741_824
        return gb >= 1 ? String(format: "%.1fGB", gb) : String(format: "%.0fMB", gb * 1024)
    }

    private func countK(_ n: Int) -> String {
        n >= 1000 ? String(format: "%.1fk", Double(n) / 1000) : "\(n)"
    }
}

// MARK: - 卡片容器

struct MonitorCard<Content: View>: View {
    let title: String
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(TermFlowPalette.textSecondary)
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
    let used: Double
    let total: Double
    let detail: String
    var barColor: Color = TermFlowPalette.chartGreen

    private var fraction: Double { total > 0 ? min(used / total, 1) : 0 }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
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
