import SwiftUI

// MARK: - 会话内工具入口（TF-OPS-WORKBENCH-02 §8.2 / §7.4）
//
// 入口绑定当前 SSH 会话：监控状态、端口转发、代理、钥匙串身份、主机关联笔记。
// 不复制侧栏导航，也不把完整笔记编辑器塞进终端画面：这里只做轻量列表与入口，
// 编辑在独立 sheet 中完成。

extension Notification.Name {
    /// 切换到主工作台的某个一级导航（object = RailItem.rawValue）。
    static let termFlowOpenWorkspaceRail = Notification.Name("termFlowOpenWorkspaceRail")
}

struct SessionToolsButton: View {
    @ObservedObject var appState: AppState
    let config: SessionConfig

    @State private var showing = false

    var body: some View {
        Button {
            showing.toggle()
        } label: {
            Image(systemName: "wrench.and.screwdriver")
                .font(.system(size: 11))
                .frame(width: 22, height: 22)
                .termFlowIconHover(isActive: showing, cornerRadius: 4)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .clickableCursor()
        .help("会话工具：监控 / 端口转发 / 代理 / 身份 / 关联笔记")
        .popover(isPresented: $showing, arrowEdge: .bottom) {
            SessionToolsPopover(appState: appState, configID: config.id,
                                onClose: { showing = false })
        }
    }
}

struct SessionToolsPopover: View {
    @ObservedObject var appState: AppState
    /// 订阅隧道与笔记的独立发布源（AppState 不会转发它们的 objectWillChange）
    @ObservedObject var tunnels: TunnelManager
    @ObservedObject var notes: NotesStore
    let configID: UUID
    let onClose: () -> Void

    @State private var noteQuery = ""
    @State private var editorNote: OpsNote?
    @State private var creatingNote = false
    @State private var errorText: String?

    init(appState: AppState, configID: UUID, onClose: @escaping () -> Void) {
        _appState = ObservedObject(wrappedValue: appState)
        _tunnels = ObservedObject(wrappedValue: appState.tunnels)
        _notes = ObservedObject(wrappedValue: appState.notes)
        self.configID = configID
        self.onClose = onClose
    }

    private var config: SessionConfig? {
        appState.store.sessions.first { $0.id == configID }
    }

    private var identity: OpsIdentity? {
        guard let id = config?.identityID else { return nil }
        return appState.keychain.identities.first { $0.id == id }
    }

    private var proxyProfile: OpsProxyProfile? {
        guard let id = config?.proxyProfileID else { return nil }
        return appState.keychain.proxyProfiles.first { $0.id == id }
    }

    private var forwardRules: [OpsForwardRule] {
        tunnels.rules(for: configID)
    }

    private var linkedNotes: [OpsNote] {
        notes.notes(linkedTo: configID)
    }

    private var visibleNotes: [OpsNote] {
        let trimmed = noteQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return linkedNotes }
        return notes.search(trimmed)
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().overlay(TermFlowPalette.divider)
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if let config {
                        overviewSection(config)
                        monitorSection(config)
                        forwardSection
                        proxySection(config)
                        identitySection
                        notesSection
                    } else {
                        Text("会话配置已被删除。")
                            .font(.system(size: 11))
                            .foregroundStyle(TermFlowPalette.textSecondary)
                            .padding(16)
                    }
                }
                .padding(14)
            }
        }
        .frame(width: 380, height: 520)
        .background(TermFlowPalette.windowBackground)
        .sheet(isPresented: $creatingNote) {
            NoteQuickEditorSheet(appState: appState, configID: configID,
                                 note: nil, onDone: { creatingNote = false })
        }
        .sheet(item: $editorNote) { note in
            NoteQuickEditorSheet(appState: appState, configID: configID,
                                 note: note, onDone: { editorNote = nil })
        }
        .alert("会话工具", isPresented: Binding(
            get: { errorText != nil },
            set: { if !$0 { errorText = nil } }
        )) {
            Button("知道了", role: .cancel) { errorText = nil }
        } message: {
            Text(errorText ?? "")
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: "wrench.and.screwdriver")
                .font(.system(size: 13))
                .foregroundStyle(TermFlowPalette.accent)
            VStack(alignment: .leading, spacing: 1) {
                Text("会话工具")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(TermFlowPalette.textPrimary)
                Text(config?.name.isEmpty == false ? (config?.name ?? "") : (config?.host ?? ""))
                    .font(.system(size: 9))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                    .lineLimit(1)
            }
            Spacer()
            TermFlowIconButton(systemImage: "xmark", help: "关闭") { onClose() }
        }
        .padding(.horizontal, 14)
        .frame(height: 44)
    }

    // MARK: - 概览

    private func overviewSection(_ config: SessionConfig) -> some View {
        section("会话", icon: "server.rack") {
            infoRow("协议", config.proto.label)
            infoRow("地址", "\(config.username)@\(config.host):\(String(config.port))")
            if !config.group.isEmpty {
                infoRow("分组", config.group)
            }
        }
    }

    // MARK: - 监控

    @ViewBuilder
    private func monitorSection(_ config: SessionConfig) -> some View {
        section("实时监控", icon: "waveform.path.ecg") {
            if let entry = appState.monitor.entry(for: config.id) {
                SessionMonitorSummary(entry: entry)
            } else {
                Text("该会话暂未建立监控采集连接。")
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textTertiary)
            }
            HStack(spacing: 6) {
                Button("打开监控面板") {
                    appState.rightSidebar.userShow(.monitor)
                    onClose()
                }
                .buttonStyle(TermFlowPageButtonStyle(kind: .standard))
                .controlSize(.small)
                .clickableCursor()
                Spacer()
            }
        }
    }

    // MARK: - 端口转发

    private var forwardSection: some View {
        section("端口转发", icon: "arrow.left.and.right.circle") {
            if forwardRules.isEmpty {
                Text("该会话还没有转发规则。")
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textTertiary)
            } else {
                ForEach(forwardRules) { rule in
                    forwardRow(rule)
                }
            }
            HStack {
                Button("管理端口转发") {
                    NotificationCenter.default.post(name: .termFlowOpenWorkspaceRail,
                                                    object: RailItem.forward.rawValue)
                    onClose()
                }
                .buttonStyle(TermFlowPageButtonStyle(kind: .standard))
                .controlSize(.small)
                .clickableCursor()
                Spacer()
            }
        }
    }

    private func forwardRow(_ rule: OpsForwardRule) -> some View {
        let state = tunnels.state(for: rule)
        let running = state?.listening == true
        return HStack(spacing: 6) {
            Circle()
                .fill(running ? TermFlowPalette.statusOK
                      : (state?.message == nil ? TermFlowPalette.textTertiary : TermFlowPalette.statusError))
                .frame(width: 5, height: 5)
            VStack(alignment: .leading, spacing: 1) {
                Text(rule.name.isEmpty ? rule.kind.label : rule.name)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(TermFlowPalette.textPrimary)
                    .lineLimit(1)
                Text(forwardEndpoint(rule))
                    .font(.system(size: 8.5, design: .monospaced))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                    .lineLimit(1)
                if let message = state?.message {
                    Text(message)
                        .font(.system(size: 8))
                        .foregroundStyle(TermFlowPalette.statusError)
                        .lineLimit(2)
                }
            }
            Spacer(minLength: 4)
            Button(running ? "停止" : "启动") {
                if running {
                    tunnels.stop(rule)
                } else {
                    Task { await tunnels.start(rule) }
                }
            }
            .buttonStyle(TermFlowPageButtonStyle(kind: .standard))
            .controlSize(.mini)
            .clickableCursor()
        }
    }

    private func forwardEndpoint(_ rule: OpsForwardRule) -> String {
        let listen = "\(rule.localHost):\(String(rule.localPort))"
        switch rule.kind {
        case .dynamic: return "\(listen) → SOCKS5"
        case .local: return "\(listen) → \(rule.remoteHost):\(String(rule.remotePort))"
        case .remote: return "远端 \(rule.remoteHost):\(String(rule.remotePort)) → \(listen)"
        }
    }

    // MARK: - 代理

    private func proxySection(_ config: SessionConfig) -> some View {
        section("代理", icon: "network.badge.shield.half.filled") {
            switch config.proxyMode {
            case .direct:
                infoRow("模式", "直连")
            case .profile:
                if let profile = proxyProfile {
                    infoRow("配置", "\(profile.name) · \(profile.kind.label)")
                    infoRow("状态", profile.enabled ? "已启用" : "已禁用（连接会明确报错）")
                    if !profile.validationIssues().isEmpty {
                        Text("配置不完整：\(profile.validationIssues().joined(separator: "；"))")
                            .font(.system(size: 9))
                            .foregroundStyle(TermFlowPalette.statusWarn)
                    }
                } else {
                    Text("引用的代理配置已不存在，连接会明确报错。")
                        .font(.system(size: 9))
                        .foregroundStyle(TermFlowPalette.statusError)
                }
            }
            HStack {
                Button("管理代理") {
                    NotificationCenter.default.post(name: .termFlowOpenWorkspaceRail,
                                                    object: RailItem.proxy.rawValue)
                    onClose()
                }
                .buttonStyle(TermFlowPageButtonStyle(kind: .standard))
                .controlSize(.small)
                .clickableCursor()
                Spacer()
            }
        }
    }

    // MARK: - 身份

    private var identitySection: some View {
        section("钥匙串身份", icon: "key.fill") {
            if let identity {
                infoRow("名称", identity.name)
                infoRow("认证", identity.authLabel)
                infoRow("用户名", identity.username)
            } else {
                Text("该会话未引用钥匙串身份（使用会话自身的密码 / 私钥）。")
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textTertiary)
            }
            HStack {
                Button("打开钥匙串") {
                    NotificationCenter.default.post(name: .termFlowOpenWorkspaceRail,
                                                    object: RailItem.keychain.rawValue)
                    onClose()
                }
                .buttonStyle(TermFlowPageButtonStyle(kind: .standard))
                .controlSize(.small)
                .clickableCursor()
                Spacer()
            }
        }
    }

    // MARK: - 笔记

    private var notesSection: some View {
        section("关联笔记", icon: "note.text") {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 9))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                TextField("搜索标题 / 正文 / 分组 / 标签", text: $noteQuery)
                    .textFieldStyle(.plain)
                    .font(.system(size: 10))
                if !noteQuery.isEmpty {
                    Button {
                        noteQuery = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 9))
                            .foregroundStyle(TermFlowPalette.textTertiary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 7)
            .frame(height: 26)
            .background(TermFlowPalette.panelSubBackground.opacity(0.6))
            .clipShape(RoundedRectangle(cornerRadius: 6))

            if visibleNotes.isEmpty {
                Text(noteQuery.isEmpty ? "该主机还没有关联笔记。" : "没有匹配的笔记。")
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textTertiary)
            } else {
                ForEach(visibleNotes) { note in
                    noteRow(note)
                }
            }

            HStack(spacing: 6) {
                Button("新建并关联") {
                    creatingNote = true
                }
                .buttonStyle(TermFlowPageButtonStyle(kind: .standard))
                .controlSize(.small)
                .clickableCursor()
                Button("全部笔记") {
                    NotificationCenter.default.post(name: .termFlowOpenWorkspaceRail,
                                                    object: RailItem.notes.rawValue)
                    onClose()
                }
                .buttonStyle(TermFlowPageButtonStyle(kind: .standard))
                .controlSize(.small)
                .clickableCursor()
                Spacer()
            }
        }
    }

    private func noteRow(_ note: OpsNote) -> some View {
        let linked = notes.notes(linkedTo: configID).contains { $0.id == note.id }
        return HStack(spacing: 6) {
            Button {
                editorNote = note
            } label: {
                VStack(alignment: .leading, spacing: 1) {
                    Text(note.derivedTitle)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(TermFlowPalette.textPrimary)
                        .lineLimit(1)
                    let tags = notes.tags(noteID: note.id)
                    Text(tags.isEmpty ? (note.group.isEmpty ? "未分组" : note.group)
                                     : tags.joined(separator: " · "))
                        .font(.system(size: 8))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .clickableCursor()

            if !linked {
                Button("关联") {
                    do {
                        try notes.link(noteID: note.id, to: configID)
                    } catch {
                        errorText = "关联笔记失败：\(error.localizedDescription)"
                    }
                }
                .buttonStyle(TermFlowPageButtonStyle(kind: .standard))
                .controlSize(.mini)
                .clickableCursor()
            } else {
                Button {
                    do {
                        try notes.unlink(noteID: note.id, from: configID)
                    } catch {
                        errorText = "取消关联失败：\(error.localizedDescription)"
                    }
                } label: {
                    Image(systemName: "link.badge.plus")
                        .font(.system(size: 10))
                        .foregroundStyle(TermFlowPalette.accent)
                }
                .buttonStyle(.plain)
                .clickableCursor()
                .help("取消与本主机的关联（不会删除笔记）")
            }
        }
        .padding(.vertical, 2)
    }

    // MARK: - 小组件

    private func section<Content: View>(_ title: String,
                                        icon: String,
                                        @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                Text(title)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(TermFlowPalette.textSecondary)
            }
            VStack(alignment: .leading, spacing: 5) {
                content()
            }
        }
    }

    private func infoRow(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label)
                .font(.system(size: 9))
                .foregroundStyle(TermFlowPalette.textTertiary)
                .frame(width: 48, alignment: .leading)
            Text(value)
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(TermFlowPalette.textPrimary)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 0)
        }
    }
}

// MARK: - 监控摘要（观察 entry，随采集刷新）

private struct SessionMonitorSummary: View {
    @ObservedObject var entry: MonitorEntry

    private var live: MonitorSession { entry.session }

    var body: some View {
        let metrics = live.metrics
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 5) {
                Circle().fill(statusColor).frame(width: 5, height: 5)
                Text(statusText)
                    .font(.system(size: 9))
                    .foregroundStyle(statusColor)
                Spacer()
                Text(updatedText)
                    .font(.system(size: 8, design: .monospaced))
                    .foregroundStyle(TermFlowPalette.textTertiary)
            }
            HStack(spacing: 10) {
                metric("CPU", MonitorMetric.cpu.displayText(metrics))
                metric("内存", MonitorMetric.memory.displayText(metrics))
                metric("负载", MonitorMetric.load.displayText(metrics))
            }
        }
    }

    private func metric(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(label)
                .font(.system(size: 8))
                .foregroundStyle(TermFlowPalette.textTertiary)
            Text(value)
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .foregroundStyle(TermFlowPalette.textPrimary)
        }
    }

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

    private var updatedText: String {
        guard let date = live.lastUpdated else { return "无数据" }
        return "更新于 \(date.formatted(date: .omitted, time: .standard))"
    }
}

// MARK: - 轻量笔记编辑（独立 sheet；不占用终端画面）

private struct NoteQuickEditorSheet: View {
    @ObservedObject var appState: AppState
    let configID: UUID
    let note: OpsNote?
    let onDone: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var title: String
    @State private var bodyText: String
    @State private var errorText: String?

    init(appState: AppState, configID: UUID, note: OpsNote?, onDone: @escaping () -> Void) {
        self.appState = appState
        self.configID = configID
        self.note = note
        self.onDone = onDone
        _title = State(initialValue: note?.title ?? "")
        _bodyText = State(initialValue: note?.bodyMarkdown ?? "")
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "note.text")
                    .font(.system(size: 14))
                    .foregroundStyle(TermFlowPalette.accent)
                Text(note == nil ? "新建关联笔记" : "编辑笔记")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(TermFlowPalette.textPrimary)
                Spacer()
                TermFlowIconButton(systemImage: "xmark", help: "关闭") { close() }
            }
            .padding(.horizontal, 18)
            .padding(.top, 14)
            .padding(.bottom, 10)

            Rectangle().fill(TermFlowPalette.divider).frame(height: 1)

            VStack(alignment: .leading, spacing: 10) {
                TextField("标题", text: $title)
                    .textFieldStyle(.roundedBorder)
                TextEditor(text: $bodyText)
                    .font(.system(size: 11, design: .monospaced))
                    .scrollContentBackground(.hidden)
                    .padding(6)
                    .background(TermFlowPalette.panelSubBackground.opacity(0.5))
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6)
                        .strokeBorder(TermFlowPalette.divider))
                if let errorText {
                    Text(errorText)
                        .font(.system(size: 10))
                        .foregroundStyle(TermFlowPalette.statusError)
                }
            }
            .padding(18)

            Rectangle().fill(TermFlowPalette.divider).frame(height: 1)

            HStack(spacing: 10) {
                Spacer()
                Button("取消") { close() }
                    .buttonStyle(TermFlowPageButtonStyle(kind: .standard))
                    .clickableCursor()
                Button("保存") { save() }
                    .buttonStyle(TermFlowPageButtonStyle(kind: .primary))
                    .clickableCursor()
                    .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
        }
        .frame(width: 520, height: 420)
        .background(TermFlowPalette.windowBackground)
    }

    private func close() {
        onDone()
        dismiss()
    }

    private func save() {
        do {
            if var existing = note {
                existing.title = title
                existing.bodyMarkdown = bodyText
                try appState.notes.save(existing)
                try appState.notes.link(noteID: existing.id, to: configID)
            } else {
                let created = try appState.notes.create()
                var value = created
                value.title = title
                value.bodyMarkdown = bodyText
                try appState.notes.save(value)
                try appState.notes.link(noteID: value.id, to: configID)
            }
            close()
        } catch {
            errorText = "保存笔记失败：\(error.localizedDescription)"
        }
    }
}
