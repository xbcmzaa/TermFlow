import SwiftUI

// MARK: - 自定义监控面板（TF-OPS-WORKBENCH-02 §6.2 / §6.4）
//
// 数据来源：用户创建的面板持久化在 `ops_monitor_panel` + `ops_monitor_panel_host`，
// 采集复用 MonitorManager 的独立 SSH 连接（与终端共享同一 Provider，天然去重）。
// 生命周期：右栏可见且选中面板时引用主机；退出可见/切换面板/关闭面板时按引用计数释放，
// 仍被终端或其他面板使用的主机不会停止采集。

enum MonitorPanelSurface: String, CaseIterable, Identifiable {
    case live = "当前会话"
    case panels = "监控面板"

    var id: String { rawValue }

    var icon: String {
        switch self {
        case .live: return "waveform.path.ecg"
        case .panels: return "square.grid.2x2"
        }
    }
}

struct MonitorPanelWorkspaceView: View {
    @ObservedObject var appState: AppState
    @ObservedObject var monitor: MonitorManager
    /// 右栏内容是否真实可见（收起时释放面板占用）
    var isVisible: Bool

    @State private var panels: [OpsMonitorPanel] = []
    @State private var selectedPanelID: UUID?
    @State private var hostIDs: [UUID] = []
    @State private var pinned: Set<UUID> = []
    @State private var editorTarget: PanelEditorTarget?
    @State private var pendingDelete: OpsMonitorPanel?
    @State private var errorText: String?
    @State private var expandedHostID: UUID?
    @State private var panelOrder: [UUID] = PanelOrderStore.load()

    private var sessions: [SessionConfig] { appState.store.sessions }

    private var orderedPanels: [OpsMonitorPanel] {
        let rank = Dictionary(uniqueKeysWithValues: panelOrder.enumerated().map { ($1, $0) })
        return panels.sorted {
            let lhs = rank[$0.id] ?? Int.max
            let rhs = rank[$1.id] ?? Int.max
            return lhs == rhs ? $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending : lhs < rhs
        }
    }

    private var selectedPanel: OpsMonitorPanel? {
        guard let selectedPanelID else { return nil }
        return panels.first { $0.id == selectedPanelID }
    }

    private func config(for id: UUID) -> SessionConfig? {
        sessions.first { $0.id == id }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            if panels.isEmpty {
                emptyState
            } else if let panel = selectedPanel {
                panelBody(panel)
            } else {
                emptyState
            }
        }
        .onAppear {
            reload()
            syncPins()
        }
        .onDisappear {
            releaseAll()
        }
        .onChange(of: isVisible) { _, _ in syncPins() }
        .onChange(of: selectedPanelID) { _, _ in
            loadHosts()
            expandedHostID = nil
            syncPins()
        }
        .onChange(of: hostIDs) { _, _ in syncPins() }
        .sheet(item: $editorTarget) { target in
            MonitorPanelEditorView(
                appState: appState,
                panel: target.panel,
                hostIDs: target.hostIDs,
                onSave: { panel, hosts in
                    save(panel: panel, hosts: hosts)
                },
                onCancel: { editorTarget = nil }
            )
        }
        .confirmationDialog(
            "删除监控面板「\(pendingDelete?.name ?? "")」？",
            isPresented: Binding(get: { pendingDelete != nil },
                                 set: { if !$0 { pendingDelete = nil } }),
            titleVisibility: .visible
        ) {
            Button("删除面板", role: .destructive) {
                if let panel = pendingDelete { delete(panel) }
                pendingDelete = nil
            }
            Button("取消", role: .cancel) { pendingDelete = nil }
        } message: {
            Text("只删除面板配置与主机关联，不会停止仍被终端或其他面板使用的采集连接。")
        }
        .alert("监控面板", isPresented: Binding(
            get: { errorText != nil },
            set: { if !$0 { errorText = nil } }
        )) {
            Button("知道了", role: .cancel) { errorText = nil }
        } message: {
            Text(errorText ?? "")
        }
    }

    // MARK: - 头部

    private var header: some View {
        HStack(spacing: 6) {
            Menu {
                ForEach(orderedPanels) { panel in
                    Button {
                        selectedPanelID = panel.id
                    } label: {
                        if panel.id == selectedPanelID {
                            Label(panel.name.isEmpty ? "未命名面板" : panel.name, systemImage: "checkmark")
                        } else {
                            Text(panel.name.isEmpty ? "未命名面板" : panel.name)
                        }
                    }
                }
                if orderedPanels.count > 1 {
                    Divider()
                    if let panel = selectedPanel {
                        Button("上移当前面板") { movePanel(panel, offset: -1) }
                        Button("下移当前面板") { movePanel(panel, offset: 1) }
                    }
                }
            } label: {
                TermFlowMenuLabel(title: selectedPanel.map { $0.name.isEmpty ? "未命名面板" : $0.name }
                                  ?? "选择面板",
                                  maxWidth: 132)
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .clickableCursor()
            .help(selectedPanel.map { $0.name.isEmpty ? "未命名面板" : $0.name } ?? "选择面板")

            Spacer(minLength: 2)

            TermFlowIconButton(systemImage: "plus", help: "新建监控面板") {
                editorTarget = PanelEditorTarget(panel: nil, hostIDs: [])
            }
            TermFlowIconButton(systemImage: "slider.horizontal.3", help: "编辑当前面板") {
                guard let panel = selectedPanel else { return }
                editorTarget = PanelEditorTarget(panel: panel, hostIDs: hostIDs)
            }
            .disabled(selectedPanel == nil)
            TermFlowIconButton(systemImage: "trash", help: "删除当前面板") {
                pendingDelete = selectedPanel
            }
            .disabled(selectedPanel == nil)
        }
        .padding(.horizontal, 10)
        .frame(height: 44)
        .overlay(alignment: .bottom) {
            Rectangle().fill(TermFlowPalette.divider).frame(height: 1)
        }
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: "square.grid.2x2")
                .font(.system(size: 26, weight: .light))
                .foregroundStyle(TermFlowPalette.textTertiary)
            Text("还没有监控面板")
                .font(.system(size: 12))
                .foregroundStyle(TermFlowPalette.textSecondary)
            Text("把多台 SSH 主机放进同一个面板，逐台显示真实采集数据。")
                .font(.system(size: 10))
                .foregroundStyle(TermFlowPalette.textTertiary)
                .multilineTextAlignment(.center)
            Button("新建面板") {
                editorTarget = PanelEditorTarget(panel: nil, hostIDs: [])
            }
            .buttonStyle(TermFlowPageButtonStyle(kind: .primary))
            .clickableCursor()
        }
        .padding(.horizontal, 18)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - 面板内容

    private func panelBody(_ panel: OpsMonitorPanel) -> some View {
        let metrics = MonitorMetric.resolve(panel.metrics)
        let configs = hostIDs.compactMap(config(for:))
        return VStack(spacing: 0) {
            panelSummary(panel, metrics: metrics, configs: configs)
            if configs.isEmpty {
                VStack(spacing: 8) {
                    Text("面板还没有关联主机")
                        .font(.system(size: 11))
                        .foregroundStyle(TermFlowPalette.textSecondary)
                    Text("编辑面板并勾选需要监控的 SSH 主机。")
                        .font(.system(size: 10))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                    Button("关联主机") {
                        editorTarget = PanelEditorTarget(panel: panel, hostIDs: hostIDs)
                    }
                    .buttonStyle(TermFlowPageButtonStyle(kind: .standard))
                    .clickableCursor()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    VStack(spacing: 8) {
                        ForEach(configs) { config in
                            hostCard(config: config, panel: panel, metrics: metrics)
                        }
                    }
                    .padding(10)
                }
            }
        }
    }

    private func panelSummary(_ panel: OpsMonitorPanel,
                              metrics: [MonitorMetric],
                              configs: [SessionConfig]) -> some View {
        let polling = configs.filter { monitor.entry(for: $0.id)?.session.lastUpdated != nil }.count
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(panel.layout.label)
                    .font(.system(size: 9, weight: .medium))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(TermFlowPalette.accent.opacity(0.12)))
                    .foregroundStyle(TermFlowPalette.accent)
                Text("\(configs.count) 台主机 · \(polling) 台有数据")
                    .font(.system(size: 9))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                Spacer()
                Text("\(Int(panel.refreshInterval))s")
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundStyle(TermFlowPalette.textTertiary)
            }
            Text("数据源：\(MonitorMetric.dataSourceDescription)")
                .font(.system(size: 8))
                .foregroundStyle(TermFlowPalette.textTertiary)
                .lineLimit(1)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }

    @ViewBuilder
    private func hostCard(config: SessionConfig,
                          panel: OpsMonitorPanel,
                          metrics: [MonitorMetric]) -> some View {
        if let entry = monitor.entry(for: config.id) {
            PanelHostCard(entry: entry,
                          config: config,
                          layout: panel.layout,
                          metrics: metrics,
                          expanded: expandedHostID == config.id,
                          onToggleExpand: {
                              expandedHostID = expandedHostID == config.id ? nil : config.id
                          })
        } else {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Circle().fill(TermFlowPalette.statusWarn).frame(width: 6, height: 6)
                    Text(config.name.isEmpty ? config.host : config.name)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(TermFlowPalette.textPrimary)
                    Spacer()
                    Text("等待采集连接")
                        .font(.system(size: 9))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                }
                Text("\(config.username)@\(config.host):\(String(config.port))")
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundStyle(TermFlowPalette.textSecondary)
            }
            .padding(10)
            .background(TermFlowPalette.cardBackground)
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(TermFlowPalette.divider))
        }
    }

    // MARK: - 数据

    private func reload() {
        do {
            panels = try appState.workbenchRepository.monitorPanels()
            if selectedPanelID == nil || !panels.contains(where: { $0.id == selectedPanelID }) {
                selectedPanelID = orderedPanels.first?.id
            }
            loadHosts()
        } catch {
            errorText = "加载监控面板失败：\(error.localizedDescription)"
        }
    }

    private func loadHosts() {
        guard let selectedPanelID else {
            hostIDs = []
            return
        }
        hostIDs = ((try? appState.workbenchRepository.panelHosts(panelID: selectedPanelID)) ?? [])
            .sorted { $0.sortOrder < $1.sortOrder }
            .map(\.sessionID)
    }

    private func save(panel: OpsMonitorPanel, hosts: [UUID]) {
        do {
            var value = panel
            value.updatedAt = Date()
            try appState.workbenchRepository.upsert(value)
            try appState.workbenchRepository.setPanelHosts(panelID: value.id, sessionIDs: hosts)
            editorTarget = nil
            reload()
            selectedPanelID = value.id
            loadHosts()
            rememberOrderIfNeeded(value.id)
            syncPins()
        } catch {
            errorText = "保存监控面板失败：\(error.localizedDescription)"
        }
    }

    private func delete(_ panel: OpsMonitorPanel) {
        do {
            try appState.workbenchRepository.deleteMonitorPanel(id: panel.id)
            panelOrder.removeAll { $0 == panel.id }
            PanelOrderStore.save(panelOrder)
            if selectedPanelID == panel.id { selectedPanelID = nil }
            reload()
            syncPins()
        } catch {
            errorText = "删除监控面板失败：\(error.localizedDescription)"
        }
    }

    private func movePanel(_ panel: OpsMonitorPanel, offset: Int) {
        var order = orderedPanels.map(\.id)
        guard let index = order.firstIndex(of: panel.id) else { return }
        let target = index + offset
        guard order.indices.contains(target) else { return }
        order.swapAt(index, target)
        panelOrder = order
        PanelOrderStore.save(order)
    }

    private func rememberOrderIfNeeded(_ id: UUID) {
        guard !panelOrder.contains(id) else { return }
        panelOrder.append(id)
        PanelOrderStore.save(panelOrder)
    }

    // MARK: - 引用生命周期

    private func syncPins() {
        let desired: Set<UUID> = (isVisible && selectedPanel != nil)
            ? Set(hostIDs.filter { config(for: $0) != nil })
            : []

        for id in pinned.subtracting(desired) {
            monitor.unpinHost(configID: id)
            pinned.remove(id)
        }
        for id in desired.subtracting(pinned) {
            guard let config = config(for: id) else { continue }
            pinned.insert(id)
            Task { @MainActor in
                // 任务调度期间面板可能已关闭：不要再建立采集
                guard pinned.contains(id) else { return }
                await monitor.pinHost(config: config)
                // 等待凭据解析期间被释放：立即归还引用
                guard pinned.contains(id) else {
                    monitor.unpinHost(configID: id)
                    return
                }
                applyPanelInterval()
            }
        }
        applyPanelInterval()
    }

    private func applyPanelInterval() {
        guard let panel = selectedPanel else { return }
        for id in pinned {
            monitor.applyPanelInterval(panel.refreshInterval, configID: id)
        }
    }

    private func releaseAll() {
        for id in pinned {
            monitor.unpinHost(configID: id)
        }
        pinned.removeAll()
    }
}

// MARK: - 单主机卡片

private struct PanelHostCard: View {
    @ObservedObject var entry: MonitorEntry
    let config: SessionConfig
    let layout: OpsMonitorPanelLayout
    let metrics: [MonitorMetric]
    let expanded: Bool
    let onToggleExpand: () -> Void

    private var live: MonitorSession { entry.session }

    private var statusText: String {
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

    private var statusColor: Color {
        if entry.isUserPaused { return TermFlowPalette.textTertiary }
        if entry.stale != nil { return TermFlowPalette.statusWarn }
        switch live.phase {
        case .connected: return TermFlowPalette.statusOK
        case .connecting: return TermFlowPalette.statusWarn
        case .failed: return TermFlowPalette.statusError
        case .closed, .idle: return TermFlowPalette.textTertiary
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            headerRow
            if layout == .chart {
                MetricChart(values: live.cpuHistory, color: TermFlowPalette.chartBlue)
                    .frame(height: 42)
            }
            metricRow
            if expanded {
                expandedDetail
            }
        }
        .padding(10)
        .background(TermFlowPalette.cardBackground)
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(TermFlowPalette.divider))
        .contentShape(Rectangle())
        .onTapGesture(perform: onToggleExpand)
    }

    private var headerRow: some View {
        HStack(spacing: 6) {
            Circle().fill(statusColor).frame(width: 6, height: 6)
            VStack(alignment: .leading, spacing: 1) {
                Text(config.name.isEmpty ? config.host : config.name)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(TermFlowPalette.textPrimary)
                    .lineLimit(1)
                Text("\(config.username)@\(config.host):\(String(config.port))")
                    .font(.system(size: 8.5, design: .monospaced))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            VStack(alignment: .trailing, spacing: 1) {
                Text(statusText)
                    .font(.system(size: 9))
                    .foregroundStyle(statusColor)
                Text(updatedText)
                    .font(.system(size: 8, design: .monospaced))
                    .foregroundStyle(TermFlowPalette.textTertiary)
            }
            Image(systemName: expanded ? "chevron.up" : "chevron.down")
                .font(.system(size: 8, weight: .semibold))
                .foregroundStyle(TermFlowPalette.textTertiary)
        }
    }

    private var updatedText: String {
        guard let date = live.lastUpdated else { return "无数据" }
        return date.formatted(date: .omitted, time: .standard)
    }

    private var metricRow: some View {
        let items = metrics.prefix(layout == .compare ? metrics.count : 3)
        return HStack(spacing: 6) {
            ForEach(Array(items)) { metric in
                metricChip(metric)
            }
            Spacer(minLength: 0)
        }
    }

    private func metricChip(_ metric: MonitorMetric) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(metric.label)
                .font(.system(size: 8))
                .foregroundStyle(TermFlowPalette.textTertiary)
            Text(metric.displayText(live.metrics))
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .foregroundStyle(metricColor(metric))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(TermFlowPalette.panelSubBackground.opacity(0.5))
        .clipShape(RoundedRectangle(cornerRadius: 5))
    }

    private func metricColor(_ metric: MonitorMetric) -> Color {
        guard let fraction = metric.fraction(live.metrics) else {
            return TermFlowPalette.textPrimary
        }
        if fraction >= 0.85 { return TermFlowPalette.statusError }
        if fraction >= 0.7 { return TermFlowPalette.statusWarn }
        return TermFlowPalette.textPrimary
    }

    private var expandedDetail: some View {
        VStack(alignment: .leading, spacing: 5) {
            Divider().overlay(TermFlowPalette.divider)
            ForEach(metrics) { metric in
                HStack(spacing: 6) {
                    Image(systemName: metric.symbol)
                        .font(.system(size: 9))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                        .frame(width: 12)
                    Text(metric.label)
                        .font(.system(size: 9))
                        .foregroundStyle(TermFlowPalette.textSecondary)
                    Spacer()
                    Text(metric.displayText(live.metrics))
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundStyle(TermFlowPalette.textPrimary)
                }
            }
            if let stale = entry.stale {
                Text("断开于 \(stale.since.formatted(date: .omitted, time: .standard))，数据非实时")
                    .font(.system(size: 8))
                    .foregroundStyle(TermFlowPalette.statusWarn)
            }
        }
    }
}

// MARK: - 面板编辑

private struct PanelEditorTarget: Identifiable {
    let id = UUID()
    let panel: OpsMonitorPanel?
    let hostIDs: [UUID]
}

private struct MonitorPanelEditorView: View {
    @ObservedObject var appState: AppState
    let panel: OpsMonitorPanel?
    let onSave: (OpsMonitorPanel, [UUID]) -> Void
    let onCancel: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var layout: OpsMonitorPanelLayout
    @State private var interval: TimeInterval
    @State private var selectedMetrics: Set<MonitorMetric>
    @State private var selectedHosts: [UUID]
    @State private var validationMessage: String?

    init(appState: AppState,
         panel: OpsMonitorPanel?,
         hostIDs: [UUID],
         onSave: @escaping (OpsMonitorPanel, [UUID]) -> Void,
         onCancel: @escaping () -> Void) {
        self.appState = appState
        self.panel = panel
        self.onSave = onSave
        self.onCancel = onCancel
        _name = State(initialValue: panel?.name ?? "")
        _layout = State(initialValue: panel?.layout ?? .list)
        _interval = State(initialValue: panel?.refreshInterval ?? 5)
        let metrics = MonitorMetric.resolve(panel?.metrics ?? [])
        _selectedMetrics = State(initialValue: Set(metrics))
        _selectedHosts = State(initialValue: hostIDs)
    }

    private var sshSessions: [SessionConfig] {
        appState.store.sessions.filter { $0.proto == .ssh }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: panel == nil ? "plus.square.on.square" : "slider.horizontal.3")
                    .font(.system(size: 15))
                    .foregroundStyle(TermFlowPalette.accent)
                Text(panel == nil ? "新建监控面板" : "编辑监控面板")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(TermFlowPalette.textPrimary)
                Spacer()
                TermFlowIconButton(systemImage: "xmark", help: "关闭") {
                    onCancel()
                    dismiss()
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 16)
            .padding(.bottom, 12)

            Rectangle().fill(TermFlowPalette.divider).frame(height: 1)

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    field("面板名称") {
                        TextField("例如：生产集群", text: $name)
                            .textFieldStyle(.roundedBorder)
                    }

                    field("布局") {
                        Picker("", selection: $layout) {
                            ForEach(OpsMonitorPanelLayout.allCases, id: \.self) { item in
                                Text(item.label).tag(item)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                    }

                    field("刷新周期") {
                        Picker("", selection: $interval) {
                            Text("2 秒").tag(TimeInterval(2))
                            Text("5 秒").tag(TimeInterval(5))
                            Text("10 秒").tag(TimeInterval(10))
                            Text("30 秒").tag(TimeInterval(30))
                            Text("60 秒").tag(TimeInterval(60))
                        }
                        .pickerStyle(.menu)
                        .labelsHidden()
                        .frame(width: 120)
                    }

                    field("指标") {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 88), spacing: 6)],
                                  alignment: .leading, spacing: 6) {
                            ForEach(MonitorMetric.allCases) { metric in
                                metricToggle(metric)
                            }
                        }
                    }

                    field("关联主机（按勾选顺序展示，可上移/下移）") {
                        if sshSessions.isEmpty {
                            Text("还没有 SSH 会话配置。")
                                .font(.system(size: 10))
                                .foregroundStyle(TermFlowPalette.textTertiary)
                        } else {
                            VStack(spacing: 4) {
                                ForEach(sshSessions) { config in
                                    hostRow(config)
                                }
                                if selectedHosts.count > 1 {
                                    HStack {
                                        Spacer()
                                        Text("展示顺序：")
                                            .font(.system(size: 9))
                                            .foregroundStyle(TermFlowPalette.textTertiary)
                                        ForEach(Array(selectedHosts.enumerated()), id: \.element) { index, id in
                                            Text("\(index + 1)")
                                                .font(.system(size: 9, design: .monospaced))
                                                .foregroundStyle(TermFlowPalette.textSecondary)
                                        }
                                    }
                                }
                            }
                        }
                    }

                    if let validationMessage {
                        Text(validationMessage)
                            .font(.system(size: 10))
                            .foregroundStyle(TermFlowPalette.statusError)
                    }
                }
                .padding(20)
            }

            Rectangle().fill(TermFlowPalette.divider).frame(height: 1)

            HStack(spacing: 10) {
                Spacer()
                Button("取消") {
                    onCancel()
                    dismiss()
                }
                .buttonStyle(TermFlowPageButtonStyle(kind: .standard))
                .clickableCursor()
                Button("保存") { save() }
                    .buttonStyle(TermFlowPageButtonStyle(kind: .primary))
                    .clickableCursor()
                    .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 13)
        }
        .frame(width: 560, height: 560)
        .background(TermFlowPalette.windowBackground)
    }

    private func metricToggle(_ metric: MonitorMetric) -> some View {
        let isOn = selectedMetrics.contains(metric)
        return Button {
            if isOn { selectedMetrics.remove(metric) } else { selectedMetrics.insert(metric) }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: isOn ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 9))
                Text(metric.label)
                    .font(.system(size: 10))
            }
            .foregroundStyle(isOn ? TermFlowPalette.accent : TermFlowPalette.textSecondary)
            .padding(.horizontal, 7)
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(isOn ? TermFlowPalette.accent.opacity(0.10)
                               : TermFlowPalette.panelSubBackground.opacity(0.5))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .clickableCursor()
    }

    private func hostRow(_ config: SessionConfig) -> some View {
        let index = selectedHosts.firstIndex(of: config.id)
        let isOn = index != nil
        return HStack(spacing: 6) {
            Button {
                if let index {
                    selectedHosts.remove(at: index)
                } else {
                    selectedHosts.append(config.id)
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: isOn ? "checkmark.square.fill" : "square")
                        .font(.system(size: 10))
                        .foregroundStyle(isOn ? TermFlowPalette.accent : TermFlowPalette.textTertiary)
                    Text(config.name.isEmpty ? config.host : config.name)
                        .font(.system(size: 11))
                        .foregroundStyle(TermFlowPalette.textPrimary)
                        .lineLimit(1)
                    Text("\(config.username)@\(config.host)")
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .clickableCursor()

            if let index {
                Text("\(index + 1)")
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                    .frame(width: 16)
                Button {
                    guard index > 0 else { return }
                    selectedHosts.swapAt(index, index - 1)
                } label: {
                    Image(systemName: "chevron.up")
                        .font(.system(size: 8, weight: .semibold))
                }
                .buttonStyle(.plain)
                .disabled(index == 0)
                Button {
                    guard index < selectedHosts.count - 1 else { return }
                    selectedHosts.swapAt(index, index + 1)
                } label: {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8, weight: .semibold))
                }
                .buttonStyle(.plain)
                .disabled(index >= selectedHosts.count - 1)
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        .background(
            RoundedRectangle(cornerRadius: 5)
                .fill(isOn ? TermFlowPalette.panelSubBackground.opacity(0.6) : Color.clear)
        )
    }

    private func field<Content: View>(_ label: String,
                                      @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(TermFlowPalette.textSecondary)
            content()
        }
    }

    private func save() {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            validationMessage = "请填写面板名称"
            return
        }
        guard !selectedMetrics.isEmpty else {
            validationMessage = "至少选择一个指标"
            return
        }
        var value = panel ?? OpsMonitorPanel()
        value.name = trimmed
        value.layout = layout
        value.refreshInterval = interval
        value.metrics = MonitorMetric.allCases.filter { selectedMetrics.contains($0) }.map(\.rawValue)
        value.updatedAt = Date()
        onSave(value, selectedHosts)
        dismiss()
    }
}

// MARK: - 面板顺序（UserDefaults；避免为排序单独提升 Schema）

private enum PanelOrderStore {
    private static let key = "termflow.monitor.panel.order.v1"

    static func load() -> [UUID] {
        (UserDefaults.standard.stringArray(forKey: key) ?? []).compactMap(UUID.init(uuidString:))
    }

    static func save(_ ids: [UUID]) {
        UserDefaults.standard.set(ids.map(\.uuidString), forKey: key)
    }
}
