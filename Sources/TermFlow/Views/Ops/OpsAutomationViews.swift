import SwiftUI

// MARK: - 自动化任务（Phase 8D UI）

struct OpsAutomationView: View {
    @ObservedObject var store: OpsCenterStore
    @ObservedObject var appState: AppState

    @State private var showsEditor = false
    @State private var editingTask: OpsAutomationTask?
    @State private var historyTask: OpsAutomationTask?

    private var sshSessions: [SessionConfig] {
        appState.store.sessions.filter { $0.proto == .ssh }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !store.runtime.pendingApprovals.isEmpty {
                OpsApprovalBanner(store: store)
            }

            HStack {
                Text("定时任务")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(TermFlowPalette.textPrimary)
                Text("\(store.automation.tasks.count)")
                    .font(.system(size: 9))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                Spacer()
                TermFlowPrimaryButton("新建任务", systemImage: "plus") {
                    editingTask = nil
                    showsEditor = true
                }
            }

            if sshSessions.isEmpty {
                TermFlowStateCard(icon: "server.rack",
                                  title: "没有 SSH 服务器",
                                  detail: "自动化任务只针对 SSH 服务器，且必须在创建时冻结目标与权限。")
            } else if store.automation.tasks.isEmpty {
                TermFlowStateCard(icon: "clock.badge.questionmark",
                                  title: "还没有自动化任务",
                                  detail: "可创建定时巡检、磁盘检查、服务检查、证书检查、备份或日志清理任务。")
            } else {
                ForEach(store.automation.tasks) { task in
                    OpsAutomationTaskRow(task: task, store: store,
                                          onEdit: { editingTask = task; showsEditor = true },
                                          onHistory: { historyTask = task })
                }
            }

            if let error = store.automation.lastError {
                Text(error)
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.statusError)
            }
        }
        .sheet(isPresented: $showsEditor) {
            OpsAutomationEditorSheet(store: store, appState: appState,
                                     existing: editingTask)
        }
        .sheet(item: $historyTask) { task in
            OpsAutomationHistorySheet(store: store, task: task)
        }
    }
}

private struct OpsAutomationTaskRow: View {
    let task: OpsAutomationTask
    @ObservedObject var store: OpsCenterStore
    let onEdit: () -> Void
    let onHistory: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 5) {
                Circle()
                    .fill(task.enabled ? TermFlowPalette.statusOK : TermFlowPalette.textTertiary)
                    .frame(width: 6, height: 6)
                Text(task.name)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(TermFlowPalette.textPrimary)
                    .lineLimit(1)
                Spacer(minLength: 0)
                if let state = task.lastState {
                    Text(state.label)
                        .font(.system(size: 9))
                        .foregroundStyle(state.tint)
                }
            }
            Text("\(task.configName) · \(task.permission.summary)")
                .font(.system(size: 9))
                .foregroundStyle(TermFlowPalette.textSecondary)
                .lineLimit(2)
            HStack(spacing: 6) {
                Text(task.enabled ? "下次 \(task.nextRunAt.map { OpsHealthAnalyzer.timeFormatter.string(from: $0) } ?? "—")"
                                  : "已暂停")
                if let last = task.lastRunAt {
                    Text("上次 \(OpsHealthAnalyzer.timeFormatter.string(from: last))")
                }
            }
            .font(.system(size: 8))
            .foregroundStyle(TermFlowPalette.textTertiary)

            // 窄面板（约 320pt）下只保留一个文字按钮，其余操作改用图标按钮，
            // 避免三个带文案的按钮 + 两个图标按钮挤成一行被裁切
            HStack(spacing: 4) {
                TermFlowSecondaryButton("立即运行", systemImage: "play.fill") {
                    store.automation.runNow(task.id)
                }
                .disabled(!task.enabled)
                Spacer(minLength: 4)
                TermFlowIconButton(systemImage: "clock", size: .compact, help: "运行历史",
                                   action: onHistory)
                TermFlowIconButton(systemImage: "pencil", size: .compact, help: "编辑任务",
                                   action: onEdit)
                TermFlowIconButton(systemImage: task.enabled ? "pause.circle" : "play.circle",
                                   size: .compact,
                                   help: task.enabled ? "暂停任务" : "恢复任务") {
                    store.automation.setEnabled(task.id, enabled: !task.enabled)
                }
                TermFlowIconButton(systemImage: "trash", size: .compact,
                                   role: .destructive, help: "删除任务") {
                    store.automation.delete(task.id)
                }
            }
            .controlSize(.small)
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 7).fill(TermFlowPalette.cardBackground))
        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(TermFlowPalette.divider))
    }
}

private struct OpsAutomationEditorSheet: View {
    @ObservedObject var store: OpsCenterStore
    @ObservedObject var appState: AppState
    let existing: OpsAutomationTask?

    @Environment(\.dismiss) private var dismiss
    @State private var draft = OpsAutomationDraft()
    @State private var errorText: String?
    @State private var expandConfirmed = false

    private var sshSessions: [SessionConfig] {
        appState.store.sessions.filter { $0.proto == .ssh }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(existing == nil ? "新建自动化任务" : "编辑自动化任务")
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                TermFlowIconButton(systemImage: "xmark", size: .compact, help: "关闭") { dismiss() }
            }
            .padding(12)
            Rectangle().fill(TermFlowPalette.divider).frame(height: 1)

            ScrollView {
                VStack(alignment: .leading, spacing: 9) {
                    OpsFormRow("名称") {
                        TermFlowTextField("例如：每日健康巡检", text: $draft.name)
                    }
                    OpsFormRow("服务器") {
                        Menu {
                            ForEach(sshSessions) { config in
                                Button(config.displayName) {
                                    draft.configID = config.id
                                    draft.configName = config.displayName
                                }
                            }
                        } label: {
                            TermFlowMenuLabel(title: draft.configName.isEmpty ? "选择 SSH 服务器" : draft.configName)
                        }
                        .menuStyle(.button).menuIndicator(.hidden).buttonStyle(.plain)
                    }
                    OpsFormRow("操作") {
                        TermFlowMenuPicker(items: OpsTaskPreset.allCases,
                                           selection: $draft.preset,
                                           title: { $0.label })
                    }
                    if draft.preset == .serviceCheck {
                        OpsFormRow("服务名") {
                            TermFlowTextField("例如 nginx.service", text: $draft.unit, monospaced: true)
                        }
                    }
                    if draft.preset == .processCheck {
                        OpsFormRow("进程名") {
                            TermFlowTextField("例如 nginx（精确匹配）", text: $draft.unit, monospaced: true)
                        }
                    }
                    if draft.preset == .certificateCheck {
                        OpsFormRow("端口") {
                            TermFlowTextField("443", text: $draft.port, width: 90, monospaced: true)
                        }
                    }
                    if draft.preset == .logCleanup || draft.preset == .backup {
                        OpsFormRow(draft.preset == .backup ? "备份目录" : "日志目录") {
                            TermFlowTextField("/var/log 或 /srv/app", text: $draft.path, monospaced: true)
                        }
                    }
                    OpsFormRow("权限模式") {
                        TermFlowStandardSegmentedPicker(
                            segments: AIApprovalMode.allCases.map {
                                TermFlowSegment(item: $0,
                                                title: $0.label,
                                                systemImage: $0.systemImage)
                            },
                            selection: $draft.mode)
                    }
                    OpsFormRow("允许变更") {
                        HStack(spacing: 6) {
                            Toggle("", isOn: $draft.allowedMutation)
                                .labelsHidden()
                                .toggleStyle(.switch)
                                .controlSize(.small)
                                .disabled(!draft.preset.isMutating)
                            Text(draft.preset.isMutating
                                 ? "允许执行该预设的变更命令"
                                 : "该预设为只读，无变更")
                                .font(.system(size: 9))
                                .foregroundStyle(TermFlowPalette.textTertiary)
                        }
                    }
                    OpsFormRow("调度") {
                        HStack(spacing: 6) {
                            TermFlowMenuPicker(items: OpsScheduleKind.allCases,
                                               selection: $draft.scheduleKind,
                                                title: { $0.label })
                                .frame(width: 120)
                            TermFlowTextField("分钟", text: $draft.intervalMinutes,
                                              width: 70, monospaced: true)
                            Text("分钟")
                                .font(.system(size: 9))
                                .foregroundStyle(TermFlowPalette.textTertiary)
                        }
                    }

                    Text("权限在保存时冻结：后续聊天模式变化不会扩大任务权限。修改目标、操作或权限范围需要重新确认。")
                        .font(.system(size: 9))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)

                    if existing != nil {
                        Toggle(isOn: $expandConfirmed) {
                            Text("我确认扩大授权范围（如权限模式、目标路径或操作变化）")
                                .font(.system(size: 10))
                        }
                        .toggleStyle(.checkbox)
                    }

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
                Spacer()
                TermFlowSecondaryButton("取消") { dismiss() }
                TermFlowPrimaryButton("保存") { save() }
            }
            .padding(10)
        }
        .frame(width: 470, height: 560)
        .background(TermFlowPalette.panelBackground)
        .onAppear(perform: load)
    }

    private func load() {
        guard let existing else {
            draft = OpsAutomationDraft()
            draft.configID = sshSessions.first?.id
            draft.configName = sshSessions.first?.displayName ?? ""
            return
        }
        draft = OpsAutomationDraft(task: existing)
    }

    private func save() {
        guard let configID = draft.configID else {
            errorText = "请选择目标服务器"
            return
        }
        let interval = max(60, (Double(draft.intervalMinutes) ?? 60) * 60)
        if var existing {
            existing.name = draft.name
            existing.permission = OpsPermissionSnapshot(
                mode: draft.mode,
                preset: draft.preset,
                unit: draft.unit,
                path: draft.path,
                port: Int(draft.port) ?? 0,
                allowedMutation: draft.allowedMutation && draft.preset.isMutating,
                riskCeiling: draft.preset.isMutating ? .high : .low,
                allowedTools: [draft.preset.rawValue],
                frozenAt: existing.permission.frozenAt
            )
            existing.scheduleKind = draft.scheduleKind
            existing.intervalSeconds = interval
            existing.configID = configID
            existing.configName = draft.configName
            if let error = store.automation.updateTask(existing, expandConfirmed: expandConfirmed) {
                errorText = error
                return
            }
        } else {
            guard store.automation.createTask(
                name: draft.name,
                configID: configID,
                preset: draft.preset,
                unit: draft.unit,
                path: draft.path,
                port: Int(draft.port) ?? 0,
                mode: draft.mode,
                allowedMutation: draft.allowedMutation,
                scheduleKind: draft.scheduleKind,
                intervalSeconds: interval
            ) != nil else {
                errorText = store.automation.lastError ?? "创建失败"
                return
            }
        }
        dismiss()
    }
}

private struct OpsAutomationHistorySheet: View {
    @ObservedObject var store: OpsCenterStore
    let task: OpsAutomationTask
    @Environment(\.dismiss) private var dismiss

    @State private var runs: [OpsAutomationRun] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("执行历史 · \(task.name)")
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                TermFlowIconButton(systemImage: "xmark", size: .compact, help: "关闭") { dismiss() }
            }
            .padding(12)
            Rectangle().fill(TermFlowPalette.divider).frame(height: 1)
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    if runs.isEmpty {
                        Text("暂无执行记录。")
                            .font(.system(size: 11))
                            .foregroundStyle(TermFlowPalette.textSecondary)
                            .padding(.top, 10)
                    }
                    ForEach(runs) { run in
                        VStack(alignment: .leading, spacing: 3) {
                            HStack {
                                Text(run.state.label)
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(run.state.tint)
                                Text(OpsHealthAnalyzer.timeFormatter.string(from: run.startedAt))
                                    .font(.system(size: 9))
                                    .foregroundStyle(TermFlowPalette.textTertiary)
                                Spacer()
                                if run.attempt > 0 {
                                    Text("重试 #\(run.attempt)")
                                        .font(.system(size: 8))
                                        .foregroundStyle(TermFlowPalette.textTertiary)
                                }
                            }
                            if !run.summary.isEmpty {
                                Text(run.summary)
                                    .font(.system(size: 10))
                                    .foregroundStyle(TermFlowPalette.textSecondary)
                            }
                            if !run.commandText.isEmpty {
                                Text(run.commandText)
                                    .font(.system(size: 9, design: .monospaced))
                                    .foregroundStyle(TermFlowPalette.textPrimary.opacity(0.8))
                                    .textSelection(.enabled)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            if !run.resultText.isEmpty {
                                Text(String(run.resultText.prefix(1_200)))
                                    .font(.system(size: 9, design: .monospaced))
                                    .foregroundStyle(TermFlowPalette.textSecondary)
                                    .textSelection(.enabled)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            if !run.errorText.isEmpty {
                                Text(run.errorText)
                                    .font(.system(size: 9))
                                    .foregroundStyle(TermFlowPalette.statusError)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .padding(7)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 6).fill(TermFlowPalette.cardBackground))
                    }
                }
                .padding(12)
            }
        }
        .frame(width: 470, height: 500)
        .background(TermFlowPalette.panelBackground)
        .onAppear { runs = store.automation.history(taskID: task.id) }
    }
}

struct OpsAutomationDraft {
    var name = ""
    var configID: UUID?
    var configName = ""
    var preset: OpsTaskPreset = .healthCheck
    var unit = ""
    var path = ""
    var port = "443"
    var mode: AIApprovalMode = .readOnly
    var allowedMutation = false
    var scheduleKind: OpsScheduleKind = .interval
    var intervalMinutes = "60"

    init() {}

    init(task: OpsAutomationTask) {
        name = task.name
        configID = task.configID
        configName = task.configName
        preset = task.permission.preset
        unit = task.permission.unit
        path = task.permission.path
        port = String(task.permission.port)
        mode = task.permission.mode
        allowedMutation = task.permission.allowedMutation
        scheduleKind = task.scheduleKind
        intervalMinutes = String(Int(task.intervalSeconds / 60))
    }
}

// MARK: - 部署（Phase 8E UI）

struct OpsDeploymentView: View {
    @ObservedObject var store: OpsCenterStore
    @ObservedObject var appState: AppState

    @State private var showsEditor = false
    @State private var editingProject: OpsDeploymentProject?
    @State private var previewProject: OpsDeploymentProject?
    @State private var historyProject: OpsDeploymentProject?
    @State private var mode: AIApprovalMode = .manual

    private var sshSessions: [SessionConfig] {
        appState.store.sessions.filter { $0.proto == .ssh }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !store.runtime.pendingApprovals.isEmpty {
                OpsApprovalBanner(store: store)
            }
            HStack {
                Text("部署项目")
                    .font(.system(size: 11, weight: .semibold))
                Spacer()
                Text("执行模式")
                    .font(.system(size: 9))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                TermFlowMenuPicker(items: AIApprovalMode.allCases, selection: $mode,
                                   title: { $0.label })
                    .frame(width: 104)
                TermFlowPrimaryButton("新建", systemImage: "plus") {
                    editingProject = nil
                    showsEditor = true
                }
            }

            if sshSessions.isEmpty {
                TermFlowStateCard(icon: "server.rack", title: "没有 SSH 服务器",
                                  detail: "部署仅支持 SSH 目标；需先配置服务器连接。")
            } else if store.deployment.projects.isEmpty {
                TermFlowStateCard(icon: "shippingbox", title: "还没有部署项目",
                                  detail: "创建项目并配置检查、差异、备份、部署、验证与回滚命令。")
            } else {
                ForEach(store.deployment.projects) { project in
                    OpsDeploymentProjectRow(project: project, store: store,
                                            mode: mode,
                                            onEdit: { editingProject = project; showsEditor = true },
                                            onPreview: { previewProject = project },
                                            onHistory: { historyProject = project })
                }
            }
        }
        .sheet(isPresented: $showsEditor) {
            OpsDeploymentEditorSheet(store: store, appState: appState,
                                     existing: editingProject)
        }
        .sheet(item: $previewProject) { project in
            OpsDeploymentPreviewSheet(store: store, project: project)
        }
        .sheet(item: $historyProject) { project in
            OpsDeploymentHistorySheet(store: store, project: project, mode: mode)
        }
    }
}

private struct OpsDeploymentProjectRow: View {
    let project: OpsDeploymentProject
    @ObservedObject var store: OpsCenterStore
    let mode: AIApprovalMode
    let onEdit: () -> Void
    let onPreview: () -> Void
    let onHistory: () -> Void
    @State private var confirming = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(project.name)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(TermFlowPalette.textPrimary)
                Text(project.version)
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                Spacer()
                if store.deployment.runningProjectIDs.contains(project.id) {
                    ProgressView().controlSize(.mini)
                }
            }
            Text("\(project.configName) · \(project.targetPath.isEmpty ? "未设置目标路径" : project.targetPath)")
                .font(.system(size: 9))
                .foregroundStyle(TermFlowPalette.textSecondary)
            if project.commandsUnavailable {
                Label(project.commandVaultError ?? "部署命令不可用，已阻止执行",
                      systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 9))
                    .foregroundStyle(TermFlowPalette.statusWarn)
            }
            HStack(spacing: 4) {
                TermFlowSecondaryButton("预览", systemImage: "doc.text.magnifyingglass") { onPreview() }
                TermFlowSecondaryButton("部署", systemImage: "arrow.up.circle") { confirming = true }
                Spacer(minLength: 4)
                TermFlowIconButton(systemImage: "clock", size: .compact, help: "部署历史",
                                   action: onHistory)
                TermFlowIconButton(systemImage: "pencil", size: .compact, help: "编辑项目") { onEdit() }
                TermFlowIconButton(systemImage: "trash", size: .compact,
                                   role: .destructive, help: "删除项目") {
                    store.deployment.delete(project.id)
                }
            }
            .controlSize(.small)
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 7).fill(TermFlowPalette.cardBackground))
        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(TermFlowPalette.divider))
        .confirmationDialog("确认部署 \(project.name) \(project.version)？",
                            isPresented: $confirming, titleVisibility: .visible) {
            Button("部署到 \(project.configName)") {
                Task { await store.deployment.run(projectID: project.id, mode: mode) }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将按顺序执行：部署前检查 → 差异记录 → 备份 → 部署 → 健康验证。所有变更经过统一权限网关。")
        }
    }
}

private struct OpsDeploymentPreviewSheet: View {
    @ObservedObject var store: OpsCenterStore
    let project: OpsDeploymentProject
    @Environment(\.dismiss) private var dismiss
    @State private var text = "正在执行只读预览…"
    @State private var running = true

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("变更预览 · \(project.name)")
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                TermFlowIconButton(systemImage: "xmark", size: .compact, help: "关闭") { dismiss() }
            }
            .padding(12)
            Rectangle().fill(TermFlowPalette.divider).frame(height: 1)
            ScrollView {
                Text(text)
                    .font(.system(size: 10, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
            }
            if running {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("只读预览执行中…")
                        .font(.system(size: 10))
                        .foregroundStyle(TermFlowPalette.textSecondary)
                }
                .padding(10)
            }
        }
        .frame(width: 520, height: 480)
        .background(TermFlowPalette.panelBackground)
        .task {
            text = await store.deployment.preview(project)
            if text.isEmpty { text = "未配置检查/差异命令，无可预览内容。" }
            running = false
        }
    }
}

private struct OpsDeploymentHistorySheet: View {
    @ObservedObject var store: OpsCenterStore
    let project: OpsDeploymentProject
    let mode: AIApprovalMode
    @Environment(\.dismiss) private var dismiss

    @State private var runs: [OpsDeploymentRun] = []
    @State private var rollbackTarget: OpsDeploymentRun?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("部署历史 · \(project.name)")
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                TermFlowIconButton(systemImage: "xmark", size: .compact, help: "关闭") { dismiss() }
            }
            .padding(12)
            Rectangle().fill(TermFlowPalette.divider).frame(height: 1)
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    if runs.isEmpty {
                        Text("暂无部署记录。")
                            .font(.system(size: 11))
                            .foregroundStyle(TermFlowPalette.textSecondary)
                    }
                    ForEach(runs) { run in
                        VStack(alignment: .leading, spacing: 3) {
                            HStack {
                                Text(run.state.label)
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(run.state.tint)
                                Text(run.version)
                                    .font(.system(size: 9, design: .monospaced))
                                Text(OpsHealthAnalyzer.timeFormatter.string(from: run.createdAt))
                                    .font(.system(size: 9))
                                    .foregroundStyle(TermFlowPalette.textTertiary)
                                Spacer()
                                if run.rollbackOf != nil {
                                    Text("回滚")
                                        .font(.system(size: 8))
                                        .foregroundStyle(TermFlowPalette.textTertiary)
                                }
                                if run.state == .completed || run.state == .failed {
                                    TermFlowSecondaryButton("回滚", systemImage: "arrow.uturn.backward") {
                                        rollbackTarget = run
                                    }
                                    .controlSize(.mini)
                                }
                            }
                            if !run.precheckResult.isEmpty {
                                Text("前检查：\n\(String(run.precheckResult.prefix(600)))")
                                    .font(.system(size: 9, design: .monospaced))
                                    .foregroundStyle(TermFlowPalette.textSecondary)
                                    .textSelection(.enabled)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            if !run.diffText.isEmpty {
                                Text("差异：\n\(String(run.diffText.prefix(800)))")
                                    .font(.system(size: 9, design: .monospaced))
                                    .foregroundStyle(TermFlowPalette.textSecondary)
                                    .textSelection(.enabled)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            if !run.backupNote.isEmpty {
                                Text(run.backupNote)
                                    .font(.system(size: 9))
                                    .foregroundStyle(TermFlowPalette.textTertiary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            if !run.healthResult.isEmpty {
                                Text("验证/状态：\n\(String(run.healthResult.prefix(800)))")
                                    .font(.system(size: 9, design: .monospaced))
                                    .foregroundStyle(TermFlowPalette.textSecondary)
                                    .textSelection(.enabled)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .padding(7)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 6).fill(TermFlowPalette.cardBackground))
                    }
                }
                .padding(12)
            }
        }
        .frame(width: 520, height: 520)
        .background(TermFlowPalette.panelBackground)
        .onAppear { runs = store.deployment.history(projectID: project.id) }
        .confirmationDialog("确认回滚？", isPresented: Binding(
            get: { rollbackTarget != nil },
            set: { if !$0 { rollbackTarget = nil } }
        ), titleVisibility: .visible) {
            Button("执行回滚命令", role: .destructive) {
                if let run = rollbackTarget {
                    Task {
                        await store.deployment.rollback(runID: run.id, mode: mode)
                        runs = store.deployment.history(projectID: project.id)
                    }
                }
                rollbackTarget = nil
            }
            Button("取消", role: .cancel) { rollbackTarget = nil }
        } message: {
            Text("回滚默认需要人工确认。若项目未配置回滚命令，将提示人工恢复备份，不会伪称已回滚。")
        }
    }
}

private struct OpsDeploymentEditorSheet: View {
    @ObservedObject var store: OpsCenterStore
    @ObservedObject var appState: AppState
    let existing: OpsDeploymentProject?

    @Environment(\.dismiss) private var dismiss
    @State private var draft = OpsDeploymentDraft()
    @State private var errorText: String?
    @State private var rebindConfirmed = false
    /// 默认只显示脱敏预览；用户显式确认后才展示/编辑原始命令。
    @State private var revealCommands = false

    private var sshSessions: [SessionConfig] {
        appState.store.sessions.filter { $0.proto == .ssh }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(existing == nil ? "新建部署项目" : "编辑部署项目")
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                TermFlowIconButton(systemImage: "xmark", size: .compact, help: "关闭") { dismiss() }
            }
            .padding(12)
            Rectangle().fill(TermFlowPalette.divider).frame(height: 1)
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    OpsFormRow("名称") { TermFlowTextField("例如：Web 前端", text: $draft.name) }
                    OpsFormRow("服务器") {
                        Menu {
                            ForEach(sshSessions) { config in
                                Button(config.displayName) {
                                    draft.configID = config.id
                                    draft.configName = config.displayName
                                }
                            }
                        } label: {
                            TermFlowMenuLabel(title: draft.configName.isEmpty ? "选择 SSH 服务器" : draft.configName)
                        }
                        .menuStyle(.button).menuIndicator(.hidden).buttonStyle(.plain)
                    }
                    OpsFormRow("版本") { TermFlowTextField("v1.0.0", text: $draft.version) }
                    OpsFormRow("目标路径") { TermFlowTextField("/srv/app", text: $draft.targetPath, monospaced: true) }
                    Toggle(isOn: $revealCommands) {
                        Text("显示原始命令（可能包含密码、Token 或连接串）")
                            .font(.system(size: 10))
                    }
                    .toggleStyle(.checkbox)
                    commandField("部署前检查（只读）", text: $draft.precheckCommand)
                    commandField("配置差异（只读）", text: $draft.diffCommand)
                    commandField("部署前备份（变更）", text: $draft.backupCommand)
                    commandField("部署命令（变更）", text: $draft.deployCommand)
                    commandField("部署后健康检查（只读）", text: $draft.healthCommand)
                    commandField("回滚命令（变更）", text: $draft.rollbackCommand)
                    if let existing, let configID = draft.configID, configID != existing.configID {
                        Toggle(isOn: $rebindConfirmed) {
                            Text("我确认将部署目标改为 \(draft.configName)，并重新绑定服务器身份")
                                .font(.system(size: 10))
                        }
                        .toggleStyle(.checkbox)
                    }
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
                Spacer()
                TermFlowSecondaryButton("取消") { dismiss() }
                TermFlowPrimaryButton("保存") { save() }
            }
            .padding(10)
        }
        .frame(width: 520, height: 600)
        .background(TermFlowPalette.panelBackground)
        .onAppear(perform: load)
    }

    private func commandField(_ title: String, text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.system(size: 9))
                .foregroundStyle(TermFlowPalette.textTertiary)
            ZStack(alignment: .topLeading) {
                TextEditor(text: text)
                    .font(.system(size: 10, design: .monospaced))
                    .scrollContentBackground(.hidden)
                    .padding(5)
                    .opacity(revealCommands ? 1 : 0)
                    .allowsHitTesting(revealCommands)
                if !revealCommands {
                    // 默认只展示脱敏预览，避免在 UI 中直接暴露命令里的凭据。
                    ScrollView {
                        Text(text.wrappedValue.isEmpty
                             ? "（未配置）"
                             : OpsCommandVault.maskedPreview(text.wrappedValue))
                            .font(.system(size: 10, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(5)
                    }
                }
            }
            .frame(height: 54)
            .background(RoundedRectangle(cornerRadius: 7).fill(TermFlowPalette.controlBackground))
            .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(TermFlowPalette.divider))
        }
    }

    private func load() {
        guard let existing else { return }
        draft = OpsDeploymentDraft(project: existing)
        if existing.commandsUnavailable {
            errorText = existing.commandVaultError ?? "部署命令不可用，已阻止执行与保存"
        }
    }

    private func save() {
        guard let configID = draft.configID else {
            errorText = "请选择目标服务器"
            return
        }
        if var existing {
            existing.name = draft.name
            existing.version = draft.version
            existing.configID = configID
            existing.configName = draft.configName
            existing.targetPath = draft.targetPath
            existing.precheckCommand = draft.precheckCommand
            existing.diffCommand = draft.diffCommand
            existing.backupCommand = draft.backupCommand
            existing.deployCommand = draft.deployCommand
            existing.healthCommand = draft.healthCommand
            existing.rollbackCommand = draft.rollbackCommand
            if let error = store.deployment.save(existing, rebindConfirmed: rebindConfirmed) {
                errorText = error
                return
            }
        } else {
            guard var project = store.deployment.createProject(name: draft.name, configID: configID) else {
                errorText = store.deployment.lastError ?? "创建失败"
                return
            }
            project.version = draft.version
            project.targetPath = draft.targetPath
            project.precheckCommand = draft.precheckCommand
            project.diffCommand = draft.diffCommand
            project.backupCommand = draft.backupCommand
            project.deployCommand = draft.deployCommand
            project.healthCommand = draft.healthCommand
            project.rollbackCommand = draft.rollbackCommand
            _ = store.deployment.save(project)
        }
        dismiss()
    }
}

struct OpsDeploymentDraft {
    var name = ""
    var configID: UUID?
    var configName = ""
    var version = "v1.0.0"
    var targetPath = ""
    var precheckCommand = ""
    var diffCommand = ""
    var backupCommand = ""
    var deployCommand = ""
    var healthCommand = ""
    var rollbackCommand = ""

    init() {}

    init(project: OpsDeploymentProject) {
        name = project.name
        configID = project.configID
        configName = project.configName
        version = project.version
        targetPath = project.targetPath
        precheckCommand = project.precheckCommand
        diffCommand = project.diffCommand
        backupCommand = project.backupCommand
        deployCommand = project.deployCommand
        healthCommand = project.healthCommand
        rollbackCommand = project.rollbackCommand
    }
}

// MARK: - 审批横幅（自动化 / 部署共用）

struct OpsApprovalBanner: View {
    @ObservedObject var store: OpsCenterStore

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 5) {
                Image(systemName: "shield.lefthalf.filled")
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.statusWarn)
                Text("待批准操作（\(store.runtime.pendingApprovals.count)）")
                    .font(.system(size: 10, weight: .semibold))
                Spacer()
            }
            ForEach(store.runtime.pendingApprovals) { request in
                VStack(alignment: .leading, spacing: 3) {
                    Text("\(request.targetName) · \(request.title)")
                        .font(.system(size: 10, weight: .medium))
                    Text(request.commandText)
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundStyle(TermFlowPalette.textSecondary)
                        .lineLimit(3)
                    Text("风险：\(request.risk.label) · \(request.level.label)")
                        .font(.system(size: 8))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                    HStack(spacing: 6) {
                        TermFlowPrimaryButton("批准", systemImage: "checkmark") {
                            store.runtime.approve(requestID: request.id)
                        }
                        TermFlowSecondaryButton("拒绝", systemImage: "xmark") {
                            store.runtime.reject(requestID: request.id)
                        }
                    }
                    .controlSize(.small)
                }
                .padding(6)
                .background(RoundedRectangle(cornerRadius: 6).fill(TermFlowPalette.cardBackground))
            }
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 7).fill(TermFlowPalette.panelSubBackground))
        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(TermFlowPalette.statusWarn.opacity(0.5)))
    }
}

// MARK: - 表单行

struct OpsFormRow<Content: View>: View {
    let title: String
    @ViewBuilder let content: () -> Content

    init(_ title: String, @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self.content = content
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.system(size: 9))
                .foregroundStyle(TermFlowPalette.textTertiary)
            content()
        }
    }
}
