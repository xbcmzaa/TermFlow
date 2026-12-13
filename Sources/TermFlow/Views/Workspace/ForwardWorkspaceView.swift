import SwiftUI

/// 端口转发工作台（TF-OPS-01 Phase 4）
/// 交互按「会话」页模型：左侧多选列表，右侧多视图主工作区（可同时打开多条规则）。
/// 规则持久化在仓储；-L / -R / -D 的运行状态由 TunnelManager 聚合展示。
struct ForwardWorkspaceView: View {

    @ObservedObject var manager: TunnelManager
    @ObservedObject var store: SessionStore
    /// 凭据库：`-D` 的 SOCKS5 密码凭据从这里选取（TF-OPS-WORKBENCH-02 §7.4）。
    @ObservedObject var keyStore: WorkbenchKeyStore

    @State private var isBatchMode = false
    @State private var batchSelection: Set<UUID> = []
    @State private var openTabs: [UUID] = []
    @State private var activeID: UUID?
    @State private var editor: EditorTarget?
    @State private var pendingDelete: PendingDelete?

    private struct EditorTarget: Identifiable {
        let id = UUID()
        let rule: OpsForwardRule?
    }

    private struct PendingDelete: Identifiable {
        let id = UUID()
        let title: String
        let message: String
        let action: () throws -> Void
    }

    var body: some View {
        VStack(spacing: 0) {
            WorkbenchSplitLayout {
                sidebar
            } detail: {
                workspace
            }
            footer
        }
        .sheet(item: $editor) { target in
            ForwardEditorSheet(manager: manager, store: store, keyStore: keyStore, rule: target.rule,
                               onClose: { editor = nil })
        }
        .confirmationDialog(pendingDelete?.title ?? "删除",
                            isPresented: Binding(get: { pendingDelete != nil },
                                                 set: { if !$0 { pendingDelete = nil } }),
                            presenting: pendingDelete) { pending in
            Button("删除", role: .destructive) {
                do { try pending.action() } catch { manager.lastError = error.localizedDescription }
                pendingDelete = nil
            }
            Button("取消", role: .cancel) { pendingDelete = nil }
        } message: { pending in
            Text(pending.message)
        }
    }

    // MARK: - 左侧列表

    private var sidebar: some View {
        VStack(spacing: 0) {
            WorkbenchSidebarHeader(
                title: "端口转发",
                subtitle: "本地 -L · 远程 -R · 动态 -D",
                addHelp: "新建转发规则",
                onAdd: { editor = EditorTarget(rule: nil) },
                batchMode: isBatchMode,
                batchHelp: isBatchMode ? "退出批量选择" : "批量选择规则",
                onToggleBatch: {
                    isBatchMode.toggle()
                    if !isBatchMode { batchSelection.removeAll() }
                }
            )

            if let error = manager.lastError {
                banner(error)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 8)
            }

            if isBatchMode {
                WorkbenchSelectionBar(
                    selectedCount: batchSelection.count,
                    allSelected: allVisibleSelected,
                    actionTitle: "批量删除",
                    onToggleAll: toggleSelectAll,
                    onClear: { batchSelection.removeAll() },
                    onAction: requestBatchDelete
                )
            }

            ScrollView {
                LazyVStack(spacing: 4) {
                    ruleList
                }
                .padding(.horizontal, 8)
                .padding(.bottom, 12)
            }
        }
    }

    private var sortedRules: [OpsForwardRule] {
        manager.rules.sorted(by: { $0.createdAt < $1.createdAt })
    }

    @ViewBuilder
    private var ruleList: some View {
        if manager.rules.isEmpty {
            VStack(spacing: 6) {
                Image(systemName: "arrow.left.arrow.right")
                    .font(.system(size: 18, weight: .light))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                Text("还没有转发规则")
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textTertiary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 28)
        } else {
            ForEach(sortedRules) { rule in
                ruleRow(rule)
            }
        }
    }

    private func ruleRow(_ rule: OpsForwardRule) -> some View {
        let state = manager.state(for: rule)
        let checked = batchSelection.contains(rule.id)
        let isSelected = isBatchMode ? checked : activeID == rule.id
        return WorkbenchListRow(isSelected: isSelected, action: {
            if isBatchMode { toggleSelection(rule.id) } else { activate(rule.id) }
        }) {
            HStack(spacing: 7) {
                if isBatchMode { WorkbenchRowCheckbox(isChecked: checked) }
                Text(rule.kind.shortBadge)
                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                    .padding(.horizontal, 5).padding(.vertical, 2)
                    .background(Capsule().fill(TermFlowPalette.accent.opacity(0.14)))
                    .foregroundStyle(TermFlowPalette.accent)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 5) {
                        Text(rule.name.isEmpty ? "未命名规则" : rule.name)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(TermFlowPalette.textPrimary)
                            .lineLimit(1)
                        if !rule.enabled {
                            Image(systemName: "pause.circle")
                                .font(.system(size: 8))
                                .foregroundStyle(TermFlowPalette.statusWarn)
                        }
                    }
                    Text(summary(for: rule))
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                        .lineLimit(1)
                }
                Spacer(minLength: 2)
                statusDot(state: state, enabled: rule.enabled)
            }
        }
        .contextMenu {
            Button("编辑") { editor = EditorTarget(rule: rule) }
            Button("删除", role: .destructive) { requestDelete(rule) }
        }
    }

    // MARK: - 右侧多视图主工作区

    private var workspace: some View {
        VStack(spacing: 0) {
            if !openTabs.isEmpty {
                WorkbenchTabBar(tabs: openTabs.map(tabItem),
                                active: $activeID,
                                onClose: closeTab)
            }
            if let rule = manager.rules.first(where: { $0.id == activeID }) {
                ruleDetail(rule)
            } else if activeID != nil {
                WorkbenchDetailPlaceholder(icon: "questionmark.folder",
                                           title: "规则已不存在",
                                           message: "该转发规则可能已被删除，请从左侧重新选择。")
            } else {
                WorkbenchDetailPlaceholder(icon: "arrow.left.arrow.right",
                                           title: "选择或新建一条规则",
                                           message: "单击左侧规则在此打开；可同时打开多条规则，用顶部标签切换与关闭。")
            }
        }
    }

    private func tabItem(for id: UUID) -> WorkbenchTabItem<UUID> {
        let rule = manager.rules.first { $0.id == id }
        return WorkbenchTabItem(id: id,
                                title: rule.flatMap { $0.name.isEmpty ? nil : $0.name } ?? "未命名规则",
                                icon: "arrow.left.arrow.right")
    }

    private func ruleDetail(_ rule: OpsForwardRule) -> some View {
        let state = manager.state(for: rule)
        let listening = state?.listening == true
        let hostName = sessionName(for: rule)
        return VStack(spacing: 0) {
            WorkbenchDetailHeader(icon: "arrow.left.arrow.right",
                                  title: rule.name.isEmpty ? "未命名规则" : rule.name,
                                  subtitle: "\(rule.kind.label) · \(hostName)") {
                HStack(spacing: 8) {
                    if listening {
                        Button("停止") { manager.stop(rule) }
                            .buttonStyle(TermFlowPageButtonStyle(kind: .standard))
                    } else {
                        Button("启动") { Task { await manager.start(rule) } }
                            .buttonStyle(TermFlowPageButtonStyle(kind: .primary))
                            .disabled(!rule.enabled)
                    }
                    Button("编辑") { editor = EditorTarget(rule: rule) }
                        .buttonStyle(TermFlowPageButtonStyle(kind: .standard))
                    TermFlowIconButton(systemImage: "trash", size: .compact, role: .destructive,
                                       help: "删除规则") {
                        requestDelete(rule)
                    }
                }
            }
            Rectangle().fill(TermFlowPalette.divider).frame(height: 1)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if let message = state?.message, !message.isEmpty {
                        detailWarning([message])
                    }
                    detailGroup("转发规则") {
                        WorkbenchDetailRow(label: "类型", value: rule.kind.label)
                        WorkbenchDetailRow(label: "监听地址", value: listenEndpoint(for: rule),
                                           isMonospaced: true)
                        if rule.kind.requiresRemoteEndpoint {
                            WorkbenchDetailRow(label: "目标地址", value: targetEndpoint(for: rule),
                                               isMonospaced: true)
                        }
                    }
                    detailGroup("运行状态") {
                        WorkbenchDetailRow(label: "状态", value: statusText(rule: rule, state: state))
                        WorkbenchDetailRow(label: "活动连接",
                                           value: "\(state?.activeConnections ?? 0)")
                        if rule.kind == .remote, let bound = state?.boundPort {
                            WorkbenchDetailRow(label: "远端绑定端口", value: "\(bound)")
                        }
                        WorkbenchDetailRow(label: "所属会话", value: hostName)
                    }
                    detailGroup("选项") {
                        WorkbenchDetailRow(label: "启用", value: rule.enabled ? "是" : "否")
                        WorkbenchDetailRow(label: "启动时自动启动", value: rule.autoStart ? "是" : "否")
                        WorkbenchDetailRow(label: "断线自动恢复", value: rule.autoResume ? "是" : "否")
                    }
                }
                .padding(18)
            }
        }
    }

    // MARK: - 选中与多视图

    private var allVisibleSelected: Bool {
        let ids = sortedRules.map(\.id)
        return !ids.isEmpty && ids.allSatisfy { batchSelection.contains($0) }
    }

    private func toggleSelectAll() {
        let ids = sortedRules.map(\.id)
        if ids.allSatisfy({ batchSelection.contains($0) }) {
            batchSelection.subtract(ids)
        } else {
            batchSelection.formUnion(ids)
        }
    }

    private func toggleSelection(_ id: UUID) {
        if batchSelection.contains(id) {
            batchSelection.remove(id)
        } else {
            batchSelection.insert(id)
        }
    }

    private func activate(_ id: UUID) {
        var open = openTabs
        var active = activeID
        WorkbenchTabs.open(id, in: &open, active: &active)
        openTabs = open
        activeID = active
    }

    private func closeTab(_ id: UUID) {
        var open = openTabs
        var active = activeID
        WorkbenchTabs.close(id, in: &open, active: &active)
        openTabs = open
        activeID = active
    }

    // MARK: - 组件

    private func detailGroup<Content: View>(_ title: String,
                                            @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(title.uppercased())
                .font(.system(size: 9, weight: .semibold))
                .tracking(0.6)
                .foregroundStyle(TermFlowPalette.textTertiary)
            content()
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10).fill(TermFlowPalette.cardBackground))
        .overlay(RoundedRectangle(cornerRadius: 10)
            .strokeBorder(TermFlowPalette.textTertiary.opacity(0.10)))
    }

    private func detailWarning(_ messages: [String]) -> some View {
        HStack(alignment: .top, spacing: 7) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 10))
            Text(messages.joined(separator: "；")).font(.system(size: 10))
            Spacer(minLength: 0)
        }
        .foregroundStyle(TermFlowPalette.statusWarn)
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8)
            .fill(TermFlowPalette.statusWarn.opacity(0.10)))
    }

    private var footer: some View {
        HStack(spacing: 6) {
            Image(systemName: "info.circle")
                .font(.system(size: 9))
            Text("自动启动的规则在 App 启动后尝试连接；开启自动恢复的规则会在断线后重试。")
                .font(.system(size: 10))
            Spacer()
        }
        .foregroundStyle(TermFlowPalette.textTertiary)
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
        .background(TermFlowPalette.panelSubBackground.opacity(0.6))
    }

    private func statusDot(state: TunnelSession.ForwardState?, enabled: Bool) -> some View {
        let color: Color
        if !enabled {
            color = TermFlowPalette.textTertiary
        } else if state?.listening == true {
            color = TermFlowPalette.statusOK
        } else {
            color = TermFlowPalette.statusWarn
        }
        return Circle()
            .fill(color)
            .frame(width: 6, height: 6)
            .help(statusText(rule: nil, state: state))
    }

    private func statusText(rule: OpsForwardRule?, state: TunnelSession.ForwardState?) -> String {
        let listening = state?.listening == true
        if let rule, !rule.enabled { return "已禁用" }
        guard listening else { return "未运行" }
        let connections = state?.activeConnections ?? 0
        if let rule, rule.kind == .remote, let bound = state?.boundPort {
            return "监听 \(displayHost(rule.remoteHost)):\(bound) · \(connections) 个连接"
        }
        return "监听中 · \(connections) 个连接"
    }

    private func listenEndpoint(for rule: OpsForwardRule) -> String {
        switch rule.kind {
        case .local, .dynamic:
            return "\(displayHost(rule.localHost)):\(rule.localPort)"
        case .remote:
            return "\(rule.remoteHost):\(rule.remotePort)"
        }
    }

    private func targetEndpoint(for rule: OpsForwardRule) -> String {
        switch rule.kind {
        case .local:
            return "\(rule.remoteHost):\(rule.remotePort)"
        case .remote:
            return "\(displayHost(rule.localHost)):\(rule.localPort)"
        case .dynamic:
            return "SOCKS5"
        }
    }

    private func summary(for rule: OpsForwardRule) -> String {
        switch rule.kind {
        case .local:
            return "\(displayHost(rule.localHost)):\(rule.localPort) → \(rule.remoteHost):\(rule.remotePort)"
        case .remote:
            return "远端 \(rule.remoteHost):\(rule.remotePort) → 本地 \(displayHost(rule.localHost)):\(rule.localPort)"
        case .dynamic:
            return "SOCKS5 \(displayHost(rule.localHost)):\(rule.localPort)"
        }
    }

    private func sessionName(for rule: OpsForwardRule) -> String {
        store.sessions.first { $0.id == rule.sessionID }?.displayName ?? "会话已删除"
    }

    /// 与 TunnelSession 的绑定口径一致：空地址实际绑定 127.0.0.1。
    private func displayHost(_ raw: String) -> String {
        let host = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return host.isEmpty ? "127.0.0.1" : host
    }

    private func banner(_ message: String) -> some View {
        HStack(spacing: 7) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 10))
            Text(message).font(.system(size: 10)).lineLimit(2)
            Spacer(minLength: 4)
            Button { manager.lastError = nil } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9))
                    .termFlowIconHover(tint: TermFlowPalette.statusWarn, cornerRadius: 3)
            }
            .buttonStyle(.plain)
            .help("关闭错误提示")
        }
        .foregroundStyle(TermFlowPalette.statusWarn)
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: 8)
            .fill(TermFlowPalette.statusWarn.opacity(0.10)))
    }

    private func requestDelete(_ rule: OpsForwardRule) {
        let id = rule.id
        pendingDelete = PendingDelete(
            title: "删除转发规则「\(rule.name)」？",
            message: "运行中的转发会先停止；此操作不可撤销。",
            action: {
                try manager.delete(rule)
                closeTab(id)
            }
        )
    }

    private func requestBatchDelete() {
        let ids = batchSelection
        guard !ids.isEmpty else { return }
        let targets = manager.rules.filter { ids.contains($0.id) }
        pendingDelete = PendingDelete(
            title: "删除选中的 \(targets.count) 条规则？",
            message: "运行中的转发会先停止；此操作不可撤销。",
            action: {
                var failed = 0
                for rule in targets {
                    do {
                        try manager.delete(rule)
                        closeTab(rule.id)
                    } catch {
                        failed += 1
                    }
                }
                batchSelection.removeAll()
                if failed > 0 {
                    manager.lastError = "\(failed) 条规则删除失败"
                }
            }
        )
    }
}

private extension OpsForwardKind {
    var shortBadge: String {
        switch self {
        case .local: return "-L"
        case .remote: return "-R"
        case .dynamic: return "-D"
        }
    }
}

// MARK: - 规则编辑

private struct ForwardEditorSheet: View {
    @ObservedObject var manager: TunnelManager
    @ObservedObject var store: SessionStore
    @ObservedObject var keyStore: WorkbenchKeyStore
    let rule: OpsForwardRule?
    let onClose: () -> Void

    @State private var sessionID: UUID?
    @State private var kind: OpsForwardKind = .local
    @State private var name = ""
    @State private var localHost = "127.0.0.1"
    @State private var localPort = ""
    @State private var remoteHost = ""
    @State private var remotePort = ""
    @State private var autoStart = false
    @State private var autoResume = false
    @State private var enabled = true
    @State private var confirmExposure = false
    @State private var socksAuthEnabled = false
    @State private var socksUsername = ""
    @State private var socksCredentialID: UUID?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(rule == nil ? "新建转发规则" : "编辑转发规则")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(TermFlowPalette.textPrimary)

            field("所属 SSH 会话") {
                Picker("", selection: $sessionID) {
                    Text("选择会话").tag(UUID?.none)
                    ForEach(store.sessions.filter { $0.proto == .ssh }) { config in
                        Text(config.displayName).tag(UUID?.some(config.id))
                    }
                }
                .labelsHidden()
            }

            field("类型") {
                TermFlowStandardSegmentedPicker(
                    segments: OpsForwardKind.allCases.map { kind in
                        TermFlowSegment(item: kind,
                                        title: kind.label,
                                        systemImage: {
                                                 switch kind {
                                                 case .local: return "arrow.right.to.line"
                                                 case .remote: return "arrow.left.to.line"
                                                 case .dynamic: return "arrow.triangle.2.circlepath"
                                                 }
                                             }())
                    },
                    selection: $kind)
            }

            field("名称") {
                TermFlowTextField("例如：本地 PostgreSQL", text: $name)
            }

            switch kind {
            case .local:
                endpointRow(title: "本地监听", host: $localHost, port: $localPort)
                endpointRow(title: "远端目标", host: $remoteHost, port: $remotePort)
            case .remote:
                endpointRow(title: "远端监听", host: $remoteHost, port: $remotePort)
                endpointRow(title: "本地目标", host: $localHost, port: $localPort)
            case .dynamic:
                endpointRow(title: "SOCKS5 监听", host: $localHost, port: $localPort)
                Toggle("启用 SOCKS5 用户名密码认证", isOn: $socksAuthEnabled)
                if socksAuthEnabled {
                    field("用户名") {
                        TermFlowTextField("SOCKS5 用户名", text: $socksUsername)
                    }
                    field("密码凭据") {
                        Picker("", selection: $socksCredentialID) {
                            Text("选择凭据").tag(UUID?.none)
                            ForEach(keyStore.credentials.filter { $0.kind == .proxyPassword }) { credential in
                                Text(credential.name).tag(UUID?.some(credential.id))
                            }
                        }
                        .labelsHidden()
                    }
                    if keyStore.credentials.filter({ $0.kind == .proxyPassword }).isEmpty {
                        Text("还没有「代理认证」类凭据，请先在钥匙串中新建。")
                            .font(.system(size: 10))
                            .foregroundStyle(TermFlowPalette.statusWarn)
                    }
                }
                Text(socksAuthEnabled
                     ? "客户端必须提供正确的用户名与密码才能使用该 SOCKS5 代理。"
                     : "未启用认证时只允许绑定 127.0.0.1；对局域网开放必须启用认证。")
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textTertiary)
            }

            Toggle("启用", isOn: $enabled)
            Toggle("应用启动时自动启动", isOn: $autoStart)
            Toggle("断线后自动恢复", isOn: $autoResume)

            if let issues = validationIssues, !issues.isEmpty {
                Text(issues.joined(separator: "；"))
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.statusWarn)
            }

            HStack {
                Spacer()
                Button("取消", action: onClose)
                    .buttonStyle(TermFlowPageButtonStyle(kind: .standard))
                Button("保存") { attemptSave() }
                    .buttonStyle(TermFlowPageButtonStyle(kind: .primary))
                    .keyboardShortcut(.defaultAction)
                    .disabled(!isValid)
            }
        }
        .padding(20)
        .frame(width: 500)
        .onAppear(perform: load)
        .alert("将 SOCKS5 暴露到本机之外？", isPresented: $confirmExposure) {
            Button("取消", role: .cancel) {}
            Button("仍然保存", role: .destructive) { save() }
        } message: {
            Text(socksAuthEnabled
                 ? "绑定 \(localHost) 后，同一网络内持有账号密码的客户端都可以通过这条 SSH 连接访问内网资源。"
                 : "当前未启用 SOCKS5 认证。绑定 \(localHost) 后，同一网络内的任何设备都可以无认证使用你的 SSH 连接。")
        }
    }

    private var draft: OpsForwardRule {
        var value = rule ?? OpsForwardRule(sessionID: sessionID ?? UUID())
        value.sessionID = sessionID ?? value.sessionID
        value.kind = kind
        value.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        value.localHost = localHost.trimmingCharacters(in: .whitespacesAndNewlines)
        value.localPort = Int(localPort.trimmingCharacters(in: .whitespaces)) ?? 0
        value.remoteHost = remoteHost.trimmingCharacters(in: .whitespacesAndNewlines)
        value.remotePort = Int(remotePort.trimmingCharacters(in: .whitespaces)) ?? 0
        value.autoStart = autoStart
        value.autoResume = autoResume
        value.enabled = enabled
        if kind == .dynamic {
            value.socksAuthEnabled = socksAuthEnabled
            value.socksUsername = socksAuthEnabled
                ? socksUsername.trimmingCharacters(in: .whitespacesAndNewlines)
                : ""
            value.socksCredentialID = socksAuthEnabled ? socksCredentialID : nil
        } else {
            value.socksAuthEnabled = false
            value.socksUsername = ""
            value.socksCredentialID = nil
        }
        return value
    }

    private var validationIssues: [String]? {
        var issues = draft.validationIssues()
        if sessionID == nil { issues.insert("请选择所属 SSH 会话", at: 0) }
        return issues
    }

    private var isValid: Bool { validationIssues?.isEmpty == true }

    private func load() {
        guard let rule else {
            sessionID = store.sessions.first { $0.proto == .ssh }?.id
            return
        }
        sessionID = rule.sessionID
        kind = rule.kind
        name = rule.name
        localHost = rule.localHost
        localPort = String(rule.localPort)
        remoteHost = rule.remoteHost
        remotePort = String(rule.remotePort)
        autoStart = rule.autoStart
        autoResume = rule.autoResume
        enabled = rule.enabled
        socksAuthEnabled = rule.socksAuthEnabled
        socksUsername = rule.socksUsername
        socksCredentialID = rule.socksCredentialID
    }

    private func attemptSave() {
        // -D 且监听地址不是本机回环：必须二次确认，明确告知暴露后果（有认证 / 无认证话术不同）。
        if kind == .dynamic, exposesNonLoopback {
            confirmExposure = true
        } else {
            save()
        }
    }

    private var exposesNonLoopback: Bool {
        let host = localHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !host.isEmpty else { return false }
        return host != "127.0.0.1" && host != "::1" && host != "localhost"
    }

    private func save() {
        do {
            try manager.save(draft)
            onClose()
        } catch {
            manager.lastError = error.localizedDescription
        }
    }

    private func endpointRow(title: String, host: Binding<String>, port: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(TermFlowPalette.textSecondary)
            HStack(spacing: 10) {
                TermFlowTextField("127.0.0.1", text: host, width: 220)
                TermFlowTextField("端口", text: port, width: 90)
            }
        }
    }

    private func field<Content: View>(_ label: String,
                                      @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(label)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(TermFlowPalette.textSecondary)
            content()
        }
    }
}
