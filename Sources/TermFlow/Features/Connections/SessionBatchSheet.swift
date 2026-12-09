import SwiftUI
import AppKit

// MARK: - 批量操作面板（v0.28.63）
// 参照参考稿：批量连接 / 修改凭据 / 批量删除 三个页签，服务器列表可搜索、可勾选，
// 底部显示已选数量与主操作。仅改动会话库与相关连接，不触碰远端文件/服务。

struct SessionBatchSheet: View {
    enum Mode: String, CaseIterable, Identifiable {
        case connect, credentials, delete

        var id: String { rawValue }

        var label: String {
            switch self {
            case .connect: return "批量连接"
            case .credentials: return "修改凭据"
            case .delete: return "批量删除"
            }
        }

        var icon: String {
            switch self {
            case .connect: return "powerplug"
            case .credentials: return "key"
            case .delete: return "trash"
            }
        }
    }

    enum CredentialKind: String, CaseIterable, Identifiable {
        case password = "登录密码"
        case key = "SSH 密钥"

        var id: String { rawValue }
        var icon: String { self == .password ? "lock" : "key" }
    }

    let configs: [SessionConfig]
    @ObservedObject var appState: AppState
    let onClose: () -> Void
    let onFinish: () -> Void

    @State private var mode: Mode = .connect
    @State private var selectedIDs: Set<UUID>
    @State private var query = ""
    @State private var credentialKind: CredentialKind = .password
    @State private var password = ""
    @State private var passwordConfirm = ""
    @State private var revealPassword = false
    @State private var keyPath = "~/.ssh/id_ed25519"
    @State private var confirmDelete = false

    init(configs: [SessionConfig], appState: AppState,
         onClose: @escaping () -> Void, onFinish: @escaping () -> Void,
         initialMode: Mode = .connect) {
        self.configs = configs
        _appState = ObservedObject(wrappedValue: appState)
        self.onClose = onClose
        self.onFinish = onFinish
        _mode = State(initialValue: initialMode)
        // 修改凭据仅对 SSH 生效：初始勾选时排除其他协议（与页签切换逻辑一致）
        let ids = configs
            .filter { initialMode != .credentials || $0.proto == .ssh }
            .map(\.id)
        _selectedIDs = State(initialValue: Set(ids))
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Rectangle().fill(TermFlowPalette.divider).frame(height: 1)
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    TermFlowStandardSegmentedPicker(
                        segments: Mode.allCases.map {
                            TermFlowSegment(item: $0,
                                            title: $0.label,
                                            systemImage: $0.icon,
                                            tint: $0 == .delete
                                                     ? TermFlowPalette.statusError : nil)
                        },
                        selection: $mode)
                    if mode == .credentials { credentialBar }
                    serverCard
                    if mode == .connect {
                        noteText("为所选服务器打开工作区，已连接的话直接复用。")
                    }
                    if mode == .credentials { credentialsForm }
                    if mode == .delete { deleteWarning }
                }
                .padding(18)
            }
            Rectangle().fill(TermFlowPalette.divider).frame(height: 1)
            footer
        }
        .frame(width: 640, height: 660)
        .background(TermFlowPalette.windowBackground)
        .onChange(of: mode) { _, newValue in
            if newValue == .credentials {
                selectedIDs = selectedIDs.filter { id in
                    configs.first(where: { $0.id == id })?.proto == .ssh
                }
            }
        }
    }

    // MARK: - 头部

    private var header: some View {
        HStack(spacing: 10) {
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(TermFlowPalette.accent.opacity(0.14))
                .frame(width: 34, height: 34)
                .overlay(
                    Image(systemName: "square.stack.3d.up")
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(TermFlowPalette.accent)
                )
            Text("批量操作")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(TermFlowPalette.textPrimary)
            Spacer()
            TermFlowIconButton(systemImage: "xmark", help: "关闭") { onClose() }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
    }

    // MARK: - 凭据类型

    private var credentialBar: some View {
        HStack(spacing: 10) {
            TermFlowStandardSegmentedPicker(
                segments: CredentialKind.allCases.map {
                    TermFlowSegment(item: $0,
                                    title: $0.rawValue,
                                    systemImage: $0.icon)
                },
                selection: $credentialKind)
            .frame(width: 250, alignment: .leading)
            Spacer()
            if ineligibleCount > 0 {
                Text("\(ineligibleCount) 项认证方式不适用")
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textTertiary)
            }
        }
    }

    // MARK: - 服务器列表

    private var serverCard: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text("服务器")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(TermFlowPalette.textPrimary)
                Text("已选 \(eligibleSelected.count) / \(configs.count)")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(TermFlowPalette.accent)
                Spacer()
                TermFlowSearchField("搜索服务器", text: $query, width: 180)
            }
            .padding(.horizontal, 12)
            .frame(height: 46)

            Rectangle().fill(TermFlowPalette.divider).frame(height: 1).padding(.leading, 12)

            if filtered.isEmpty {
                Text("没有匹配的会话")
                    .font(.system(size: 11))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                    .frame(maxWidth: .infinity)
                    .frame(height: 120)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(filtered) { config in
                            row(config)
                            if config.id != filtered.last?.id {
                                Rectangle().fill(TermFlowPalette.divider)
                                    .frame(height: 1)
                                    .padding(.leading, 12)
                            }
                        }
                    }
                }
                .frame(maxHeight: 250)
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(TermFlowPalette.panelBackground)
        )
    }

    private func row(_ config: SessionConfig) -> some View {
        let eligible = isEligible(config)
        let checked = selectedIDs.contains(config.id)
        return HStack(spacing: 10) {
            Image(systemName: checked ? "checkmark.square.fill" : "square")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(checked ? TermFlowPalette.accent : TermFlowPalette.textTertiary)
                .frame(width: 18)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(config.displayName)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(eligible ? TermFlowPalette.textPrimary : TermFlowPalette.textTertiary)
                        .lineLimit(1)
                    if mode == .credentials {
                        protocolChip(config)
                    }
                }
                Text(subtitle(config))
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            Text(statusText(config, eligible: eligible))
                .font(.system(size: 11))
                .foregroundStyle(TermFlowPalette.textTertiary)
        }
        .padding(.horizontal, 12)
        .frame(height: 56)
        .background(checked && eligible ? TermFlowPalette.accent.opacity(0.06) : Color.clear)
        .contentShape(Rectangle())
        .onTapGesture { if eligible { toggle(config) } }
    }

    // MARK: - 修改凭据表单

    @ViewBuilder
    private var credentialsForm: some View {
        if credentialKind == .password {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: 12) {
                    VStack(alignment: .leading, spacing: 5) {
                        fieldLabel("新登录密码")
                        passwordInput("输入统一的登录密码", text: $password, withEye: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    VStack(alignment: .leading, spacing: 5) {
                        fieldLabel("确认登录密码")
                        passwordInput("再次输入登录密码", text: $passwordConfirm, withEye: false)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                if !passwordConfirm.isEmpty && password != passwordConfirm {
                    Text("两次输入的密码不一致")
                        .font(.system(size: 10))
                        .foregroundStyle(TermFlowPalette.statusError)
                }
                noteText("仅更新所选 SSH 会话保存的密码；当前连接在下次重连时生效。SSH Agent 会话无需在此保存密码。")
            }
        } else {
            VStack(alignment: .leading, spacing: 8) {
                fieldLabel("SSH 私钥")
                HStack(spacing: 8) {
                    plainField("~/.ssh/id_ed25519", text: $keyPath, mono: true)
                    Button("选择…") { chooseKey() }
                        .buttonStyle(TermFlowPageButtonStyle(kind: .standard))
                        .controlSize(.large)
                        .clickableCursor()
                }
                noteText("将所选 SSH 会话切换为密钥认证（不改动密码库中的旧密码）。")
            }
        }
    }

    /// 统一输入框（v0.28.63）：30pt 高、白底细边框；密码框的显示按钮内嵌，
    /// 保证左右两个输入框外框宽度一致。
    private func passwordInput(_ placeholder: String, text: Binding<String>, withEye: Bool) -> some View {
        HStack(spacing: 0) {
            Group {
                if revealPassword {
                    TextField(placeholder, text: text)
                } else {
                    SecureField(placeholder, text: text)
                }
            }
            .textFieldStyle(.plain)
            .font(.system(size: 12))
            .padding(.horizontal, 9)

            if withEye {
                Button {
                    revealPassword.toggle()
                } label: {
                    Image(systemName: revealPassword ? "eye.slash" : "eye")
                        .font(.system(size: 11, weight: .medium))
                        .frame(width: 30, height: 30)
                        .termFlowIconHover(cornerRadius: 5)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .clickableCursor()
                .help(revealPassword ? "隐藏密码" : "显示密码")
            }
        }
        .frame(height: 30)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(TermFlowPalette.panelBackground)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(TermFlowPalette.divider)
        )
    }

    private func plainField(_ placeholder: String, text: Binding<String>, mono: Bool = false) -> some View {
        TextField(placeholder, text: text)
            .textFieldStyle(.plain)
            .font(.system(size: 12, design: mono ? .monospaced : .default))
            .padding(.horizontal, 9)
            .frame(height: 30)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(TermFlowPalette.panelBackground)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(TermFlowPalette.divider)
            )
    }

    // MARK: - 删除确认

    private var deleteWarning: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 7) {
                Image(systemName: "trash")
                    .font(.system(size: 13, weight: .medium))
                Text("仅删除本地会话")
                    .font(.system(size: 13, weight: .semibold))
            }
            .foregroundStyle(TermFlowPalette.statusError)
            Text("移除本地配置并关闭相关连接，不影响远程文件。")
                .font(.system(size: 11))
                .foregroundStyle(TermFlowPalette.textSecondary)
            Toggle(isOn: $confirmDelete) {
                Text("确认删除所选本地会话")
                    .font(.system(size: 12))
                    .foregroundStyle(TermFlowPalette.textPrimary)
            }
            .toggleStyle(.checkbox)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(TermFlowPalette.statusError.opacity(0.08))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(TermFlowPalette.statusError.opacity(0.25))
        )
    }

    // MARK: - 底栏

    private var footer: some View {
        HStack(spacing: 10) {
            Text("已选 \(eligibleSelected.count) 个会话")
                .font(.system(size: 11))
                .foregroundStyle(TermFlowPalette.textSecondary)
            Spacer()
            Button("关闭") { onClose() }
                .buttonStyle(TermFlowPageButtonStyle(kind: .standard))
                .controlSize(.large)
                .clickableCursor()
            Button {
                perform()
            } label: {
                Text(primaryTitle)
                    .frame(minWidth: 112)
            }
            .buttonStyle(TermFlowPageButtonStyle(kind: .primary))
            .tint(mode == .delete ? TermFlowPalette.statusError : TermFlowPalette.accent)
            .controlSize(.large)
            .disabled(!canPerform)
            .clickableCursor()
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
    }

    // MARK: - 数据与动作

    private var filtered: [SessionConfig] {
        let keyword = query.trimmingCharacters(in: .whitespaces).lowercased()
        let list = configs.sorted {
            $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending
        }
        guard !keyword.isEmpty else { return list }
        return list.filter {
            $0.displayName.lowercased().contains(keyword)
                || $0.host.lowercased().contains(keyword)
                || $0.username.lowercased().contains(keyword)
        }
    }

    private func isEligible(_ config: SessionConfig) -> Bool {
        mode != .credentials || config.proto == .ssh
    }

    private func isLive(_ config: SessionConfig) -> Bool {
        appState.openTabs.contains { $0.configID == config.id }
    }

    private var eligibleSelected: [SessionConfig] {
        configs.filter { selectedIDs.contains($0.id) && isEligible($0) }
    }

    private var ineligibleCount: Int {
        configs.filter { $0.proto != .ssh }.count
    }

    private func toggle(_ config: SessionConfig) {
        guard isEligible(config) else { return }
        if selectedIDs.contains(config.id) {
            selectedIDs.remove(config.id)
        } else {
            selectedIDs.insert(config.id)
        }
    }

    private func subtitle(_ config: SessionConfig) -> String {
        if config.proto == .serial {
            let path = config.protoSettings.serialPath
            return path.isEmpty ? "串口未配置路径" : path
        }
        let user = config.username.isEmpty ? "—" : config.username
        return "\(user)@\(config.host):\(config.port)"
    }

    private func statusText(_ config: SessionConfig, eligible: Bool) -> String {
        guard eligible else { return "不适用" }
        if mode == .credentials {
            return config.auth == .key ? "密钥认证" : "密码认证"
        }
        return isLive(config) ? "已连接" : "未连接"
    }

    private func protocolChip(_ config: SessionConfig) -> some View {
        Text(config.proto.label)
            .font(.system(size: 9, weight: .medium))
            .foregroundStyle(chipColor(config.proto))
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(Capsule().fill(chipColor(config.proto).opacity(0.12)))
    }

    private func chipColor(_ proto: SessionProtocol) -> Color {
        switch proto {
        case .ssh: return TermFlowPalette.statusOK
        case .rdp: return TermFlowPalette.accent
        case .vnc: return TermFlowPalette.chartPurple
        case .telnet: return TermFlowPalette.statusWarn
        case .serial: return TermFlowPalette.textSecondary
        }
    }

    private var canPerform: Bool {
        guard !eligibleSelected.isEmpty else { return false }
        switch mode {
        case .connect:
            return true
        case .credentials:
            if credentialKind == .password {
                return !password.isEmpty && password == passwordConfirm
            }
            return !keyPath.trimmingCharacters(in: .whitespaces).isEmpty
        case .delete:
            return confirmDelete
        }
    }

    private var primaryTitle: String {
        let count = eligibleSelected.count
        switch mode {
        case .connect: return "连接 \(count) 个会话"
        case .credentials: return "更新凭据 \(count) 个会话"
        case .delete: return "删除本地 \(count) 个会话"
        }
    }

    private func perform() {
        let picked = eligibleSelected
        guard !picked.isEmpty else { return }
        switch mode {
        case .connect:
            appState.connectBatch(picked)
            onFinish()
        case .credentials:
            if credentialKind == .password {
                let secret = password
                let ids = picked.map(\.id)
                Task { @MainActor in
                    for id in ids {
                        try? await appState.secretVault.saveAsync(
                            secret, account: SecretStore.sessionAccount(id)
                        )
                    }
                    onFinish()
                }
            } else {
                let expanded = (keyPath as NSString).expandingTildeInPath
                for config in picked {
                    var updated = config
                    updated.auth = .key
                    updated.keyPath = expanded
                    appState.store.upsert(updated)
                }
                onFinish()
            }
        case .delete:
            appState.deleteLocalSessions(Set(picked.map(\.id)))
            onFinish()
        }
    }

    private func chooseKey() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.message = "选择 SSH 私钥文件"
        if panel.runModal() == .OK, let url = panel.url {
            keyPath = url.path
        }
    }

    // MARK: - 小部件

    private func fieldLabel(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(TermFlowPalette.textSecondary)
    }

    private func noteText(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 10))
            .foregroundStyle(TermFlowPalette.textTertiary)
            .fixedSize(horizontal: false, vertical: true)
    }
}
