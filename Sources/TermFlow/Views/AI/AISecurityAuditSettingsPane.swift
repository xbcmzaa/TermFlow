import SwiftUI
import AppKit

// MARK: - 设置 › AI 助手 › 安全审计（Phase 9B）
//
// 数据源与执行链共用 schema v17 的 ai_security_audit_event，不新建第二套审计存储。
// 列表按需分页加载；详情不展示命令原文（审计事件本身也不保存命令原文）。

struct AISecurityAuditSettingsPane: View {
    @ObservedObject private var auditLog = AISecurityAuditLog.shared

    private enum TimeRange: String, CaseIterable, Identifiable {
        case all = "全部时间"
        case today = "今天"
        case week = "最近 7 天"
        case month = "最近 30 天"
        case quarter = "最近 90 天"
        case custom = "自定义"

        var id: String { rawValue }

        var from: Date? {
            let now = Date()
            switch self {
            case .all, .custom: return nil
            case .today: return Calendar.current.startOfDay(for: now)
            case .week: return Calendar.current.date(byAdding: .day, value: -7, to: now)
            case .month: return Calendar.current.date(byAdding: .day, value: -30, to: now)
            case .quarter: return Calendar.current.date(byAdding: .day, value: -90, to: now)
            }
        }

        func upperBound(start: Date, end: Date) -> Date? {
            self == .custom ? (end > start ? end : start) : nil
        }
    }

    private enum DecisionFilter: String, CaseIterable, Identifiable {
        case all = "全部结果"
        case allow = "允许"
        case approval = "需要审批"
        case deny = "拒绝"

        var id: String { rawValue }
        var value: String? { self == .all ? nil : rawValue }
    }

    @State private var servers: [AIServerRef] = []
    @State private var timeRange: TimeRange = .all
    @State private var customStart = Calendar.current.date(byAdding: .day, value: -7, to: Date()) ?? Date()
    @State private var customEnd = Date()
    @State private var serverID: UUID?
    @State private var decision: DecisionFilter = .all
    @State private var riskLevel: String?
    @State private var selectedGroups: Set<String> = []
    @State private var keyword = ""
    @State private var showAdvancedFilters = false
    @State private var conversationIDText = ""
    @State private var taskIDText = ""

    @State private var events: [AISecurityAuditEvent] = []
    @State private var totalCount = 0
    @State private var isLoading = false
    @State private var loadError: String?
    @State private var selectedEvent: AISecurityAuditEvent?
    @State private var showRetentionConfirm = false
    @State private var retentionDays = AISecurityAuditRetention.days
    @State private var cleanupPreview: AISecurityAuditRetention.CleanupPreview?
    @State private var statusMessage: String?
    @State private var isExporting = false

    private let pageSize = 50

    private var filter: AISecurityAuditFilter {
        var result = AISecurityAuditFilter()
        result.from = timeRange.from
        result.to = timeRange.upperBound(start: customStart, end: customEnd)
        result.targetConfigID = serverID
        result.conversationID = UUID(uuidString: conversationIDText.trimmingCharacters(in: .whitespacesAndNewlines))
        result.taskID = UUID(uuidString: taskIDText.trimmingCharacters(in: .whitespacesAndNewlines))
        result.decisions = decision.value.map { [$0] } ?? []
        result.riskLevels = riskLevel.map { [$0] } ?? []
        result.keyword = keyword
        result.types = selectedGroups.isEmpty
            ? []
            : Set(AISecurityAuditEventType.allCases.filter { selectedGroups.contains($0.groupLabel) })
        return result
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            introCard
            filterBar
            if timeRange == .custom {
                customRangeRow
            }
            listHeader
            eventList
            retentionCard
            if let loadError {
                Text(loadError)
                    .font(.system(size: 10.5))
                    .foregroundStyle(TermFlowPalette.statusError)
            }
        }
        .onAppear {
            servers = AISecurityDirectory.servers()
            reload()
        }
        .onChange(of: filter) { _, _ in reload() }
        .sheet(item: $selectedEvent) { event in
            AISecurityAuditDetailSheet(event: event,
                                       serverName: AISecurityDirectory.displayName(for: event.targetConfigID,
                                                                                  servers: servers))
        }
        .alert("按保留策略清理审计记录？", isPresented: $showRetentionConfirm) {
            Button("取消", role: .cancel) {}
            Button("清理", role: .destructive) { performCleanup() }
        } message: {
            if let preview = cleanupPreview {
                Text("将删除 \(preview.count) 条早于 \(preview.cutoff.formatted(date: .numeric, time: .shortened)) 的记录。\n此操作不可撤销，但不影响任务、对话与策略配置。")
            } else {
                Text("没有可清理的记录。")
            }
        }
    }

    // MARK: 顶部说明

    private var introCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "list.bullet.rectangle.portrait")
                    .foregroundStyle(TermFlowPalette.accent)
                Text("安全审计")
                    .font(.system(size: 12.5, weight: .semibold))
                Spacer()
                if totalCount > 0 {
                    Text("共 \(totalCount) 条")
                        .font(.system(size: 10))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                }
            }
            Text("记录审批、策略判定、执行模式变更、连接安全与任务结果。审计只保存安全摘要，不保存命令原文或凭据。")
                .font(.system(size: 10.5))
                .foregroundStyle(TermFlowPalette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            if let failure = auditLog.lastWriteFailure {
                Label(failure, systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.statusWarn)
            }
            if auditLog.pendingSpoolCount > 0 {
                Label("有 \(auditLog.pendingSpoolCount) 条关键事件等待补写；恢复后会自动回灌。",
                      systemImage: "arrow.triangle.2.circlepath")
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.statusWarn)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12).fill(TermFlowPalette.panelBackground))
    }

    // MARK: 筛选

    private var filterBar: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                menuChip(title: timeRange.rawValue, systemImage: "clock") {
                    ForEach(TimeRange.allCases) { range in
                        Button(range.rawValue) { timeRange = range }
                    }
                }
                Menu {
                    Button("全部服务器") { serverID = nil }
                    Divider()
                    ForEach(servers) { server in
                        Button(server.displayName) { serverID = server.id }
                    }
                } label: {
                    chipLabel(serverID.flatMap { id in
                        servers.first { $0.id == id }?.displayName
                    } ?? "全部服务器", systemImage: "server.rack")
                }
                .menuStyle(.button)
                .menuIndicator(.hidden)
                .buttonStyle(.plain)

                Menu {
                    Button("全部类型") { selectedGroups = [] }
                    Divider()
                    ForEach(groupedTypes, id: \.0) { group, types in
                        Menu(group) {
                            ForEach(types) { type in
                                Button {
                                    if selectedGroups.contains(group) {
                                        selectedGroups.remove(group)
                                    } else {
                                        selectedGroups.insert(group)
                                    }
                                } label: {
                                    Label(type.label,
                                          systemImage: selectedGroups.contains(group)
                                            ? "checkmark.circle.fill" : "circle")
                                }
                            }
                        }
                    }
                } label: {
                    chipLabel(selectedGroups.isEmpty
                              ? "全部类型"
                              : "\(selectedGroups.sorted().joined(separator: "、"))",
                              systemImage: "line.3.horizontal.decrease")
                }
                .menuStyle(.button)
                .menuIndicator(.hidden)
                .buttonStyle(.plain)

                Spacer(minLength: 0)
            }

            HStack(spacing: 8) {
                menuChip(title: decision.rawValue, systemImage: "checkmark.shield") {
                    ForEach(DecisionFilter.allCases) { item in
                        Button(item.rawValue) { decision = item }
                    }
                }
                menuChip(title: riskLevel.flatMap { AIRiskLevel(rawValue: $0)?.label }
                         .map { "\($0)风险" } ?? "全部风险", systemImage: "gauge.with.dots.needle.33percent") {
                    Button("全部风险") { riskLevel = nil }
                    Divider()
                    ForEach(AIRiskLevel.allCases, id: \.rawValue) { level in
                        Button("\(level.label)风险") { riskLevel = level.rawValue }
                    }
                }
                TermFlowSearchField("搜索原因、补充信息…", text: $keyword, height: 30)
                Button {
                    showAdvancedFilters.toggle()
                } label: {
                    chipLabel(showAdvancedFilters ? "收起高级" : "高级",
                              systemImage: "slider.horizontal.3")
                }
                .buttonStyle(.plain)
                .clickableCursor()
                .help("按对话 ID / 任务 ID 精确筛选")
                Button {
                    reload()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 11, weight: .medium))
                }
                .buttonStyle(.plain)
                .help("刷新")
                .clickableCursor()

                Menu {
                    Button("导出 CSV…") { export(.csv) }
                    Button("导出 JSON…") { export(.json) }
                } label: {
                    HStack(spacing: 5) {
                        if isExporting {
                            ProgressView().controlSize(.mini)
                        }
                        Label(isExporting ? "导出中…" : "导出", systemImage: "square.and.arrow.up")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .padding(.horizontal, 9)
                    .frame(height: 28)
                    .background(RoundedRectangle(cornerRadius: 7).fill(TermFlowPalette.segmentTrack))
                    .foregroundStyle(TermFlowPalette.textPrimary)
                }
                .menuStyle(.button)
                .menuIndicator(.hidden)
                .buttonStyle(.plain)
                .clickableCursor()
                .disabled(isExporting)
                .help("按当前筛选条件导出（内容统一脱敏；序列化与写盘在后台线程）")
            }
            if showAdvancedFilters {
                advancedFiltersRow
            }
        }
    }

    private var advancedFiltersRow: some View {
        HStack(spacing: 10) {
            TextField("对话 ID（UUID）", text: $conversationIDText)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 10.5, design: .monospaced))
            TextField("任务 ID（UUID）", text: $taskIDText)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 10.5, design: .monospaced))
            Button("清除") {
                conversationIDText = ""
                taskIDText = ""
            }
            .buttonStyle(TermFlowPageButtonStyle(kind: .standard))
            .disabled(conversationIDText.isEmpty && taskIDText.isEmpty)
        }
        .padding(.horizontal, 4)
    }

    private var customRangeRow: some View {
        HStack(spacing: 10) {
            DatePicker("开始", selection: $customStart, displayedComponents: [.date, .hourAndMinute])
                .datePickerStyle(.compact)
            DatePicker("结束", selection: $customEnd, displayedComponents: [.date, .hourAndMinute])
                .datePickerStyle(.compact)
            Spacer()
        }
        .font(.system(size: 11))
        .padding(.horizontal, 4)
    }

    private var groupedTypes: [(String, [AISecurityAuditEventType])] {
        let groups = Dictionary(grouping: AISecurityAuditEventType.allCases, by: \.groupLabel)
        return groups.keys.sorted().map { ($0, groups[$0] ?? []) }
    }

    private func menuChip<Content: View>(title: String,
                                        systemImage: String,
                                        @ViewBuilder content: () -> Content) -> some View {
        Menu(content: content) {
            chipLabel(title, systemImage: systemImage)
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .buttonStyle(.plain)
        .clickableCursor()
    }

    private func chipLabel(_ title: String, systemImage: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: systemImage)
                .font(.system(size: 10))
            Text(title)
                .font(.system(size: 11))
                .lineLimit(1)
            Image(systemName: "chevron.down")
                .font(.system(size: 8, weight: .semibold))
        }
        .foregroundStyle(TermFlowPalette.textPrimary)
        .padding(.horizontal, 9)
        .frame(height: 28)
        .background(RoundedRectangle(cornerRadius: 7).fill(TermFlowPalette.segmentTrack))
    }

    private var listHeader: some View {
        HStack(spacing: 8) {
            Text("事件")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(TermFlowPalette.textSecondary)
            Spacer()
            if isLoading {
                ProgressView().controlSize(.small)
            } else {
                Text("显示 \(events.count) / \(totalCount) 条")
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textTertiary)
            }
        }
        .padding(.horizontal, 2)
    }

    @ViewBuilder
    private var eventList: some View {
        if events.isEmpty, !isLoading {
            VStack(spacing: 10) {
                Image(systemName: "tray")
                    .font(.system(size: 24, weight: .light))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                Text(filter.isEmpty ? "还没有安全审计事件。" : "没有符合筛选条件的事件。")
                    .font(.system(size: 12))
                    .foregroundStyle(TermFlowPalette.textSecondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 42)
            .background(RoundedRectangle(cornerRadius: 12).fill(TermFlowPalette.panelBackground))
        } else {
            VStack(spacing: 0) {
                ForEach(events) { event in
                    Button {
                        selectedEvent = event
                    } label: {
                        eventRow(event)
                    }
                    .buttonStyle(.plain)
                    .clickableCursor()
                    if event.id != events.last?.id {
                        SettingsDivider()
                    }
                }
                if events.count < totalCount {
                    Button {
                        loadMore()
                    } label: {
                        Text("加载更多（剩余 \(totalCount - events.count) 条）")
                            .font(.system(size: 11))
                            .foregroundStyle(TermFlowPalette.accent)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                    }
                    .buttonStyle(.plain)
                    .clickableCursor()
                }
            }
            .background(RoundedRectangle(cornerRadius: 12).fill(TermFlowPalette.panelBackground))
        }
    }

    private func eventRow(_ event: AISecurityAuditEvent) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(event.timestamp.formatted(date: .numeric, time: .standard))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(TermFlowPalette.textPrimary)
                Text(event.type.groupLabel)
                    .font(.system(size: 9))
                    .foregroundStyle(TermFlowPalette.textTertiary)
            }
            .frame(width: 138, alignment: .leading)

            Text(event.type.label)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(TermFlowPalette.textPrimary)
                .frame(width: 118, alignment: .leading)

            Text(AISecurityDirectory.displayName(for: event.targetConfigID, servers: servers))
                .font(.system(size: 10.5))
                .foregroundStyle(TermFlowPalette.textSecondary)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)

            if let risk = AIRiskLevel(rawValue: event.riskLevel), event.riskLevel != "" {
                Text("\(risk.label)风险")
                    .font(.system(size: 9))
                    .foregroundStyle(riskColor(risk))
            }

            decisionBadge(event)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .contentShape(Rectangle())
    }

    private func decisionBadge(_ event: AISecurityAuditEvent) -> some View {
        let (text, color) = decisionText(event)
        return Text(text)
            .font(.system(size: 9, weight: .medium))
            .foregroundStyle(color)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Capsule().fill(color.opacity(0.12)))
            .frame(width: 62)
    }

    private func decisionText(_ event: AISecurityAuditEvent) -> (String, Color) {
        if event.result == "blocked" || event.policyDecision == "deny"
            || event.approvalStatus == "rejected" {
            return ("拒绝", TermFlowPalette.statusError)
        }
        if event.policyDecision.hasPrefix("requires")
            || ["pending", "approved"].contains(event.approvalStatus) {
            return ("审批", TermFlowPalette.statusWarn)
        }
        if event.policyDecision == "allow" { return ("允许", TermFlowPalette.statusOK) }
        return (event.result.isEmpty ? "记录" : event.result, TermFlowPalette.textSecondary)
    }

    private func riskColor(_ risk: AIRiskLevel) -> Color {
        switch risk {
        case .low: return TermFlowPalette.statusOK
        case .medium: return TermFlowPalette.statusInfo
        case .high: return TermFlowPalette.statusWarn
        case .critical: return TermFlowPalette.statusError
        }
    }

    // MARK: 保留策略

    private var retentionCard: some View {
        SettingsGroup("保留策略") {
            SettingsRow("审计记录保留", subtitle: "默认保留全部；清理必须手动确认，并记录审计事件") {
                HStack(spacing: 10) {
                    SettingsPopup(items: AISecurityAuditRetention.options,
                                  selection: Binding(
                                    get: { retentionDays },
                                    set: { value in
                                        retentionDays = value
                                        AISecurityAuditRetention.days = value
                                    }
                                  ),
                                  width: 150) { AISecurityAuditRetention.label($0) }
                    Button("立即清理…") {
                        cleanupPreview = AISecurityAuditRetention.preview(days: retentionDays)
                        showRetentionConfirm = true
                    }
                    .buttonStyle(TermFlowPageButtonStyle(kind: .standard))
                    .controlSize(.regular)
                    .disabled(retentionDays == 0)
                }
            }
            SettingsRow("清理状态",
                        subtitle: statusMessage ?? "尚未执行清理；不会自动删除任何记录",
                        subtitleColor: statusMessage == nil ? TermFlowPalette.textSecondary : TermFlowPalette.statusOK,
                        showsDivider: false) {
                if let oldest = AISecurityAuditLog.shared.sharedRepository.flatMap({ try? $0.oldestTimestamp() }) {
                    Text("最早 \(oldest.formatted(date: .numeric, time: .omitted))")
                        .font(.system(size: 10))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                }
            }
        }
    }

    // MARK: 数据

    private func reload() {
        guard let repository = AISecurityAuditLog.shared.sharedRepository else {
            events = []
            totalCount = 0
            loadError = "审计数据库不可用"
            return
        }
        isLoading = true
        defer { isLoading = false }
        do {
            totalCount = try repository.count(filter: filter)
            events = try repository.events(filter: filter, limit: pageSize, offset: 0)
            loadError = nil
            #if DEBUG
            // 调试：TERMFLOW_SETTINGS_AUDIT_DETAIL=1 打开首条事件详情（截图核对用）
            if ProcessInfo.processInfo.environment["TERMFLOW_SETTINGS_AUDIT_DETAIL"] == "1",
               selectedEvent == nil {
                selectedEvent = events.first
            }
            #endif
        } catch {
            events = []
            totalCount = 0
            loadError = "读取审计记录失败"
        }
    }

    private func loadMore() {
        guard let repository = AISecurityAuditLog.shared.sharedRepository else { return }
        do {
            let page = try repository.events(filter: filter, limit: pageSize, offset: events.count)
            events.append(contentsOf: page)
        } catch {
            loadError = "加载更多审计记录失败"
        }
    }

    // MARK: 导出

    private func export(_ format: AISecurityAuditExportFormat) {
        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        let stamp = Date().formatted(.dateTime.year().month().day().hour().minute())
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "")
            .replacingOccurrences(of: " ", with: "_")
        panel.nameFieldStringValue = "termflow-audit-\(stamp).\(format.fileExtension)"
        panel.message = "导出当前筛选条件下的安全审计事件（内容已脱敏）"
        panel.prompt = "导出"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        isExporting = true
        Task {
            defer { isExporting = false }
            do {
                let count = try await AISecurityAuditExporter.exportAsync(filter: filter,
                                                                          format: format,
                                                                          servers: servers,
                                                                          to: url)
                statusMessage = "已导出 \(count) 条记录到 \(url.lastPathComponent)"
                reload()
            } catch {
                let alert = NSAlert()
                alert.messageText = "导出失败"
                alert.informativeText = error.localizedDescription
                alert.alertStyle = .warning
                alert.addButton(withTitle: "好")
                alert.runModal()
            }
        }
    }

    private func performCleanup() {
        guard let preview = cleanupPreview, preview.count > 0 else {
            statusMessage = "没有早于保留边界的记录"
            return
        }
        do {
            let deleted = try AISecurityAuditRetention.cleanup(days: retentionDays)
            statusMessage = "已清理 \(deleted) 条记录（早于 \(preview.cutoff.formatted(date: .numeric, time: .shortened))）"
            reload()
        } catch {
            statusMessage = "清理失败：\(error.localizedDescription)"
        }
    }
}

// MARK: - 事件详情

private struct AISecurityAuditDetailSheet: View {
    let event: AISecurityAuditEvent
    let serverName: String
    @Environment(\.dismiss) private var dismiss
    @State private var related: [AISecurityAuditEvent] = []

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(event.type.label)
                        .font(.system(size: 15, weight: .semibold))
                    Text("\(event.type.groupLabel) · \(event.timestamp.formatted(date: .numeric, time: .standard))")
                        .font(.system(size: 10.5))
                        .foregroundStyle(TermFlowPalette.textSecondary)
                }
                Spacer()
                TermFlowIconButton(systemImage: "xmark", size: .regular, help: "关闭") { dismiss() }
            }
            .padding(.horizontal, 20)
            .frame(height: 58)

            SettingsDivider()

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    detailGroup("基本信息") {
                        detailRow("事件 ID", event.id.uuidString)
                        detailRow("事件类型", "\(event.type.rawValue)（\(event.type.label)）")
                        detailRow("目标服务器", serverName)
                        detailRow("目标配置 ID", event.targetConfigID?.uuidString ?? "—")
                        detailRow("关联对话", event.conversationID?.uuidString ?? "—")
                        detailRow("关联任务", event.taskID?.uuidString ?? "—")
                        detailRow("任务步骤", event.taskStepID?.uuidString ?? "—")
                    }
                    detailGroup("判定与结果") {
                        detailRow("执行模式", event.approvalMode?.label ?? "—")
                        detailRow("操作分类", event.operationCategory.isEmpty ? "—" : event.operationCategory)
                        detailRow("风险级别", event.riskLevel.isEmpty ? "—" : event.riskLevel)
                        detailRow("策略决定", event.policyDecision.isEmpty ? "—" : event.policyDecision)
                        detailRow("审批状态", event.approvalStatus.isEmpty ? "—" : event.approvalStatus)
                        detailRow("执行结果", event.result.isEmpty ? "—" : event.result)
                        detailRow("原因", event.reason.isEmpty ? "—" : event.reason)
                        detailRow("补充信息", event.metadata.isEmpty ? "—" : event.metadata)
                    }
                    if !related.isEmpty {
                        detailGroup("同一任务的关联事件") {
                            ForEach(related) { item in
                                HStack(spacing: 8) {
                                    Text(item.timestamp.formatted(date: .omitted, time: .standard))
                                        .font(.system(size: 10, design: .monospaced))
                                        .foregroundStyle(TermFlowPalette.textTertiary)
                                    Text(item.type.label)
                                        .font(.system(size: 10.5))
                                    Spacer()
                                    Text(item.result.isEmpty ? item.policyDecision : item.result)
                                        .font(.system(size: 10))
                                        .foregroundStyle(TermFlowPalette.textSecondary)
                                }
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                            }
                        }
                    }
                    Text("审计记录不保存命令原文、密码、Token 或私钥；此处展示的是已脱敏的安全摘要。")
                        .font(.system(size: 10))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(20)
            }
        }
        .frame(width: 620, height: 560)
        .background(TermFlowPalette.panelBackground)
        .onAppear {
            if let taskID = event.taskID,
               let repository = AISecurityAuditLog.shared.sharedRepository {
                related = (try? repository.events(taskID: taskID, limit: 50))?
                    .filter { $0.id != event.id } ?? []
            }
        }
    }

    private func detailGroup<Content: View>(_ title: String,
                                            @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(TermFlowPalette.textSecondary)
            VStack(alignment: .leading, spacing: 0) {
                content()
            }
            .background(RoundedRectangle(cornerRadius: 10).fill(TermFlowPalette.cardBackground))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(TermFlowPalette.divider))
        }
    }

    private func detailRow(_ title: String, _ value: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Text(title)
                .font(.system(size: 10.5))
                .foregroundStyle(TermFlowPalette.textSecondary)
                .frame(width: 88, alignment: .leading)
            Text(value)
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(TermFlowPalette.textPrimary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
    }
}

// MARK: - 时间范围辅助
