import SwiftUI

// MARK: - 报告与知识库（Phase 8F UI）

private enum OpsKnowledgeTab: String, CaseIterable, Identifiable {
    case reports
    case knowledge
    var id: String { rawValue }
    var title: String { self == .reports ? "报告" : "知识库" }
    var icon: String { self == .reports ? "doc.text" : "books.vertical" }
}

struct OpsReportKnowledgeView: View {
    @ObservedObject var store: OpsCenterStore
    @ObservedObject var appState: AppState

    @State private var tab: OpsKnowledgeTab = .reports
    @State private var query = ""
    @State private var environment = ""
    @State private var includeObsolete = false
    @State private var selectedReport: OpsReport?
    @State private var selectedKnowledge: OpsKnowledgeEntry?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            TermFlowSegmentedPicker(items: OpsKnowledgeTab.allCases, selection: $tab,
                                    title: { $0.title }, icon: { $0.icon })
            if tab == .reports {
                reportList
            } else {
                knowledgeList
            }
        }
        .sheet(item: $selectedReport) { report in
            OpsReportDetailSheet(report: report, store: store)
        }
        .sheet(item: $selectedKnowledge) { entry in
            OpsKnowledgeEditorSheet(store: store, existing: entry)
        }
    }

    private var reportList: some View {
        VStack(alignment: .leading, spacing: 6) {
            if store.reports.reports.isEmpty {
                TermFlowStateCard(icon: "doc.text", title: "还没有报告",
                                  detail: "健康分析、自动化执行、部署与多服务器巡检都会生成可追溯报告。")
            } else {
                ForEach(store.reports.reports) { report in
                    Button { selectedReport = report } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack {
                                Text(report.title)
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(TermFlowPalette.textPrimary)
                                    .lineLimit(1)
                                Spacer()
                                Text(report.kind.label)
                                    .font(.system(size: 8))
                                    .foregroundStyle(TermFlowPalette.textTertiary)
                            }
                            Text("\(report.configName) · \(OpsHealthAnalyzer.timeFormatter.string(from: report.createdAt))")
                                .font(.system(size: 9))
                                .foregroundStyle(TermFlowPalette.textTertiary)
                        }
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 7).fill(TermFlowPalette.cardBackground))
                        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(TermFlowPalette.divider))
                    }
                    .buttonStyle(.plain)
                    .clickableCursor()
                }
            }
        }
    }

    private var knowledgeList: some View {
        VStack(alignment: .leading, spacing: 6) {
            TermFlowSearchField("搜索故障、方案、标签", text: $query)
            HStack(spacing: 6) {
                TermFlowTextField("按系统环境筛选（可空）", text: $environment)
                Toggle("包含已失效", isOn: $includeObsolete)
                    .toggleStyle(.checkbox)
                    .font(.system(size: 9))
            }
            let results = store.reports.search(query: query, environment: environment,
                                               includeObsolete: includeObsolete)
            if results.isEmpty {
                TermFlowStateCard(icon: "books.vertical", title: "没有匹配的知识",
                                  detail: "可从自动化任务记录生成知识草稿，或手动创建经验条目。")
            } else {
                ForEach(results) { entry in
                    Button { selectedKnowledge = entry } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 5) {
                                Text(entry.title)
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(TermFlowPalette.textPrimary)
                                    .lineLimit(1)
                                Spacer()
                                Text(entry.verification.label)
                                    .font(.system(size: 8))
                                    .foregroundStyle(entry.verification.tint)
                            }
                            if !entry.symptom.isEmpty {
                                Text(entry.symptom)
                                    .font(.system(size: 9))
                                    .foregroundStyle(TermFlowPalette.textSecondary)
                                    .lineLimit(2)
                            }
                            Text("\(entry.environment.isEmpty ? "环境未标注" : entry.environment) · 来源任务 \(entry.sourceTaskID != nil ? "有" : "无") · \(OpsHealthAnalyzer.timeFormatter.string(from: entry.updatedAt))")
                                .font(.system(size: 8))
                                .foregroundStyle(TermFlowPalette.textTertiary)
                        }
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 7).fill(TermFlowPalette.cardBackground))
                        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(TermFlowPalette.divider))
                    }
                    .buttonStyle(.plain)
                    .clickableCursor()
                }
            }
        }
    }
}

private struct OpsReportDetailSheet: View {
    let report: OpsReport
    @ObservedObject var store: OpsCenterStore
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(report.title)
                        .font(.system(size: 13, weight: .semibold))
                    Text("\(report.kind.label) · \(report.configName) · \(OpsHealthAnalyzer.timeFormatter.string(from: report.createdAt))")
                        .font(.system(size: 9))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                }
                Spacer()
                TermFlowSecondaryButton("删除", systemImage: "trash") {
                    store.reports.deleteReport(report.id)
                    dismiss()
                }
                TermFlowIconButton(systemImage: "xmark", size: .compact, help: "关闭") { dismiss() }
            }
            .padding(12)
            Rectangle().fill(TermFlowPalette.divider).frame(height: 1)
            ScrollView {
                Text(report.body)
                    .font(.system(size: 10, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
            }
        }
        .frame(width: 560, height: 560)
        .background(TermFlowPalette.panelBackground)
    }
}

private struct OpsKnowledgeEditorSheet: View {
    @ObservedObject var store: OpsCenterStore
    let existing: OpsKnowledgeEntry?
    @Environment(\.dismiss) private var dismiss

    @State private var title = ""
    @State private var symptom = ""
    @State private var environment = ""
    @State private var solution = ""
    @State private var tags = ""
    @State private var verification: OpsKnowledgeVerification = .unverified
    @State private var errorText: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(existing == nil ? "新建知识条目" : "知识条目")
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                TermFlowIconButton(systemImage: "xmark", size: .compact, help: "关闭") { dismiss() }
            }
            .padding(12)
            Rectangle().fill(TermFlowPalette.divider).frame(height: 1)
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    OpsFormRow("标题") { TermFlowTextField("故障/方案标题", text: $title) }
                    OpsFormRow("现象") {
                        OpsMultilineField(text: $symptom, height: 60)
                    }
                    OpsFormRow("适用环境") { TermFlowTextField("例如 Ubuntu 22.04 / nginx 1.24", text: $environment) }
                    OpsFormRow("处理方案") {
                        OpsMultilineField(text: $solution, height: 120)
                    }
                    OpsFormRow("可信度") {
                        TermFlowMenuPicker(items: OpsKnowledgeVerification.allCases,
                                           selection: $verification,
                                           title: { $0.label })
                    }
                    OpsFormRow("标签") { TermFlowTextField("逗号分隔", text: $tags) }
                    Text("只有用户明确确认或经过验证的方案才应标记为「用户确认 / 已验证」。一次失败的操作不会被自动写成成功知识。")
                        .font(.system(size: 9))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                    if let errorText {
                        Text(errorText)
                            .font(.system(size: 10))
                            .foregroundStyle(TermFlowPalette.statusError)
                    }
                }
                .padding(12)
            }
            Rectangle().fill(TermFlowPalette.divider).frame(height: 1)
            HStack {
                if existing != nil {
                    TermFlowSecondaryButton("删除", systemImage: "trash") {
                        if let existing { store.reports.deleteKnowledge(existing.id) }
                        dismiss()
                    }
                }
                Spacer()
                TermFlowSecondaryButton("取消") { dismiss() }
                TermFlowPrimaryButton("保存") { save() }
            }
            .padding(10)
        }
        .frame(width: 480, height: 560)
        .background(TermFlowPalette.panelBackground)
        .onAppear(perform: load)
    }

    private func load() {
        guard let existing else { return }
        title = existing.title
        symptom = existing.symptom
        environment = existing.environment
        solution = existing.solution
        tags = existing.tags
        verification = existing.verification
    }

    private func save() {
        guard !title.trimmingCharacters(in: .whitespaces).isEmpty else {
            errorText = "标题不能为空"
            return
        }
        if let existing {
            var entry = existing
            entry.title = title
            entry.symptom = symptom
            entry.environment = environment
            entry.solution = solution
            entry.tags = tags
            entry.verification = verification
            store.reports.updateKnowledge(entry)
        } else {
            _ = store.reports.recordKnowledge(title: title, symptom: symptom,
                                              environment: environment, solution: solution,
                                              verification: verification, tags: tags)
        }
        dismiss()
    }
}

struct OpsMultilineField: View {
    @Binding var text: String
    var height: CGFloat = 80

    var body: some View {
        TextEditor(text: $text)
            .font(.system(size: 10))
            .scrollContentBackground(.hidden)
            .padding(5)
            .frame(height: height)
            .background(RoundedRectangle(cornerRadius: 7).fill(TermFlowPalette.controlBackground))
            .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(TermFlowPalette.divider))
    }
}

// MARK: - 多服务器（Phase 8B UI）

private enum OpsBatchOperation: String, CaseIterable, Identifiable {
    case inspect
    case diskCheck
    case custom

    var id: String { rawValue }
    var title: String {
        switch self {
        case .inspect: return "只读巡检"
        case .diskCheck: return "磁盘检查"
        case .custom: return "自定义命令"
        }
    }
}

struct OpsMultiServerView: View {
    @ObservedObject var store: OpsCenterStore
    @ObservedObject var appState: AppState

    @State private var selected: Set<UUID> = []
    @State private var groupFilter: String?
    @State private var operation: OpsBatchOperation = .inspect
    @State private var mode: AIApprovalMode = .readOnly
    @State private var customCommand = ""
    @State private var previewing = false
    @State private var previewLines: [(UUID, String, String)] = []
    @State private var showsPreview = false
    @State private var confirming = false

    private var sshSessions: [SessionConfig] {
        appState.store.sessions.filter { $0.proto == .ssh }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("服务器")
                    .font(.system(size: 11, weight: .semibold))
                Text("\(selected.count)/\(sshSessions.count)")
                    .font(.system(size: 9))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                Spacer()
                Menu {
                    Button("全部分组") { groupFilter = nil }
                    ForEach(Array(Set(sshSessions.map { $0.group })).sorted(), id: \.self) { group in
                        Button(group.isEmpty ? "未分组" : group) {
                            groupFilter = group
                            selected = Set(sshSessions.filter { $0.group == group }.map(\.id))
                        }
                    }
                } label: {
                    TermFlowMenuLabel(title: groupFilter.map { $0.isEmpty ? "未分组" : $0 } ?? "按分组选择")
                }
                .menuStyle(.button)
                .menuIndicator(.hidden)
                .buttonStyle(.plain)
                .frame(maxWidth: 130)
                // 窄面板下「全选/清空」改用图标按钮，避免与分组菜单挤在同一行被裁切
                TermFlowIconButton(systemImage: "checkmark.square", size: .compact,
                                   help: "全选所有 SSH 服务器") {
                    selected = Set(sshSessions.map(\.id))
                }
                TermFlowIconButton(systemImage: "xmark.square", size: .compact,
                                   help: "清空选择") {
                    selected.removeAll()
                }
            }

            if sshSessions.isEmpty {
                TermFlowStateCard(icon: "server.rack", title: "没有 SSH 服务器",
                                  detail: "多服务器巡检与批量执行仅支持 SSH 目标。")
            } else {
                VStack(spacing: 3) {
                    ForEach(sshSessions) { config in
                        Button {
                            if selected.contains(config.id) {
                                selected.remove(config.id)
                            } else {
                                selected.insert(config.id)
                            }
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: selected.contains(config.id)
                                      ? "checkmark.square.fill" : "square")
                                    .font(.system(size: 11))
                                    .foregroundStyle(selected.contains(config.id)
                                                     ? TermFlowPalette.accent : TermFlowPalette.textTertiary)
                                Text(config.displayName)
                                    .font(.system(size: 10))
                                    .foregroundStyle(TermFlowPalette.textPrimary)
                                if !config.group.isEmpty {
                                    Text(config.group)
                                        .font(.system(size: 8))
                                        .foregroundStyle(TermFlowPalette.textTertiary)
                                        .padding(.horizontal, 4)
                                        .padding(.vertical, 1)
                                        .background(Capsule().fill(TermFlowPalette.panelSubBackground))
                                }
                                Spacer()
                                Text(config.host)
                                    .font(.system(size: 9, design: .monospaced))
                                    .foregroundStyle(TermFlowPalette.textTertiary)
                            }
                            .padding(.horizontal, 7)
                            .frame(height: 26)
                            .background(RoundedRectangle(cornerRadius: 6)
                                .fill(selected.contains(config.id)
                                      ? TermFlowPalette.rowSelected.opacity(0.5) : Color.clear))
                        }
                        .buttonStyle(.plain)
                        .clickableCursor()
                    }
                }
                .padding(4)
                .background(RoundedRectangle(cornerRadius: 7).fill(TermFlowPalette.cardBackground))
            }

            HStack(spacing: 6) {
                TermFlowMenuPicker(items: OpsBatchOperation.allCases, selection: $operation,
                                   title: { $0.title })
                    .frame(width: 124)
                TermFlowMenuPicker(items: AIApprovalMode.allCases, selection: $mode,
                                   title: { $0.label })
                    .frame(width: 104)
                Spacer(minLength: 0)
            }

            // 主操作独占一行右对齐：窄面板下不会被两个下拉挤掉
            HStack {
                Spacer(minLength: 0)
                TermFlowPrimaryButton(operation == .inspect ? "开始巡检" : "预览并执行",
                                      systemImage: operation == .inspect ? "waveform.path.ecg" : "play.fill",
                                      isLoading: store.multiServer.inspecting) {
                    handlePrimary()
                }
            }

            if operation == .custom {
                OpsFormRow("命令（逐台独立审批/执行）") {
                    OpsMultilineField(text: $customCommand, height: 60)
                }
                Text("批量操作不会作为单条 SSH 命令执行；每台服务器有独立执行记录、审批与结果验证。")
                    .font(.system(size: 8))
                    .foregroundStyle(TermFlowPalette.textTertiary)
            }

            // 巡检结果
            if !store.multiServer.lastInspection.isEmpty {
                OpsSectionTitle("巡检结果", detail: "\(store.multiServer.lastInspection.count) 台")
                ForEach(store.multiServer.lastInspection) { report in
                    HStack(spacing: 6) {
                        Text(report.targetName)
                            .font(.system(size: 10, weight: .medium))
                            .frame(width: 90, alignment: .leading)
                        Text("\(report.score)")
                            .font(.system(size: 12, weight: .bold, design: .rounded))
                            .foregroundStyle(report.grade.tint)
                        Text(report.grade.label)
                            .font(.system(size: 9))
                            .foregroundStyle(report.grade.tint)
                        Text(report.summary)
                            .font(.system(size: 9))
                            .foregroundStyle(TermFlowPalette.textSecondary)
                            .lineLimit(1)
                        Spacer(minLength: 0)
                    }
                    .padding(6)
                    .background(RoundedRectangle(cornerRadius: 6).fill(TermFlowPalette.cardBackground))
                }
                if !store.multiServer.inspectionErrors.isEmpty {
                    ForEach(Array(store.multiServer.inspectionErrors.keys), id: \.self) { configID in
                        Text("\(store.multiServer.configName?(configID) ?? configID.uuidString)：\(store.multiServer.inspectionErrors[configID] ?? "")")
                            .font(.system(size: 9))
                            .foregroundStyle(TermFlowPalette.statusError)
                    }
                }
            }

            if let batch = store.multiServer.activeBatch {
                OpsBatchSection(store: store, batch: batch, mode: mode)
            }

            if !store.multiServer.batchHistory.isEmpty {
                DisclosureGroup {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(store.multiServer.batchHistory) { batch in
                            HStack {
                                Text(batch.operation)
                                    .font(.system(size: 9))
                                Text(batch.state.label)
                                    .font(.system(size: 9))
                                    .foregroundStyle(batch.state == .partial
                                                     ? TermFlowPalette.statusWarn : TermFlowPalette.textSecondary)
                                Text(OpsHealthAnalyzer.timeFormatter.string(from: batch.startedAt))
                                    .font(.system(size: 8))
                                    .foregroundStyle(TermFlowPalette.textTertiary)
                                Spacer()
                            }
                        }
                    }
                    .padding(.top, 4)
                } label: {
                    Text("批量历史")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(TermFlowPalette.textSecondary)
                }
            }
        }
        .sheet(isPresented: $showsPreview) {
            OpsBatchPreviewSheet(lines: previewLines, mode: mode, operation: operation) {
                showsPreview = false
                execute()
            }
        }
        .confirmationDialog("确认批量执行？", isPresented: $confirming, titleVisibility: .visible) {
            Button("执行（\(selected.count) 台）", role: .destructive) { execute() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将在每台服务器上独立执行，并分别记录结果。单台失败不会影响其他服务器。")
        }
    }

    private func handlePrimary() {
        guard !selected.isEmpty else { return }
        if operation == .inspect {
            let ids = Array(selected)
            Task { await store.multiServer.inspect(configIDs: ids) }
            return
        }
        let ids = Array(selected)
        if operation == .custom {
            guard !customCommand.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            previewLines = ids.map { id in
                (id, store.multiServer.configName?(id) ?? id.uuidString, customCommand)
            }
        } else {
            previewLines = store.multiServer.previewBatch(preset: .diskCheck, configIDs: ids)
                .map { ($0.configID, $0.name, $0.command) }
        }
        showsPreview = true
    }

    private func execute() {
        let ids = selected.isEmpty ? previewLines.map(\.0) : Array(selected)
        if operation == .custom {
            Task { await store.multiServer.runCustomBatch(command: customCommand,
                                                          configIDs: ids,
                                                          mode: mode) }
        } else {
            Task { await store.multiServer.runBatch(preset: .diskCheck,
                                                    configIDs: ids,
                                                    mode: mode) }
        }
    }
}

private struct OpsBatchSection: View {
    @ObservedObject var store: OpsCenterStore
    let batch: OpsBatchRun
    let mode: AIApprovalMode

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            OpsSectionTitle("批量执行", detail: batch.state.label)
            ForEach(batch.results.indices, id: \.self) { index in
                OpsBatchResultRow(result: batch.results[index])
            }
            if batch.finishedAt != nil,
               batch.results.contains(where: { $0.state == .failed }) {
                TermFlowSecondaryButton("仅重试失败目标", systemImage: "arrow.clockwise") {
                    Task { await store.multiServer.retryFailedTargets(batchID: batch.id, mode: mode) }
                }
            }
        }
    }
}

private struct OpsBatchResultRow: View {
    let result: OpsBatchTargetResult

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(result.configName)
                    .font(.system(size: 10, weight: .medium))
                Spacer()
                Text(result.state.label)
                    .font(.system(size: 9))
                    .foregroundStyle(result.state.tint)
            }
            if !result.commandText.isEmpty {
                Text(result.commandText)
                    .font(.system(size: 8, design: .monospaced))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                    .lineLimit(2)
            }
            if !result.output.isEmpty {
                Text(String(result.output.prefix(600)))
                    .font(.system(size: 8, design: .monospaced))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !result.errorText.isEmpty {
                Text(result.errorText)
                    .font(.system(size: 8))
                    .foregroundStyle(TermFlowPalette.statusError)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 6).fill(TermFlowPalette.cardBackground))
    }
}

private struct OpsBatchPreviewSheet: View {
    let lines: [(UUID, String, String)]
    let mode: AIApprovalMode
    let operation: OpsBatchOperation
    let onConfirm: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("批量操作预览")
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                Text(mode.label)
                    .font(.system(size: 9))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                TermFlowIconButton(systemImage: "xmark", size: .compact, help: "关闭") { dismiss() }
            }
            .padding(12)
            Rectangle().fill(TermFlowPalette.divider).frame(height: 1)
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    Text("目标服务器（\(lines.count)）与将执行的命令：")
                        .font(.system(size: 10))
                        .foregroundStyle(TermFlowPalette.textSecondary)
                    ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(line.1)
                                .font(.system(size: 10, weight: .semibold))
                            Text(line.2)
                                .font(.system(size: 9, design: .monospaced))
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(7)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 6).fill(TermFlowPalette.cardBackground))
                    }
                    Text("每台服务器独立校验身份、独立审批、独立执行与验证；服务器 A 的授权不会扩展到服务器 B。")
                        .font(.system(size: 9))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(12)
            }
            Rectangle().fill(TermFlowPalette.divider).frame(height: 1)
            HStack {
                Spacer()
                TermFlowSecondaryButton("取消") { dismiss() }
                TermFlowPrimaryButton("确认执行") {
                    onConfirm()
                }
            }
            .padding(10)
        }
        .frame(width: 480, height: 460)
        .background(TermFlowPalette.panelBackground)
    }
}

extension OpsKnowledgeVerification {
    var tint: Color {
        switch self {
        case .verified: return TermFlowPalette.statusOK
        case .userConfirmed: return TermFlowPalette.statusInfo
        case .inferred: return TermFlowPalette.statusWarn
        case .unverified: return TermFlowPalette.textTertiary
        case .obsolete: return TermFlowPalette.textTertiary
        }
    }
}
