import SwiftUI

/// 代理工作台（TF-OPS-01 Phase 3）
/// 交互按「会话」页模型：左侧多选列表，右侧多视图主工作区（可同时打开多个代理）。
/// 管理 SSH HTTP / SOCKS5 / ProxyCommand 代理配置；密码只存本地加密库。
struct ProxyWorkspaceView: View {

    @ObservedObject var store: WorkbenchKeyStore

    @State private var search = ""
    @State private var isBatchMode = false
    @State private var batchSelection: Set<UUID> = []
    @State private var openTabs: [UUID] = []
    @State private var activeID: UUID?
    @State private var editor: EditorTarget?
    @State private var errorMessage: String?
    @State private var pendingDelete: PendingDelete?

    private struct EditorTarget: Identifiable {
        let id = UUID()
        let profile: OpsProxyProfile?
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
            ProxyEditorSheet(store: store,
                             profile: target.profile,
                             onClose: { editor = nil },
                             onError: { errorMessage = $0 })
        }
        .confirmationDialog(pendingDelete?.title ?? "删除",
                            isPresented: Binding(get: { pendingDelete != nil },
                                                 set: { if !$0 { pendingDelete = nil } }),
                            presenting: pendingDelete) { pending in
            Button("删除", role: .destructive) {
                do {
                    try pending.action()
                    errorMessage = nil
                } catch {
                    errorMessage = error.localizedDescription
                }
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
                title: "代理",
                subtitle: "HTTP · SOCKS5 · ProxyCommand",
                addHelp: "新建代理",
                onAdd: { editor = EditorTarget(profile: nil) },
                batchMode: isBatchMode,
                batchHelp: isBatchMode ? "退出批量选择" : "批量选择代理",
                onToggleBatch: {
                    isBatchMode.toggle()
                    if !isBatchMode { batchSelection.removeAll() }
                }
            )

            WorkbenchSearchField(text: $search, placeholder: "搜索代理")
                .padding(.horizontal, 12)
                .padding(.bottom, 8)

            if let errorMessage {
                errorBanner(errorMessage)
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
                    proxyList
                }
                .padding(.horizontal, 8)
                .padding(.bottom, 12)
            }
        }
    }

    private var filteredProfiles: [OpsProxyProfile] {
        store.proxyProfiles.filter { matches($0.name, $0.host, $0.command) }
    }

    @ViewBuilder
    private var proxyList: some View {
        let items = filteredProfiles
        if items.isEmpty {
            VStack(spacing: 6) {
                Image(systemName: "network.badge.shield.half.filled")
                    .font(.system(size: 18, weight: .light))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                Text(search.isEmpty ? "还没有代理配置" : "没有匹配的代理")
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textTertiary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 28)
        } else {
            ForEach(items) { profile in
                proxyRow(profile)
            }
        }
    }

    private func proxyRow(_ profile: OpsProxyProfile) -> some View {
        let refs = store.proxyReferenceCount(id: profile.id)
        let checked = batchSelection.contains(profile.id)
        let isSelected = isBatchMode ? checked : activeID == profile.id
        return WorkbenchListRow(isSelected: isSelected, action: {
            if isBatchMode { toggleSelection(profile.id) } else { activate(profile.id) }
        }) {
            HStack(spacing: 7) {
                if isBatchMode { WorkbenchRowCheckbox(isChecked: checked) }
                Image(systemName: icon(for: profile.kind))
                    .font(.system(size: 11))
                    .foregroundStyle(TermFlowPalette.accent)
                    .frame(width: 24, height: 24)
                    .background(RoundedRectangle(cornerRadius: 6)
                        .fill(TermFlowPalette.accent.opacity(0.12)))
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 5) {
                        Text(profile.name.isEmpty ? "未命名代理" : profile.name)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(TermFlowPalette.textPrimary)
                            .lineLimit(1)
                        if !profile.enabled {
                            Image(systemName: "pause.circle")
                                .font(.system(size: 8))
                                .foregroundStyle(TermFlowPalette.statusWarn)
                        }
                        if !profile.validationIssues().isEmpty {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.system(size: 8))
                                .foregroundStyle(TermFlowPalette.statusWarn)
                        }
                    }
                    Text("\(profile.kind.label) · \(refs) 个会话")
                        .font(.system(size: 9))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                        .lineLimit(1)
                }
                Spacer(minLength: 2)
            }
        }
        .contextMenu {
            Button("编辑") { editor = EditorTarget(profile: profile) }
            Button("删除", role: .destructive) { requestDelete(profile) }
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
            if let profile = store.proxyProfiles.first(where: { $0.id == activeID }) {
                proxyDetail(profile)
            } else if activeID != nil {
                WorkbenchDetailPlaceholder(icon: "questionmark.folder",
                                           title: "对象已不存在",
                                           message: "该代理可能已被删除，请从左侧重新选择。")
            } else {
                WorkbenchDetailPlaceholder(icon: "network.badge.shield.half.filled",
                                           title: "选择或新建一个代理",
                                           message: "单击左侧代理在此打开；可同时打开多个代理，用顶部标签切换与关闭。")
            }
        }
    }

    private func tabItem(for id: UUID) -> WorkbenchTabItem<UUID> {
        let profile = store.proxyProfiles.first { $0.id == id }
        return WorkbenchTabItem(id: id,
                                title: profile.flatMap { $0.name.isEmpty ? nil : $0.name } ?? "未命名代理",
                                icon: profile.map { icon(for: $0.kind) } ?? "network")
    }

    private func proxyDetail(_ profile: OpsProxyProfile) -> some View {
        let refs = store.proxyReferenceCount(id: profile.id)
        let issues = profile.validationIssues()
        let credentialName = profile.credentialID.flatMap { id in
            store.credentials.first { $0.id == id }?.name
        }
        return VStack(spacing: 0) {
            WorkbenchDetailHeader(icon: icon(for: profile.kind),
                                  title: profile.name.isEmpty ? "未命名代理" : profile.name,
                                  subtitle: "\(profile.kind.label) · \(profile.enabled ? "已启用" : "已禁用")") {
                HStack(spacing: 8) {
                    Button("编辑") { editor = EditorTarget(profile: profile) }
                        .buttonStyle(TermFlowPageButtonStyle(kind: .standard))
                    TermFlowIconButton(systemImage: "trash", size: .compact, role: .destructive,
                                       help: "删除代理") {
                        requestDelete(profile)
                    }
                }
            }
            Rectangle().fill(TermFlowPalette.divider).frame(height: 1)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if !issues.isEmpty {
                        detailWarning(issues)
                    }
                    detailGroup("连接信息") {
                        WorkbenchDetailRow(label: "类型", value: profile.kind.label)
                        WorkbenchDetailRow(label: "地址", value: summary(for: profile),
                                           isMonospaced: profile.kind == .command)
                        if profile.kind.requiresHostPort {
                            WorkbenchDetailRow(label: "用户名",
                                               value: profile.username.isEmpty ? "—" : profile.username)
                            WorkbenchDetailRow(label: "密码凭据", value: credentialName ?? "不使用")
                        }
                    }
                    detailGroup("引用") {
                        WorkbenchDetailRow(label: "会话引用", value: "\(refs) 个")
                        WorkbenchDetailRow(label: "状态", value: profile.enabled ? "已启用" : "已禁用")
                    }
                    detailGroup("时间") {
                        WorkbenchDetailRow(label: "创建于",
                                           value: profile.createdAt.formatted(date: .numeric, time: .shortened))
                        WorkbenchDetailRow(label: "更新于",
                                           value: profile.updatedAt.formatted(date: .numeric, time: .shortened))
                    }
                }
                .padding(18)
            }
        }
    }

    // MARK: - 选中与多视图

    private var allVisibleSelected: Bool {
        let ids = filteredProfiles.map(\.id)
        return !ids.isEmpty && ids.allSatisfy { batchSelection.contains($0) }
    }

    private func toggleSelectAll() {
        let ids = filteredProfiles.map(\.id)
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

    private func detailWarning(_ issues: [String]) -> some View {
        HStack(alignment: .top, spacing: 7) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 10))
            Text(issues.joined(separator: "；")).font(.system(size: 10))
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
            Image(systemName: "lock.fill")
                .font(.system(size: 9))
            Text("代理密码存储于本地加密库；RDP 会话暂不支持代理（引擎无代理通道）。")
                .font(.system(size: 10))
            Spacer()
        }
        .foregroundStyle(TermFlowPalette.textTertiary)
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
        .background(TermFlowPalette.panelSubBackground.opacity(0.6))
    }

    private func icon(for kind: OpsProxyKind) -> String {
        switch kind {
        case .http: return "arrow.triangle.2.circlepath"
        case .socks5: return "network"
        case .command: return "terminal"
        }
    }

    private func summary(for profile: OpsProxyProfile) -> String {
        switch profile.kind {
        case .http, .socks5:
            let auth = profile.username.isEmpty ? "" : " · \(profile.username)"
            return "\(profile.host):\(profile.port)\(auth)"
        case .command:
            return profile.command
        }
    }

    private func errorBanner(_ message: String) -> some View {
        HStack(spacing: 7) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 10))
            Text(message).font(.system(size: 10)).lineLimit(2)
            Spacer(minLength: 4)
            Button {
                errorMessage = nil
            } label: {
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

    private func requestDelete(_ profile: OpsProxyProfile) {
        let refs = store.proxyReferenceCount(id: profile.id)
        let id = profile.id
        pendingDelete = PendingDelete(
            title: "删除代理「\(profile.name)」？",
            message: refs > 0
                ? "仍有 \(refs) 个会话引用该代理，删除会被阻止。请先在会话中解除引用。"
                : "删除后不可撤销；已保存的代理密码不会自动删除（可在凭据中管理）。",
            action: {
                try store.deleteProxyProfile(id: id)
                closeTab(id)
            }
        )
    }

    private func requestBatchDelete() {
        let ids = batchSelection
        guard !ids.isEmpty else { return }
        pendingDelete = PendingDelete(
            title: "删除选中的 \(ids.count) 个代理？",
            message: "被会话引用的代理会删除失败并保留；此操作不可撤销。",
            action: {
                var failed = 0
                for id in ids {
                    do {
                        try store.deleteProxyProfile(id: id)
                        closeTab(id)
                    } catch {
                        failed += 1
                    }
                }
                batchSelection.removeAll()
                if failed > 0 {
                    errorMessage = "\(failed) 个代理删除失败（可能仍被会话引用）"
                }
            }
        )
    }

    private func matches(_ values: String...) -> Bool {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return true }
        return values.contains { $0.localizedCaseInsensitiveContains(query) }
    }
}

// MARK: - 代理编辑

private struct ProxyEditorSheet: View {
    @ObservedObject var store: WorkbenchKeyStore
    let profile: OpsProxyProfile?
    let onClose: () -> Void
    let onError: (String) -> Void

    @State private var name = ""
    @State private var kind: OpsProxyKind = .socks5
    @State private var host = ""
    @State private var port = "1080"
    @State private var username = ""
    @State private var command = ""
    @State private var credentialID: UUID?
    @State private var enabled = true

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(profile == nil ? "新建代理" : "编辑代理")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(TermFlowPalette.textPrimary)

            field("名称") {
                TermFlowTextField("例如：公司 SOCKS5", text: $name)
            }

            field("类型") {
                TermFlowStandardSegmentedPicker(
                    segments: OpsProxyKind.allCases.map { kind in
                        TermFlowSegment(item: kind,
                                        title: kind.label,
                                        systemImage: {
                                                 switch kind {
                                                 case .http: return "globe"
                                                 case .socks5: return "shield.lefthalf.filled"
                                                 case .command: return "terminal"
                                                 }
                                             }())
                    },
                    selection: $kind)
            }

            if kind.requiresHostPort {
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 5) {
                        Text("代理地址").font(.system(size: 10))
                            .foregroundStyle(TermFlowPalette.textSecondary)
                        TermFlowTextField("127.0.0.1", text: $host, width: 200)
                    }
                    VStack(alignment: .leading, spacing: 5) {
                        Text("端口").font(.system(size: 10))
                            .foregroundStyle(TermFlowPalette.textSecondary)
                        TermFlowTextField("1080", text: $port, width: 90)
                    }
                }

                field("用户名（可选）") {
                    TermFlowTextField("代理账号", text: $username)
                }

                field("代理密码凭据（可选）") {
                    Picker("", selection: $credentialID) {
                        Text("不使用密码").tag(UUID?.none)
                        ForEach(store.credentials.filter { $0.kind == .proxyPassword }) { credential in
                            Text(credential.name).tag(UUID?.some(credential.id))
                        }
                    }
                    .labelsHidden()
                }
            } else {
                field("ProxyCommand") {
                    TermFlowTextField("例如：nc %h %p", text: $command, monospaced: true)
                }
                Text("命令经 /bin/sh -c 执行；%h / %p 会替换为目标主机与端口。")
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textTertiary)
            }

            Toggle("启用（禁用后引用它的会话会明确报错，不会静默直连）", isOn: $enabled)
                .font(.system(size: 11))

            if let issues = validationIssues, !issues.isEmpty {
                Text(issues.joined(separator: "；"))
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.statusWarn)
            }

            HStack {
                Spacer()
                Button("取消", action: onClose)
                    .buttonStyle(TermFlowPageButtonStyle(kind: .standard))
                Button("保存") { save() }
                    .buttonStyle(TermFlowPageButtonStyle(kind: .primary))
                    .keyboardShortcut(.defaultAction)
                    .disabled(!isValid)
            }
        }
        .padding(20)
        .frame(width: 480)
        .onAppear(perform: load)
    }

    private var draft: OpsProxyProfile {
        var value = profile ?? OpsProxyProfile()
        value.name = name
        value.kind = kind
        value.host = host.trimmingCharacters(in: .whitespacesAndNewlines)
        value.port = Int(port.trimmingCharacters(in: .whitespaces)) ?? 0
        value.username = username
        value.command = command
        value.credentialID = kind.requiresHostPort ? credentialID : nil
        value.enabled = enabled
        return value
    }

    private var validationIssues: [String]? {
        draft.validationIssues()
    }

    private var isValid: Bool {
        validationIssues?.isEmpty == true
    }

    private func load() {
        guard let profile else {
            port = "1080"
            return
        }
        name = profile.name
        kind = profile.kind
        host = profile.host
        port = String(profile.port)
        username = profile.username
        command = profile.command
        credentialID = profile.credentialID
        enabled = profile.enabled
    }

    private func save() {
        do {
            _ = try store.saveProxyProfile(draft)
            onClose()
        } catch {
            onError(error.localizedDescription)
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
