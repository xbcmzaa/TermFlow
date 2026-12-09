import SwiftUI

// MARK: - 设置 › AI 助手 › 安全策略（Phase 9C）
//
// 只做权限收紧：allow 只表示「不额外收紧」，不会让只读模式执行变更，也不会取消高风险确认。
// 规则保存在 schema v18 的 ai_security_policy，由 AIExecutionGateway 每次执行前读取，
// 与聊天通道、Phase 8 后台自动化共用同一条执行入口。

struct AISecurityPolicySettingsPane: View {
    private enum StatusFilter: String, CaseIterable, Identifiable {
        case all = "全部"
        case enabled = "已启用"
        case disabled = "已停用"

        var id: String { rawValue }
    }

    @ObservedObject private var store = AISecurityPolicyStore.shared
    @State private var servers: [AIServerRef] = []
    @State private var search = ""
    @State private var status: StatusFilter = .all
    @State private var editing: AISecurityPolicy?
    @State private var isCreating = false
    @State private var pendingToggle: (policy: AISecurityPolicy, enable: Bool)?
    @State private var pendingDelete: AISecurityPolicy?
    @State private var hitsPolicy: AISecurityPolicy?
    @State private var statusMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            priorityCard
            HStack(spacing: 8) {
                TermFlowSearchField("搜索策略名称、匹配内容…", text: $search)
                SettingsPopup(items: StatusFilter.allCases,
                              selection: $status,
                              width: 108) { $0.rawValue }
                Spacer(minLength: 0)
                Button {
                    isCreating = true
                    editing = AISecurityPolicy(name: "", scope: .global,
                                               category: .command, action: .deny)
                } label: {
                    Label("新建策略", systemImage: "plus")
                }
                .buttonStyle(TermFlowPageButtonStyle(kind: .primary))
                .clickableCursor()
            }
            if let failure = store.loadFailure {
                Label(failure, systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 10.5))
                    .foregroundStyle(TermFlowPalette.statusWarn)
            }
            policyList
            noteCard
        }
        .onAppear {
            servers = AISecurityDirectory.servers()
            #if DEBUG
            // 调试：TERMFLOW_SETTINGS_POLICY_EDIT=1 直接打开编辑器（截图核对用）
            if ProcessInfo.processInfo.environment["TERMFLOW_SETTINGS_POLICY_EDIT"] == "1" {
                isCreating = true
                editing = AISecurityPolicy(name: "", scope: .global,
                                           category: .command, action: .deny)
            }
            #endif
        }
        .sheet(isPresented: Binding(
            get: { editing != nil },
            set: { if !$0 { editing = nil; isCreating = false } }
        )) {
            if let policy = editing {
                AISecurityPolicyEditor(policy: policy,
                                       isNew: isCreating,
                                       servers: servers,
                                       existing: store.policies,
                                       onSave: { saved in
                                           let ok = isCreating ? store.add(saved) : store.update(saved)
                                           statusMessage = ok ? "策略已保存并立即生效" : "策略保存失败"
                                           editing = nil
                                           isCreating = false
                                       },
                                       onCancel: {
                                           editing = nil
                                           isCreating = false
                                       })
            }
        }
        .alert("停用安全策略？", isPresented: Binding(
            get: { pendingToggle != nil && pendingToggle?.enable == false },
            set: { if !$0 { pendingToggle = nil } }
        )) {
            Button("取消", role: .cancel) { pendingToggle = nil }
            Button("停用", role: .destructive) { applyToggle() }
        } message: {
            Text(pendingToggleWarning)
        }
        .alert("删除安全策略？", isPresented: Binding(
            get: { pendingDelete != nil },
            set: { if !$0 { pendingDelete = nil } }
        )) {
            Button("取消", role: .cancel) { pendingDelete = nil }
            Button("删除", role: .destructive) {
                if let policy = pendingDelete {
                    statusMessage = store.remove(id: policy.id) ? "策略已删除" : "删除策略失败"
                }
                pendingDelete = nil
            }
        } message: {
            Text("「\(pendingDelete?.name ?? "")」删除后立即失效，且无法恢复。所有变更会写入安全审计。")
        }
        .sheet(item: $hitsPolicy) { policy in
            AISecurityPolicyHitsSheet(policy: policy,
                                      serverNames: Dictionary(uniqueKeysWithValues: servers.map { ($0.id, $0.displayName) }))
        }
    }

    private var pendingToggleWarning: String {
        guard let pending = pendingToggle else { return "" }
        if pending.policy.action == .allow {
            return "「\(pending.policy.name)」是允许规则。停用不会解除模式限制，但会移除这条策略记录。"
        }
        return "「\(pending.policy.name)」当前为「\(pending.policy.action.label)」。停用会立即降低防护强度，之后同类操作将按执行模式判定。"
    }

    private var priorityCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "shield.lefthalf.filled")
                    .foregroundStyle(TermFlowPalette.accent)
                Text("安全策略")
                    .font(.system(size: 12.5, weight: .semibold))
                Spacer()
                Text("\(store.policies.filter(\.enabled).count) 条启用")
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textTertiary)
            }
            Text("固定优先级：系统强制安全边界 → 拒绝 → 需要审批 → 允许。\n「允许」只表示不额外收紧，不会放宽只读模式、高风险确认与 sudo 授权。")
                .font(.system(size: 10.5))
                .foregroundStyle(TermFlowPalette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            if let statusMessage {
                Label(statusMessage, systemImage: "info.circle")
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.statusOK)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12).fill(TermFlowPalette.panelBackground))
    }

    @ViewBuilder
    private var policyList: some View {
        let filtered = filteredPolicies
        if filtered.isEmpty {
            VStack(spacing: 10) {
                Image(systemName: "shield.slash")
                    .font(.system(size: 24, weight: .light))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                Text(store.policies.isEmpty
                     ? "还没有自定义安全策略。未配置时按执行模式与系统安全边界判定。"
                     : "没有符合筛选条件的策略。")
                    .font(.system(size: 12))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 40)
            .background(RoundedRectangle(cornerRadius: 12).fill(TermFlowPalette.panelBackground))
        } else {
            VStack(spacing: 0) {
                ForEach(filtered) { policy in
                    policyRow(policy)
                    if policy.id != filtered.last?.id {
                        SecurityPaneDivider()
                    }
                }
            }
            .background(RoundedRectangle(cornerRadius: 12).fill(TermFlowPalette.panelBackground))
        }
    }

    private func policyRow(_ policy: AISecurityPolicy) -> some View {
        let conflict = conflicts(for: policy)
        let orphan = isOrphan(policy)
        return HStack(alignment: .top, spacing: 12) {
            Toggle("", isOn: Binding(
                get: { policy.enabled },
                set: { newValue in
                    if newValue {
                        _ = store.setEnabled(true, id: policy.id)
                    } else {
                        pendingToggle = (policy, false)
                    }
                }
            ))
            .toggleStyle(.switch)
            .controlSize(.mini)
            .labelsHidden()
            .padding(.top, 2)

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(policy.name.isEmpty ? "未命名策略" : policy.name)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(policy.enabled
                                         ? TermFlowPalette.textPrimary
                                         : TermFlowPalette.textTertiary)
                    actionBadge(policy.action)
                    if !policy.isConfigurationValid {
                        badge("配置无效", color: TermFlowPalette.statusError)
                    }
                    if conflict != nil {
                        badge("与更强规则重叠", color: TermFlowPalette.statusWarn)
                    }
                    if orphan {
                        badge("作用范围已不存在", color: TermFlowPalette.statusWarn)
                    }
                }
                Text(displaySummary(policy))
                    .font(.system(size: 10.5))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                    .lineLimit(2)
                if let conflict {
                    Text("冲突提示：\(conflict) 规则更强，最终按「\(conflictAction(policy))」执行。")
                        .font(.system(size: 9.5))
                        .foregroundStyle(TermFlowPalette.statusWarn)
                }
                if orphan {
                    Text("分组或服务器已不存在：本规则不会匹配任何新操作，请编辑或删除。")
                        .font(.system(size: 9.5))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                }
            }

            Spacer(minLength: 8)

            Button {
                hitsPolicy = policy
            } label: {
                Text("命中记录")
                    .font(.system(size: 10))
            }
            .buttonStyle(.plain)
            .foregroundStyle(TermFlowPalette.accent)
            .clickableCursor()

            TermFlowIconButton(systemImage: "square.and.pencil", size: .compact, help: "编辑策略") {
                isCreating = false
                editing = policy
            }
            TermFlowIconButton(systemImage: "trash", size: .compact,
                               role: .destructive, help: "删除策略") {
                pendingDelete = policy
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .opacity(policy.enabled ? 1 : 0.65)
    }

    private var noteCard: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("作用范围说明")
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(TermFlowPalette.textSecondary)
            Text("全局规则适用于所有服务器；分组规则绑定稳定的分组 ID：重命名分组不会丢失策略，删除后同名重建会得到新 ID，旧规则不会误套用到新分组；单机规则绑定稳定的配置 ID，不使用会话显示名。")
                .font(.system(size: 10))
                .foregroundStyle(TermFlowPalette.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
            Text("当前不提供「网络访问」与「文件删除」类别：应用没有对应的执行工具，避免展示无法真正拦截的配置。")
                .font(.system(size: 10))
                .foregroundStyle(TermFlowPalette.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 2)
    }

    // MARK: 数据

    private var filteredPolicies: [AISecurityPolicy] {
        let term = search.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return store.policies.filter { policy in
            switch status {
            case .all: break
            case .enabled: guard policy.enabled else { return false }
            case .disabled: guard !policy.enabled else { return false }
            }
            guard !term.isEmpty else { return true }
            return policy.name.lowercased().contains(term)
                || policy.matchValue.lowercased().contains(term)
                || policy.category.label.lowercased().contains(term)
                || policy.scopeValue.lowercased().contains(term)
        }
    }

    /// 列表展示用：分组/单机规则显示名称，但匹配仍使用稳定 ID
    private func displaySummary(_ policy: AISecurityPolicy) -> String {
        let groups = AISecurityDirectory.groups(from: servers)
        var parts: [String] = []
        switch policy.scope {
        case .global:
            parts.append(policy.scope.label)
        case .group:
            let name = groups.first { $0.id == policy.scopeValue }?.name
                ?? "已删除的分组（\(policy.scopeValue.prefix(8))）"
            parts.append("\(policy.scope.label) · \(name)")
        case .server:
            let name = servers.first { $0.id.uuidString == policy.scopeValue }?.displayName
                ?? "已删除的服务器（\(policy.scopeValue.prefix(8))）"
            parts.append("\(policy.scope.label) · \(name)")
        }
        parts.append(policy.category.label)
        parts.append(policy.action.label)
        if policy.matchKind != .any {
            parts.append("\(policy.matchKind.label):\(policy.matchValue)")
        }
        return parts.joined(separator: " · ")
    }

    private func isOrphan(_ policy: AISecurityPolicy) -> Bool {
        switch policy.scope {
        case .global: return false
        case .group:
            return !AISecurityDirectory.groups(from: servers).contains { $0.id == policy.scopeValue }
        case .server: return !servers.contains { $0.id.uuidString == policy.scopeValue }
        }
    }

    /// 同范围重叠且动作更强的规则（只用于解释，不改变判定）
    private func conflicts(for policy: AISecurityPolicy) -> String? {
        store.policies.first {
            $0.id != policy.id && $0.enabled && $0.category == policy.category
                && $0.action.strength > policy.action.strength
                && scopeOverlaps($0, policy)
        }?.name
    }

    private func conflictAction(_ policy: AISecurityPolicy) -> String {
        store.policies.first {
            $0.id != policy.id && $0.enabled && $0.category == policy.category
                && $0.action.strength > policy.action.strength
                && scopeOverlaps($0, policy)
        }?.action.label ?? policy.action.label
    }

    private func scopeOverlaps(_ a: AISecurityPolicy, _ b: AISecurityPolicy) -> Bool {
        if a.scope == .global || b.scope == .global { return true }
        return a.scope == b.scope && a.scopeValue == b.scopeValue
    }

    private func applyToggle() {
        guard let pending = pendingToggle else { return }
        _ = store.setEnabled(pending.enable, id: pending.policy.id)
        pendingToggle = nil
    }

    private func actionBadge(_ action: AISecurityPolicyAction) -> some View {
        let color: Color = {
            switch action {
            case .allow: return TermFlowPalette.statusOK
            case .approval: return TermFlowPalette.statusWarn
            case .deny: return TermFlowPalette.statusError
            }
        }()
        return badge(action.label, color: color)
    }

    private func badge(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.system(size: 9, weight: .medium))
            .foregroundStyle(color)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Capsule().fill(color.opacity(0.12)))
    }
}

// MARK: - 编辑器

private struct AISecurityPolicyEditor: View {
    @State var policy: AISecurityPolicy
    let isNew: Bool
    let servers: [AIServerRef]
    let existing: [AISecurityPolicy]
    let onSave: (AISecurityPolicy) -> Void
    let onCancel: () -> Void

    @State private var showDowngradeConfirm = false

    private var groups: [AIGroupRef] { AISecurityDirectory.groups(from: servers) }
    private var original: AISecurityPolicy? {
        existing.first { $0.id == policy.id }
    }
    private var isDowngrade: Bool {
        guard let original, !isNew else {
            // 新建策略没有「降级」概念，但新建 allow 也不会放宽
            return false
        }
        if original.action.strength > policy.action.strength { return true }
        if original.enabled && !policy.enabled
            && original.action != .allow { return true }
        return false
    }

    private var pathPrefixAllowed: Bool {
        policy.category == .fileRead || policy.category == .fileWrite
    }

    private var validationMessage: String? {
        if policy.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "请填写策略名称"
        }
        if policy.scope == .group && policy.scopeValue.isEmpty { return "请选择服务器分组" }
        if policy.scope == .server && policy.scopeValue.isEmpty { return "请选择服务器" }
        if policy.matchKind != .any
            && policy.matchValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return policy.matchKind == .commandRegex ? "请填写命令正则" : "请填写路径前缀"
        }
        if policy.matchKind == .commandRegex && !policy.isRegexValid {
            return "正则表达式无法解析，请修正后再保存"
        }
        return nil
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(isNew ? "新建安全策略" : "编辑安全策略")
                    .font(.system(size: 15, weight: .semibold))
                Spacer()
                TermFlowIconButton(systemImage: "xmark", size: .regular, help: "关闭") { onCancel() }
            }
            .padding(.horizontal, 20)
            .frame(height: 56)
            SecurityPaneDivider()

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    formGroup {
                        formRow("策略名称") {
                            TermFlowTextField("例如：禁止数据库目录删除", text: $policy.name)
                        }
                        formRow("作用范围") {
                            TermFlowStandardSegmentedPicker(
                                segments: AISecurityPolicyScope.allCases.map {
                                    TermFlowSegment(item: $0,
                                                    title: $0.label,
                                                    systemImage: scopeIcon($0))
                                },
                                selection: $policy.scope)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        if policy.scope == .group {
                            formRow("服务器分组") {
                                SettingsPopup(items: groups.map(\.id),
                                              selection: $policy.scopeValue,
                                              width: 220) { id in
                                    groups.first { $0.id == id }?.name ?? "—"
                                }
                                    .disabled(groups.isEmpty)
                            }
                            if groups.isEmpty {
                                formHint("当前没有可用的服务器分组")
                            }
                        }
                        if policy.scope == .server {
                            formRow("服务器") {
                                SettingsPopup(items: servers.map(\.id),
                                              selection: Binding(
                                                get: { UUID(uuidString: policy.scopeValue) ?? servers.first?.id ?? UUID() },
                                                set: { policy.scopeValue = $0.uuidString }
                                              ),
                                              width: 240) { id in
                                    servers.first { $0.id == id }?.displayName ?? "—"
                                }
                            }
                        }
                    }

                    formGroup {
                        formRow("操作类别") {
                            SettingsPopup(items: AISecurityPolicyCategory.enforceable,
                                          selection: $policy.category,
                                          width: 180) { $0.label }
                        }
                        formRow("匹配方式") {
                            TermFlowStandardSegmentedPicker(
                                segments: availableMatchKinds.map {
                                    TermFlowSegment(item: $0,
                                                    title: $0.label,
                                                    systemImage: matchIcon($0))
                                },
                                selection: $policy.matchKind)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        if policy.matchKind != .any {
                            formRow(policy.matchKind == .commandRegex ? "命令正则" : "路径前缀") {
                                TermFlowTextField(policy.matchKind == .commandRegex
                                                  ? "例如：^\\s*(rm|mkfs)\\b"
                                                  : "例如：/var/lib/mysql",
                                                  text: $policy.matchValue,
                                                  monospaced: true)
                            }
                            formHint(policy.matchKind == .commandRegex
                                     ? "使用 ICU 正则，对实际执行命令匹配；非法正则不会保存。"
                                     : "对文件读取/写入工具的规范化路径做前缀匹配。")
                        }
                        formRow("处置动作") {
                            TermFlowStandardSegmentedPicker(
                                segments: AISecurityPolicyAction.allCases.map {
                                    TermFlowSegment(item: $0,
                                                    title: $0.label,
                                                    systemImage: $0.systemImage)
                                },
                                selection: $policy.action)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        formHint(actionHint)
                    }

                    if let validationMessage {
                        Label(validationMessage, systemImage: "exclamationmark.triangle.fill")
                            .font(.system(size: 10.5))
                            .foregroundStyle(TermFlowPalette.statusError)
                    }

                    if isDowngrade {
                        Label("本次修改会降低防护强度，保存前需要二次确认。", systemImage: "exclamationmark.shield")
                            .font(.system(size: 10.5))
                            .foregroundStyle(TermFlowPalette.statusWarn)
                    }

                    conflictView
                }
                .padding(20)
            }

            SecurityPaneDivider()
            HStack {
                Text(isNew ? "保存后立即生效，并写入安全审计。" : "修改后立即生效；已批准但未执行的操作会因策略变化而失效。")
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                Spacer()
                TermFlowSecondaryButton("取消") { onCancel() }
                TermFlowPrimaryButton(isNew ? "创建" : "保存") {
                    if isDowngrade {
                        showDowngradeConfirm = true
                    } else {
                        onSave(policy)
                    }
                }
                .disabled(validationMessage != nil)
                .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 20)
            .frame(height: 58)
        }
        .frame(width: 640, height: 640)
        .background(TermFlowPalette.panelBackground)
        .onChange(of: policy.scope) { _, newValue in
            switch newValue {
            case .global:
                policy.scopeValue = ""
            case .group:
                if policy.scopeValue.isEmpty { policy.scopeValue = groups.first?.id ?? "" }
            case .server:
                if policy.scopeValue.isEmpty {
                    policy.scopeValue = servers.first?.id.uuidString ?? ""
                }
            }
        }
        .onChange(of: policy.category) { _, newValue in
            if newValue != .fileRead && newValue != .fileWrite
                && policy.matchKind == .pathPrefix {
                policy.matchKind = .any
                policy.matchValue = ""
            }
        }
        .alert("降低防护强度？", isPresented: $showDowngradeConfirm) {
            Button("取消", role: .cancel) {}
            Button("仍然保存", role: .destructive) { onSave(policy) }
        } message: {
            Text("此修改会把「\(original?.action.label ?? "")」调整为「\(policy.action.label)」，或停用一条收紧规则。降低防护的变更同样会写入安全审计。")
        }
    }

    private var availableMatchKinds: [AISecurityPolicyMatchKind] {
        pathPrefixAllowed
            ? AISecurityPolicyMatchKind.allCases
            : [.any, .commandRegex]
    }

    private func scopeIcon(_ scope: AISecurityPolicyScope) -> String {
        switch scope {
        case .global: return "globe"
        case .group: return "square.stack.3d.up"
        case .server: return "server.rack"
        }
    }

    private func matchIcon(_ kind: AISecurityPolicyMatchKind) -> String {
        switch kind {
        case .any: return "square.grid.2x2"
        case .commandRegex: return "terminal"
        case .pathPrefix: return "folder"
        }
    }

    private var actionHint: String {
        switch policy.action {
        case .deny:
            return "命中后直接阻止执行；不受执行模式影响，旧审批也不能绕过。"
        case .approval:
            return "命中后要求逐条审批；不会自动批准高风险或 sudo 操作。"
        case .allow:
            return "不额外收紧，也不会放宽只读模式、高风险确认与 sudo 授权。"
        }
    }

    private var conflictView: some View {
        let matches = existing.filter {
            $0.id != policy.id && $0.enabled && $0.category == policy.category
                && overlap($0, policy)
        }
        return Group {
            if !matches.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("可能重叠的策略")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(TermFlowPalette.textSecondary)
                    ForEach(matches) { other in
                        Text("「\(other.name)」\(other.action.label) · \(other.summary)")
                            .font(.system(size: 10))
                            .foregroundStyle(TermFlowPalette.textTertiary)
                    }
                    Text("最终按 拒绝 > 需要审批 > 允许 解析；范围冲突时任一拒绝都会生效。")
                        .font(.system(size: 9.5))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 8).fill(TermFlowPalette.segmentTrack))
            }
        }
    }

    private func overlap(_ a: AISecurityPolicy, _ b: AISecurityPolicy) -> Bool {
        if a.scope == .global || b.scope == .global { return true }
        return a.scope == b.scope && a.scopeValue == b.scopeValue
    }

    private func formGroup<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            content()
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10).fill(TermFlowPalette.cardBackground))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(TermFlowPalette.divider))
    }

    private func formRow<Trailing: View>(_ title: String,
                                         @ViewBuilder trailing: () -> Trailing) -> some View {
        HStack(alignment: .center, spacing: 14) {
            Text(title)
                .font(.system(size: 11.5))
                .foregroundStyle(TermFlowPalette.textSecondary)
                .frame(width: 78, alignment: .leading)
            trailing()
        }
    }

    private func formHint(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 10))
            .foregroundStyle(TermFlowPalette.textTertiary)
            .padding(.leading, 92)
            .fixedSize(horizontal: false, vertical: true)
    }
}

// MARK: - 命中记录

private struct AISecurityPolicyHitsSheet: View {
    let policy: AISecurityPolicy
    let serverNames: [UUID: String]
    @Environment(\.dismiss) private var dismiss
    @State private var events: [AISecurityAuditEvent] = []

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("策略命中记录")
                        .font(.system(size: 15, weight: .semibold))
                    Text("\(policy.name) · \(policy.action.label)")
                        .font(.system(size: 10.5))
                        .foregroundStyle(TermFlowPalette.textSecondary)
                }
                Spacer()
                TermFlowIconButton(systemImage: "xmark", size: .regular, help: "关闭") { dismiss() }
            }
            .padding(.horizontal, 20)
            .frame(height: 56)
            SecurityPaneDivider()

            if events.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "tray")
                        .font(.system(size: 22, weight: .light))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                    Text("还没有该策略的命中记录。")
                        .font(.system(size: 11.5))
                        .foregroundStyle(TermFlowPalette.textSecondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(events) { event in
                            HStack(spacing: 10) {
                                Text(event.timestamp.formatted(date: .numeric, time: .standard))
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(TermFlowPalette.textTertiary)
                                    .frame(width: 138, alignment: .leading)
                                Text(event.type.label)
                                    .font(.system(size: 10.5))
                                    .frame(width: 110, alignment: .leading)
                                Text(serverNames[event.targetConfigID ?? UUID()] ?? "—")
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(TermFlowPalette.textSecondary)
                                Spacer()
                                Text(event.result.isEmpty ? event.policyDecision : event.result)
                                    .font(.system(size: 10))
                                    .foregroundStyle(TermFlowPalette.textSecondary)
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 8)
                            SecurityPaneDivider()
                        }
                    }
                }
            }
        }
        .frame(width: 600, height: 420)
        .background(TermFlowPalette.panelBackground)
        .onAppear {
            if let repository = AISecurityAuditLog.shared.sharedRepository {
                events = (try? repository.events(policyID: policy.id, limit: 100)) ?? []
            }
        }
    }
}

private struct SecurityPaneDivider: View {
    var body: some View {
        Rectangle()
            .fill(TermFlowPalette.divider)
            .frame(height: 1)
    }
}
