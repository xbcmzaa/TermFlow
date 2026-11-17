import SwiftUI

// MARK: - 运维中心（Phase 8 UI）
//
// 入口：右侧功能导航「运维」。信息密度遵循现有 TermFlow 设计系统，
// 全部使用全局控件（TermFlowPrimaryButton / SecondaryButton / IconButton /
// SegmentedPicker / SearchField / TextField / MenuLabel / StateCard）。

enum OpsCenterTab: String, CaseIterable, Identifiable {
    case overview
    case alerts
    case automation
    case deployment
    case knowledge
    case multiServer

    var id: String { rawValue }

    var title: String {
        switch self {
        case .overview: return "总览"
        case .alerts: return "告警"
        case .automation: return "自动化"
        case .deployment: return "部署"
        case .knowledge: return "报告"
        case .multiServer: return "多机"
        }
    }

    var icon: String {
        switch self {
        case .overview: return "gauge.with.dots.needle.50percent"
        case .alerts: return "bell.badge"
        case .automation: return "clock.arrow.circlepath"
        case .deployment: return "shippingbox"
        case .knowledge: return "books.vertical"
        case .multiServer: return "server.rack"
        }
    }
}

struct OpsCenterView: View {
    @ObservedObject var store: OpsCenterStore
    @ObservedObject var appState: AppState

    @State private var tab: OpsCenterTab = .overview

    var body: some View {
        VStack(spacing: 0) {
            header
            // v0.28.95：页签自适应面板宽度——宽面板保留图标+文字，
            // 窄面板（<420pt）自动切图标模式（文字进 tooltip），不再固定 468pt 撑宽面板
            GeometryReader { geo in
                let compact = geo.size.width < 420
                TermFlowSegmentedPicker(
                    items: OpsCenterTab.allCases,
                    selection: $tab,
                    title: { $0.title },
                    icon: { $0.icon },
                    compact: compact,
                    // v0.28.136：运维页签使用 Liquid Glass 轨道 + 拖动玻璃透镜
                    glass: true
                )
                // v0.28.97：自适应面板宽度——图标/文字随宽度均分铺满
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 8)
                .padding(.bottom, 8)
            }
            .frame(height: 46, alignment: .top)
            Rectangle().fill(TermFlowPalette.divider).frame(height: 1)
            ScrollView {
                Group {
                    switch tab {
                    case .overview:
                        OpsOverviewView(store: store, appState: appState)
                    case .alerts:
                        OpsAlertsView(store: store, appState: appState)
                    case .automation:
                        OpsAutomationView(store: store, appState: appState)
                    case .deployment:
                        OpsDeploymentView(store: store, appState: appState)
                    case .knowledge:
                        OpsReportKnowledgeView(store: store, appState: appState)
                    case .multiServer:
                        OpsMultiServerView(store: store, appState: appState)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 10)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(TermFlowPalette.panelBackground)
        .onAppear { store.multiServer.refreshConfigs() }
    }

    private var header: some View {
        HStack(spacing: 6) {
            Image(systemName: "wrench.and.screwdriver")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(TermFlowPalette.accent)
            Text("运维中心")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(TermFlowPalette.textPrimary)
            if store.activeAlertCount > 0 {
                Text("\(store.activeAlertCount)")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 5)
                    .frame(minWidth: 15, minHeight: 15)
                    .background(Capsule().fill(TermFlowPalette.statusError))
            }
            Spacer(minLength: 0)
            if let warning = store.history.storageWarning {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(TermFlowPalette.statusWarn)
                    .help(warning)
            }
            TermFlowIconButton(systemImage: "arrow.clockwise", size: .compact,
                               help: "刷新运维数据") {
                store.history.refreshStats()
                store.reports.reload()
                store.multiServer.refreshConfigs()
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 38)
    }
}

// MARK: - 总览

private struct OpsOverviewView: View {
    @ObservedObject var store: OpsCenterStore
    @ObservedObject var appState: AppState

    @State private var selectedConfigID: UUID?
    @State private var report: OpsHealthReport?
    @State private var latestSample: OpsMetricSample?
    @State private var generating = false
    @State private var errorText: String?

    private var sshSessions: [SessionConfig] {
        appState.store.sessions.filter { $0.proto == .ssh }
    }

    private var selectedSession: SessionConfig? {
        guard let selectedConfigID else { return nil }
        return sshSessions.first { $0.id == selectedConfigID }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if sshSessions.isEmpty {
                TermFlowStateCard(icon: "server.rack",
                                  title: "没有可用的 SSH 服务器",
                                  detail: "运维分析基于 SSH 只读采集。请先在连接页添加并连接 SSH 服务器。")
            } else {
                HStack(spacing: 6) {
                    Menu {
                        ForEach(sshSessions) { config in
                            Button(config.displayName) { selectedConfigID = config.id }
                        }
                    } label: {
                        TermFlowMenuLabel(title: selectedSession?.displayName ?? "选择服务器")
                    }
                    .menuStyle(.button)
                    .menuIndicator(.hidden)
                    .buttonStyle(.plain)
                    .frame(maxWidth: .infinity)
                }

                // 窄面板下按钮单独占一行，避免服务器名 + 两个按钮挤在同一行被裁切
                HStack(spacing: 6) {
                    TermFlowSecondaryButton("分析", systemImage: "sparkles") {
                        Task { await analyze(persist: false) }
                    }
                    TermFlowPrimaryButton("生成报告", systemImage: "doc.text",
                                          isLoading: generating) {
                        Task { await analyze(persist: true) }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .trailing)

                if let sample = latestSample {
                    metricGrid(sample)
                }

                if let report {
                    scoreCard(report)
                    findingsSection(report)
                    aiSection(report)
                    factsSection(report)
                } else if generating {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("正在分析服务器状态…")
                            .font(.system(size: 11))
                            .foregroundStyle(TermFlowPalette.textSecondary)
                    }
                } else {
                    TermFlowStateCard(icon: "waveform.path.ecg",
                                      title: "尚未分析",
                                      detail: "选择服务器后点击「分析」。需要该服务器至少有一轮真实监控采集。")
                }

                if let errorText {
                    Text(errorText)
                        .font(.system(size: 10))
                        .foregroundStyle(TermFlowPalette.statusError)
                }

                recentAlerts
                OpsDataLifecycleCard(store: store)
            }
        }
        .task(id: selectedConfigID) {
            report = nil
            if selectedConfigID == nil, let first = sshSessions.first { selectedConfigID = first.id }
            guard let selectedConfigID else { return }
            await analyze(persist: false, configID: selectedConfigID)
        }
        .onChange(of: sshSessions.map(\.id)) { _, ids in
            if let selectedConfigID, ids.contains(selectedConfigID) { return }
            selectedConfigID = ids.first
        }
    }

    private func analyze(persist: Bool) async {
        guard let configID = selectedConfigID,
              let session = selectedSession else { return }
        await analyze(persist: persist, configID: configID, name: session.displayName)
    }

    private func analyze(persist: Bool, configID: UUID) async {
        let name = sshSessions.first { $0.id == configID }?.displayName ?? "服务器"
        await analyze(persist: persist, configID: configID, name: name)
    }

    private func analyze(persist: Bool, configID: UUID, name: String) async {
        generating = true
        errorText = nil
        latestSample = store.currentSample(configID: configID)
        let result = await store.health.generate(configID: configID, targetName: name,
                                                 persist: persist)
        report = result
        generating = false
    }

    private func metricGrid(_ sample: OpsMetricSample) -> some View {
        let items: [(String, String)] = [
            ("CPU", sample.cpuPercent.map { String(format: "%.1f%%", $0) } ?? "—"),
            ("内存", sample.memPercent.map { String(format: "%.1f%%", $0) } ?? "—"),
            ("磁盘最高", sample.maxDiskPercent.map { String(format: "%.1f%%", $0) } ?? "—"),
            ("负载", sample.load1.map { String(format: "%.2f", $0) } ?? "—")
        ]
        return LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 6) {
            ForEach(items, id: \.0) { item in
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.0)
                        .font(.system(size: 9))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                    Text(item.1)
                        .font(.system(size: 15, weight: .semibold, design: .rounded))
                        .foregroundStyle(TermFlowPalette.textPrimary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 8)
                .padding(.vertical, 7)
                .background(RoundedRectangle(cornerRadius: 7).fill(TermFlowPalette.cardBackground))
                .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(TermFlowPalette.divider))
            }
        }
    }

    private func scoreCard(_ report: OpsHealthReport) -> some View {
        HStack(alignment: .top, spacing: 10) {
            ZStack {
                Circle()
                    .stroke(TermFlowPalette.divider, lineWidth: 4)
                Circle()
                    .trim(from: 0, to: CGFloat(min(1, Double(report.score) / 100)))
                    .stroke(report.grade.tint, style: StrokeStyle(lineWidth: 4, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                Text("\(report.score)")
                    .font(.system(size: 15, weight: .bold, design: .rounded))
                    .foregroundStyle(TermFlowPalette.textPrimary)
            }
            .frame(width: 46, height: 46)

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 5) {
                    Text(report.grade.label)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(report.grade.tint)
                    Text(report.targetName)
                        .font(.system(size: 11))
                        .foregroundStyle(TermFlowPalette.textSecondary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    freshnessBadge(report)
                }
                // 评分卡只保留结论：具体数值统一由上方指标格展示，避免同一组数字出现两次
                Text(verdictText(report))
                    .font(.system(size: 10.5))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 4) {
                    Image(systemName: "clock")
                        .font(.system(size: 8.5))
                    Text(report.freshnessNote)
                }
                .font(.system(size: 9))
                .foregroundStyle(report.freshnessNote.contains("已过期")
                                 ? TermFlowPalette.statusWarn : TermFlowPalette.textTertiary)
            }
            Spacer(minLength: 0)
        }
        .padding(9)
        .background(RoundedRectangle(cornerRadius: 8).fill(TermFlowPalette.cardBackground))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(TermFlowPalette.divider))
    }

    /// 结论按实际发现重新计算：模型侧的 summary 不统计过期类发现，
    /// 会出现「未发现明显异常」与下方「监控数据已过期」并存的自相矛盾。
    private func verdictText(_ report: OpsHealthReport) -> String {
        let findings = report.findings
        let critical = findings.filter { $0.severity == .critical }.count
        let warning = findings.filter { $0.severity == .warning }.count
        let info = findings.filter { $0.severity == .info }.count
        if critical > 0 { return "发现 \(critical) 项严重问题，建议优先处理。" }
        if warning > 0 { return "发现 \(warning) 项需要关注的问题。" }
        if info > 0 { return "有 \(info) 项提示，整体健康未受影响。" }
        return "未发现明显异常。"
    }

    @ViewBuilder
    private func freshnessBadge(_ report: OpsHealthReport) -> some View {
        let stale = report.freshnessNote.contains("已过期")
        Text(stale ? "数据已过期" : "数据正常")
            .font(.system(size: 8.5, weight: .medium))
            .foregroundStyle(stale ? TermFlowPalette.statusWarn : TermFlowPalette.statusOK)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Capsule().fill((stale ? TermFlowPalette.statusWarn
                                                  : TermFlowPalette.statusOK).opacity(0.12)))
    }

    private func findingsSection(_ report: OpsHealthReport) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            OpsSectionTitle("发现与建议", detail: "\(report.findings.count) 项")
            if report.findings.isEmpty {
                Text("未发现明显异常。")
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textSecondary)
            } else {
                ForEach(report.findings) { finding in
                    OpsFindingCard(finding: finding)
                }
            }
        }
    }

    private func aiSection(_ report: OpsHealthReport) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 5) {
                Image(systemName: "sparkles")
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.accent)
                Text("AI 解释")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(TermFlowPalette.textPrimary)
                Text("推断")
                    .font(.system(size: 8.5, weight: .medium))
                    .foregroundStyle(TermFlowPalette.accent)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(TermFlowPalette.accent.opacity(0.12)))
                Text("非服务器事实")
                    .font(.system(size: 8.5))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                Spacer(minLength: 0)
            }
            if let narrative = report.aiNarrative, !narrative.isEmpty {
                Text(narrative)
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text("AI Provider 不可用或未配置。以上规则分析仍然完整可用。")
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 7).fill(TermFlowPalette.panelSubBackground))
        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(TermFlowPalette.divider.opacity(0.6)))
    }

    private func factsSection(_ report: OpsHealthReport) -> some View {
        DisclosureGroup {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(factGroups(report.facts)) { group in
                    VStack(alignment: .leading, spacing: 4) {
                        // 同来源、同采集时间的证据只写一次来源行（原先每条数据都重复一遍）
                        HStack(spacing: 4) {
                            Text(group.kindLabel)
                            Text("·")
                            Text(group.source)
                                .lineLimit(1)
                            Text("·")
                            Text(group.timeText)
                            Spacer(minLength: 0)
                        }
                        .font(.system(size: 8.5))
                        .foregroundStyle(TermFlowPalette.textTertiary)

                        VStack(spacing: 3) {
                            ForEach(group.facts) { fact in
                                HStack(alignment: .firstTextBaseline, spacing: 8) {
                                    Text(fact.metric)
                                        .font(.system(size: 10))
                                        .foregroundStyle(TermFlowPalette.textSecondary)
                                        .frame(width: 88, alignment: .leading)
                                    Text(fact.value)
                                        .font(.system(size: 10, design: .monospaced))
                                        .foregroundStyle(TermFlowPalette.textPrimary)
                                    Spacer(minLength: 0)
                                }
                            }
                        }
                        .padding(7)
                        .background(RoundedRectangle(cornerRadius: 6)
                            .fill(TermFlowPalette.panelSubBackground))
                    }
                }
            }
            .padding(.top, 6)
        } label: {
            Text("事实数据（\(report.facts.count)）")
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(TermFlowPalette.textSecondary)
        }
    }

    /// 事实按「证据类型 + 来源 + 采集时间」聚合，保持原始顺序
    private func factGroups(_ facts: [OpsEvidence]) -> [OpsFactGroup] {
        var order: [String] = []
        var buckets: [String: [OpsEvidence]] = [:]
        for fact in facts {
            let time = OpsHealthAnalyzer.timeFormatter.string(from: fact.observedAt)
            let key = "\(fact.kind.label)|\(fact.source)|\(time)"
            if buckets[key] == nil { order.append(key) }
            buckets[key, default: []].append(fact)
        }
        return order.compactMap { key in
            guard let facts = buckets[key], let first = facts.first else { return nil }
            return OpsFactGroup(
                id: key,
                kindLabel: first.kind.label,
                source: first.source,
                timeText: OpsHealthAnalyzer.timeFormatter.string(from: first.observedAt),
                facts: facts
            )
        }
    }

    /// 只展示当前选中服务器的告警，避免上方目标与下方告警不一致
    private var scopedActiveAlerts: [OpsAlertEvent] {
        guard let selectedConfigID else { return store.alerts.activeEvents }
        return store.alerts.activeEvents.filter { $0.configID == selectedConfigID }
    }

    private var recentAlerts: some View {
        let alerts = scopedActiveAlerts
        let otherServers = store.alerts.activeEvents.count - alerts.count
        return VStack(alignment: .leading, spacing: 6) {
            OpsSectionTitle("最近告警",
                            detail: alerts.isEmpty ? "当前服务器无进行中告警"
                                                   : "\(alerts.count) 项进行中")
            if alerts.isEmpty {
                Text(otherServers > 0
                     ? "当前服务器没有进行中的告警；其他服务器还有 \(otherServers) 条，可在「告警」页查看。"
                     : "当前服务器没有进行中的告警。")
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                ForEach(alerts.prefix(4)) { event in
                    HStack(spacing: 6) {
                        Image(systemName: event.severity.icon)
                            .font(.system(size: 9))
                            .foregroundStyle(event.severity.tint)
                        Text(event.title)
                            .font(.system(size: 10))
                            .foregroundStyle(TermFlowPalette.textPrimary)
                            .lineLimit(1)
                        Spacer(minLength: 0)
                        Text(event.state.label)
                            .font(.system(size: 9))
                            .foregroundStyle(TermFlowPalette.textTertiary)
                    }
                }
                if alerts.count > 4 {
                    Text("还有 \(alerts.count - 4) 条，可在「告警」页查看。")
                        .font(.system(size: 9))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                }
            }
        }
    }
}

// MARK: - 发现卡片（发现/建议/证据分层，证据默认收起）

private struct OpsFactGroup: Identifiable {
    let id: String
    let kindLabel: String
    let source: String
    let timeText: String
    let facts: [OpsEvidence]
}

private struct OpsFindingCard: View {
    let finding: OpsHealthFinding
    @State private var showsEvidence = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: finding.severity.icon)
                    .font(.system(size: 10))
                    .foregroundStyle(finding.severity.tint)
                Text(finding.title)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(TermFlowPalette.textPrimary)
                Spacer(minLength: 4)
                Text(finding.severity.label)
                    .font(.system(size: 8.5, weight: .medium))
                    .foregroundStyle(finding.severity.tint)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(finding.severity.tint.opacity(0.12)))
            }

            Text(finding.detail)
                .font(.system(size: 10))
                .foregroundStyle(TermFlowPalette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(alignment: .top, spacing: 6) {
                RoundedRectangle(cornerRadius: 1)
                    .fill(TermFlowPalette.accent.opacity(0.55))
                    .frame(width: 2)
                VStack(alignment: .leading, spacing: 1) {
                    Text("建议")
                        .font(.system(size: 8.5, weight: .medium))
                        .foregroundStyle(TermFlowPalette.accent)
                    Text(finding.suggestion)
                        .font(.system(size: 10))
                        .foregroundStyle(TermFlowPalette.textPrimary.opacity(0.9))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.vertical, 2)

            Button {
                showsEvidence.toggle()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: showsEvidence ? "chevron.down" : "chevron.right")
                        .font(.system(size: 8, weight: .semibold))
                    Text("证据 \(finding.evidence.count) 条 · 置信度 \(Int(finding.confidence * 100))%")
                    if finding.isInference {
                        Text("AI 推断")
                    }
                }
                .font(.system(size: 9))
                .foregroundStyle(TermFlowPalette.textTertiary)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .clickableCursor()

            if showsEvidence {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(finding.evidence) { evidence in
                        VStack(alignment: .leading, spacing: 1) {
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Text(evidence.metric)
                                    .font(.system(size: 9))
                                    .foregroundStyle(TermFlowPalette.textSecondary)
                                Text(evidence.value)
                                    .font(.system(size: 9, design: .monospaced))
                                    .foregroundStyle(TermFlowPalette.textPrimary)
                                Spacer(minLength: 0)
                                Text(OpsHealthAnalyzer.timeFormatter.string(from: evidence.observedAt))
                                    .font(.system(size: 8))
                                    .foregroundStyle(TermFlowPalette.textTertiary)
                            }
                            Text("\(evidence.kind.label) · \(evidence.source)")
                                .font(.system(size: 8))
                                .foregroundStyle(TermFlowPalette.textTertiary)
                                .lineLimit(1)
                        }
                    }
                }
                .padding(7)
                .background(RoundedRectangle(cornerRadius: 6)
                    .fill(TermFlowPalette.panelSubBackground))
            }
        }
        .padding(9)
        .background(RoundedRectangle(cornerRadius: 7).fill(TermFlowPalette.cardBackground))
        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(TermFlowPalette.divider))
    }
}

// MARK: - 告警中心

private enum OpsAlertFilter: String, CaseIterable, Identifiable {
    case active, firing, acknowledged, ignored, recovered

    var id: String { rawValue }
    var label: String {
        switch self {
        case .active: return "进行中"
        case .firing: return "异常"
        case .acknowledged: return "已确认"
        case .ignored: return "已忽略"
        case .recovered: return "已恢复"
        }
    }
}

private struct OpsAlertsView: View {
    @ObservedObject var store: OpsCenterStore
    @ObservedObject var appState: AppState

    @State private var filter: OpsAlertFilter = .active
    @State private var selectedEvent: OpsAlertEvent?
    @State private var showsRules = false

    private var events: [OpsAlertEvent] {
        switch filter {
        case .active: return store.alerts.activeEvents
        case .firing: return store.alerts.recentEvents.filter { $0.state == .firing }
        case .acknowledged: return store.alerts.recentEvents.filter { $0.state == .acknowledged }
        case .ignored: return store.alerts.recentEvents.filter { $0.state == .ignored }
        case .recovered: return store.alerts.recentEvents.filter { $0.state == .recovered || $0.state == .closed }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                TermFlowMenuPicker(items: OpsAlertFilter.allCases, selection: $filter,
                                   title: { $0.label })
                    .frame(width: 110)
                Spacer(minLength: 0)
                TermFlowSecondaryButton("规则", systemImage: "slider.horizontal.3") {
                    showsRules = true
                }
            }

            if events.isEmpty {
                TermFlowStateCard(icon: "checkmark.shield",
                                  title: "没有\(filter.label)告警",
                                  detail: "规则引擎会持续评估真实监控指标；阈值可在「规则」中调整。")
            } else {
                ForEach(events) { event in
                    Button { selectedEvent = event } label: {
                        OpsAlertRow(event: event)
                    }
                    .buttonStyle(.plain)
                    .clickableCursor()
                }
            }
        }
        .sheet(item: $selectedEvent) { event in
            OpsAlertDetailSheet(eventID: event.id, store: store)
        }
        .sheet(isPresented: $showsRules) {
            OpsAlertRulesSheet(store: store)
        }
    }
}

private struct OpsAlertRow: View {
    let event: OpsAlertEvent

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 5) {
                Image(systemName: event.severity.icon)
                    .font(.system(size: 10))
                    .foregroundStyle(event.severity.tint)
                Text(event.title)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(TermFlowPalette.textPrimary)
                    .lineLimit(1)
                Spacer(minLength: 0)
                Text(event.state.label)
                    .font(.system(size: 9))
                    .foregroundStyle(event.state == .firing ? TermFlowPalette.statusError
                                     : TermFlowPalette.textTertiary)
            }
            HStack(spacing: 5) {
                Text(event.configName)
                Text("·")
                Text(event.kind.label)
                Text("·")
                Text(OpsHealthAnalyzer.timeFormatter.string(from: event.lastSeenAt))
            }
            .font(.system(size: 9))
            .foregroundStyle(TermFlowPalette.textTertiary)
            Text(event.detail)
                .font(.system(size: 9))
                .foregroundStyle(TermFlowPalette.textSecondary)
                .lineLimit(2)
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 7).fill(TermFlowPalette.cardBackground))
        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(TermFlowPalette.divider))
    }
}

private struct OpsAlertDetailSheet: View {
    let eventID: UUID
    @ObservedObject var store: OpsCenterStore
    @Environment(\.dismiss) private var dismiss

    private var event: OpsAlertEvent? { store.alerts.event(id: eventID) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Text("告警详情")
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                TermFlowIconButton(systemImage: "xmark", size: .compact, help: "关闭") { dismiss() }
            }
            .padding(12)
            Rectangle().fill(TermFlowPalette.divider).frame(height: 1)

            if let event {
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 6) {
                            Image(systemName: event.severity.icon)
                                .foregroundStyle(event.severity.tint)
                            Text(event.title)
                                .font(.system(size: 13, weight: .semibold))
                            Spacer()
                            Text(event.state.label)
                                .font(.system(size: 10))
                                .foregroundStyle(TermFlowPalette.textSecondary)
                        }
                        Text(event.detail)
                            .font(.system(size: 11))
                            .foregroundStyle(TermFlowPalette.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)

                        OpsKeyValueRows(rows: [
                            ("服务器", event.configName),
                            ("类型", event.kind.label),
                            ("等级", event.severity.label),
                            ("首次发现", OpsHealthAnalyzer.timeFormatter.string(from: event.firstSeenAt)),
                            ("最近发现", OpsHealthAnalyzer.timeFormatter.string(from: event.lastSeenAt)),
                            ("规则", event.ruleID)
                        ])

                        OpsSectionTitle("原始指标证据", detail: "\(event.evidence.count) 条")
                        ForEach(event.evidence) { evidence in
                            VStack(alignment: .leading, spacing: 2) {
                                Text("\(evidence.metric)：\(evidence.value)")
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(TermFlowPalette.textPrimary)
                                Text("\(evidence.kind.label) · \(evidence.source) · \(OpsHealthAnalyzer.timeFormatter.string(from: evidence.observedAt)) · 置信度 \(Int(evidence.confidence * 100))%")
                                    .font(.system(size: 8))
                                    .foregroundStyle(TermFlowPalette.textTertiary)
                            }
                            .padding(6)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(RoundedRectangle(cornerRadius: 6).fill(TermFlowPalette.cardBackground))
                        }
                    }
                    .padding(12)
                }
                Rectangle().fill(TermFlowPalette.divider).frame(height: 1)
                HStack(spacing: 8) {
                    if event.state == .firing {
                        TermFlowSecondaryButton("确认", systemImage: "checkmark") {
                            store.alerts.acknowledge(event.id)
                        }
                        TermFlowSecondaryButton("忽略 4 小时", systemImage: "bell.slash") {
                            store.alerts.ignore(event.id, hours: 4)
                        }
                    }
                    Spacer()
                    TermFlowSecondaryButton("关闭告警", systemImage: "xmark.circle") {
                        store.alerts.close(event.id)
                        dismiss()
                    }
                }
                .padding(10)
            } else {
                Text("告警记录不存在。")
                    .font(.system(size: 11))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                    .padding(16)
            }
        }
        .frame(width: 430, height: 520)
        .background(TermFlowPalette.panelBackground)
    }
}

private struct OpsAlertRulesSheet: View {
    @ObservedObject var store: OpsCenterStore
    @Environment(\.dismiss) private var dismiss
    @State private var draft: [OpsAlertRule] = []
    @State private var thresholdText: [String: String] = [:]
    @State private var durationText: [String: String] = [:]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("告警规则")
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                TermFlowSecondaryButton("恢复默认") {
                    store.alerts.resetRules()
                    load()
                }
                TermFlowIconButton(systemImage: "xmark", size: .compact, help: "关闭") { dismiss() }
            }
            .padding(12)
            Rectangle().fill(TermFlowPalette.divider).frame(height: 1)
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(draft) { rule in
                        VStack(alignment: .leading, spacing: 5) {
                            HStack(spacing: 6) {
                                Toggle("", isOn: Binding(
                                    get: { draft.first { $0.id == rule.id }?.enabled ?? rule.enabled },
                                    set: { value in
                                        if let index = draft.firstIndex(where: { $0.id == rule.id }) {
                                            draft[index].enabled = value
                                        }
                                    }
                                ))
                                .labelsHidden()
                                .toggleStyle(.switch)
                                .controlSize(.mini)
                                Text(rule.kind.label)
                                    .font(.system(size: 11, weight: .medium))
                                Spacer()
                                Text(rule.severity.label)
                                    .font(.system(size: 9))
                                    .foregroundStyle(rule.severity.tint)
                            }
                            HStack(spacing: 6) {
                                Text("阈值")
                                    .font(.system(size: 9))
                                    .foregroundStyle(TermFlowPalette.textTertiary)
                                TermFlowTextField("阈值", text: Binding(
                                    get: { thresholdText[rule.id] ?? String(format: "%g", rule.threshold) },
                                    set: { thresholdText[rule.id] = $0 }
                                ), width: 72)
                                Text("持续(秒)")
                                    .font(.system(size: 9))
                                    .foregroundStyle(TermFlowPalette.textTertiary)
                                TermFlowTextField("持续", text: Binding(
                                    get: { durationText[rule.id] ?? String(format: "%g", rule.durationSeconds) },
                                    set: { durationText[rule.id] = $0 }
                                ), width: 72)
                            }
                        }
                        .padding(8)
                        .background(RoundedRectangle(cornerRadius: 7).fill(TermFlowPalette.cardBackground))
                    }
                }
                .padding(12)
            }
            Rectangle().fill(TermFlowPalette.divider).frame(height: 1)
            HStack {
                Spacer()
                TermFlowPrimaryButton("保存") {
                    var updated = draft
                    for index in updated.indices {
                        if let value = Double(thresholdText[updated[index].id] ?? "") {
                            updated[index].threshold = value
                        }
                        if let value = Double(durationText[updated[index].id] ?? "") {
                            updated[index].durationSeconds = max(0, value)
                        }
                    }
                    store.alerts.updateRules(updated)
                    dismiss()
                }
            }
            .padding(10)
        }
        .frame(width: 430, height: 460)
        .background(TermFlowPalette.panelBackground)
        .onAppear(perform: load)
    }

    private func load() {
        draft = store.alerts.rules
        thresholdText = [:]
        durationText = [:]
    }
}

// MARK: - 数据生命周期

private struct OpsDataLifecycleCard: View {
    @ObservedObject var store: OpsCenterStore
    @State private var expanded = false
    @State private var rawHours = ""
    @State private var minuteDays = ""
    @State private var hourlyDays = ""
    @State private var dailyDays = ""
    @State private var budget = ""

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            VStack(alignment: .leading, spacing: 6) {
                if let stats = store.history.stats {
                    OpsKeyValueRows(rows: [
                        ("原始采样", "\(stats.rawSamples) 条（24h 高频）"),
                        ("分钟聚合", "\(stats.minuteSamples) 条"),
                        ("小时聚合", "\(stats.hourlyRollups) 条"),
                        ("天聚合", "\(stats.dailyRollups) 条"),
                        ("告警", "\(stats.alerts) 条"),
                        ("执行记录", "\(stats.automationRuns) 条"),
                        ("报告", "\(stats.reports) 条"),
                        ("知识", "\(stats.knowledge) 条"),
                        ("数据库", stats.formattedBytes)
                    ])
                    if Int64(store.history.retention.storageBudgetMB * 1_048_576) < stats.bytes {
                        Text("已超过存储预算，可缩短保留时间或执行清理。")
                            .font(.system(size: 9))
                            .foregroundStyle(TermFlowPalette.statusWarn)
                    }
                }
                HStack(spacing: 6) {
                    retentionField("原始(小时)", text: $rawHours)
                    retentionField("分钟(天)", text: $minuteDays)
                }
                HStack(spacing: 6) {
                    retentionField("小时(天)", text: $hourlyDays)
                    retentionField("天(天)", text: $dailyDays)
                }
                HStack(spacing: 6) {
                    retentionField("预算(MB)", text: $budget)
                    Spacer()
                    TermFlowSecondaryButton("保存策略", systemImage: "checkmark") {
                        save()
                    }
                }
                if !store.history.maintenanceLogs.isEmpty {
                    Text("最近清理")
                        .font(.system(size: 9, weight: .medium))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                    ForEach(store.history.maintenanceLogs.prefix(3)) { log in
                        Text("\(OpsHealthAnalyzer.timeFormatter.string(from: log.createdAt)) · \(log.kind) · 释放 \(log.freedRows) 行 · \(log.detail)")
                            .font(.system(size: 8))
                            .foregroundStyle(TermFlowPalette.textTertiary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .padding(.top, 6)
        } label: {
            Text("数据与存储")
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(TermFlowPalette.textSecondary)
        }
        .onAppear(perform: load)
        .onChange(of: expanded) { _, value in
            if value { load() }
        }
    }

    private func retentionField(_ title: String, text: Binding<String>) -> some View {
        HStack(spacing: 3) {
            Text(title)
                .font(.system(size: 8))
                .foregroundStyle(TermFlowPalette.textTertiary)
            TermFlowTextField(title, text: text, width: 62, monospaced: true)
        }
    }

    private func load() {
        let config = store.history.retention
        rawHours = String(format: "%g", config.rawHours)
        minuteDays = String(format: "%g", config.minuteDays)
        hourlyDays = String(format: "%g", config.hourlyDays)
        dailyDays = String(format: "%g", config.dailyDays)
        budget = String(format: "%g", config.storageBudgetMB)
    }

    private func save() {
        let config = OpsRetentionConfig(
            rawHours: Double(rawHours) ?? store.history.retention.rawHours,
            minuteDays: Double(minuteDays) ?? store.history.retention.minuteDays,
            hourlyDays: Double(hourlyDays) ?? store.history.retention.hourlyDays,
            dailyDays: Double(dailyDays) ?? store.history.retention.dailyDays,
            storageBudgetMB: Double(budget) ?? store.history.retention.storageBudgetMB,
            purgeBatchSize: store.history.retention.purgeBatchSize
        )
        store.history.updateRetention(config)
        load()
    }
}

// MARK: - 公共小组件

struct OpsSectionTitle: View {
    let title: String
    var detail: String = ""

    init(_ title: String, detail: String = "") {
        self.title = title
        self.detail = detail
    }

    var body: some View {
        HStack(spacing: 5) {
            Text(title)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(TermFlowPalette.textPrimary)
            if !detail.isEmpty {
                Text(detail)
                    .font(.system(size: 9))
                    .foregroundStyle(TermFlowPalette.textTertiary)
            }
            Spacer(minLength: 0)
        }
    }
}

struct OpsKeyValueRows: View {
    let rows: [(String, String)]

    var body: some View {
        VStack(spacing: 3) {
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                HStack(alignment: .top, spacing: 8) {
                    Text(row.0)
                        .font(.system(size: 9))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                        .frame(width: 58, alignment: .leading)
                    Text(row.1)
                        .font(.system(size: 10))
                        .foregroundStyle(TermFlowPalette.textSecondary)
                        .textSelection(.enabled)
                    Spacer(minLength: 0)
                }
            }
        }
    }
}

// MARK: - 状态颜色 / 图标

extension OpsSeverity {
    var tint: Color {
        switch self {
        case .info: return TermFlowPalette.statusInfo
        case .warning: return TermFlowPalette.statusWarn
        case .critical: return TermFlowPalette.statusError
        }
    }

    var icon: String {
        switch self {
        case .info: return "info.circle.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .critical: return "xmark.octagon.fill"
        }
    }
}

extension OpsHealthGrade {
    var tint: Color {
        switch self {
        case .healthy: return TermFlowPalette.statusOK
        case .attention: return TermFlowPalette.statusWarn
        case .degraded: return TermFlowPalette.statusWarn
        case .critical: return TermFlowPalette.statusError
        case .insufficientData: return TermFlowPalette.textTertiary
        }
    }
}

extension OpsRunState {
    var tint: Color {
        switch self {
        case .running, .awaitingApproval: return TermFlowPalette.statusInfo
        case .completed: return TermFlowPalette.statusOK
        case .partial: return TermFlowPalette.statusWarn
        case .failed, .interrupted: return TermFlowPalette.statusError
        case .blocked: return TermFlowPalette.statusWarn
        case .skipped: return TermFlowPalette.textTertiary
        }
    }
}

extension OpsDeploymentState {
    var tint: Color {
        switch self {
        case .completed, .rolledBack: return TermFlowPalette.statusOK
        case .failed, .rollbackFailed: return TermFlowPalette.statusError
        case .interrupted: return TermFlowPalette.statusWarn
        case .awaitingApproval: return TermFlowPalette.statusInfo
        default: return TermFlowPalette.textSecondary
        }
    }
}

extension OpsBatchState {
    var tint: Color {
        switch self {
        case .running: return TermFlowPalette.statusInfo
        case .completed: return TermFlowPalette.statusOK
        case .partial: return TermFlowPalette.statusWarn
        case .failed: return TermFlowPalette.statusError
        case .cancelled: return TermFlowPalette.textTertiary
        }
    }
}
