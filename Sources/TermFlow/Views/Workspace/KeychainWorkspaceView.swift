import SwiftUI
import UniformTypeIdentifiers

/// 钥匙串工作台（TF-OPS-01 Phase 2）
/// 交互按「会话」页模型：左侧多选列表，右侧多视图主工作区（可同时打开多个对象）。
/// 所有秘密内容只进 SecretVault，SQLite 仅存元数据。
struct KeychainWorkspaceView: View {

    @ObservedObject var store: WorkbenchKeyStore

    private enum Section: String, CaseIterable, Identifiable {
        case identities = "身份"
        case keys = "SSH 密钥"
        case certificates = "证书"
        case credentials = "凭据"

        var id: String { rawValue }
    }

    private enum KeychainTab: Hashable {
        case identity(UUID)
        case key(UUID)
        case certificate(UUID)
        case credential(UUID)
    }

    private enum Editor: Identifiable {
        case identity(OpsIdentity?)
        case key
        case certificate(OpsSSHCertificate?)
        case credential(OpsCredential?)

        var id: String {
            switch self {
            case .identity(let value): return "identity-\(value?.id.uuidString ?? "new")"
            case .key: return "key-new"
            case .certificate(let value): return "certificate-\(value?.id.uuidString ?? "new")"
            case .credential(let value): return "credential-\(value?.id.uuidString ?? "new")"
            }
        }
    }

    private struct PendingDelete: Identifiable {
        let id = UUID()
        let title: String
        let message: String
        let action: () throws -> Void
    }

    @State private var section: Section = .identities
    @State private var search = ""
    @State private var isBatchMode = false
    @State private var batchSelection: Set<UUID> = []
    @State private var openTabs: [KeychainTab] = []
    @State private var activeTab: KeychainTab?
    @State private var editor: Editor?
    @State private var errorMessage: String?
    @State private var pendingDelete: PendingDelete?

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
            switch target {
            case .identity(let identity):
                IdentityEditorSheet(store: store, identity: identity,
                                    onClose: { editor = nil },
                                    onError: { errorMessage = $0 })
            case .key:
                SSHKeyEditorSheet(store: store,
                                  onClose: { editor = nil },
                                  onError: { errorMessage = $0 })
            case .certificate(let certificate):
                CertificateEditorSheet(store: store, certificate: certificate,
                                       onClose: { editor = nil },
                                       onError: { errorMessage = $0 })
            case .credential(let credential):
                CredentialEditorSheet(store: store, credential: credential,
                                      onClose: { editor = nil },
                                      onError: { errorMessage = $0 })
            }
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
        .onChange(of: section) { _, _ in
            batchSelection.removeAll()
        }
    }

    // MARK: - 左侧列表

    private var sidebar: some View {
        VStack(spacing: 0) {
            WorkbenchSidebarHeader(
                title: "钥匙串",
                subtitle: "身份 · 密钥 · 凭据",
                addHelp: section == .keys ? "导入或生成 SSH 密钥" : "新建",
                onAdd: { addItem() },
                batchMode: isBatchMode,
                batchHelp: isBatchMode ? "退出批量选择" : "批量选择",
                onToggleBatch: {
                    isBatchMode.toggle()
                    if !isBatchMode { batchSelection.removeAll() }
                }
            )

            TermFlowSegmentedPicker(
                items: Section.allCases,
                selection: $section,
                title: { $0.rawValue }
            )
            .padding(.horizontal, 12)
            .padding(.bottom, 10)

            WorkbenchSearchField(text: $search, placeholder: "搜索")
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
                    switch section {
                    case .identities: identityList
                    case .keys: keyList
                    case .certificates: certificateList
                    case .credentials: credentialList
                    }
                }
                .padding(.horizontal, 8)
                .padding(.bottom, 12)
            }
        }
    }

    @ViewBuilder
    private var identityList: some View {
        let items = store.identities.filter { matches($0.name, $0.username) }
        if items.isEmpty {
            listEmpty("还没有身份", icon: "person.crop.circle.badge.plus")
        } else {
            ForEach(items) { identity in
                identityRow(identity)
            }
        }
    }

    private func identityRow(_ identity: OpsIdentity) -> some View {
        let refs = store.identityReferenceCount(id: identity.id)
        let tab = KeychainTab.identity(identity.id)
        let checked = batchSelection.contains(identity.id)
        let isSelected = isBatchMode ? checked : activeTab == tab
        return WorkbenchListRow(isSelected: isSelected, action: {
            if isBatchMode { toggleSelection(identity.id) } else { activate(tab) }
        }) {
            HStack(spacing: 7) {
                if isBatchMode { WorkbenchRowCheckbox(isChecked: checked) }
                Image(systemName: identity.authType == .password ? "lock.fill" : "key.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(TermFlowPalette.accent)
                    .frame(width: 24, height: 24)
                    .background(RoundedRectangle(cornerRadius: 6)
                        .fill(TermFlowPalette.accent.opacity(0.12)))
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 5) {
                        Text(displayName(identity.name, fallback: "未命名身份"))
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(TermFlowPalette.textPrimary)
                            .lineLimit(1)
                        if !identity.validationIssues().isEmpty {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.system(size: 8))
                                .foregroundStyle(TermFlowPalette.statusWarn)
                        }
                    }
                    Text("\(identity.username) · \(refs) 个会话")
                        .font(.system(size: 9))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                        .lineLimit(1)
                }
                Spacer(minLength: 2)
            }
        }
        .contextMenu {
            Button("编辑") { editor = .identity(identity) }
            Button("删除", role: .destructive) { requestDelete(identity) }
        }
    }

    @ViewBuilder
    private var keyList: some View {
        let items = store.sshKeys.filter { matches($0.name, $0.fingerprintSHA256) }
        if items.isEmpty {
            listEmpty("还没有 SSH 密钥", icon: "key")
        } else {
            ForEach(items) { key in
                keyRow(key)
            }
        }
    }

    private func keyRow(_ key: OpsSSHKey) -> some View {
        let refs = store.keyReferenceCount(id: key.id)
        let tab = KeychainTab.key(key.id)
        let checked = batchSelection.contains(key.id)
        let isSelected = isBatchMode ? checked : activeTab == tab
        return WorkbenchListRow(isSelected: isSelected, action: {
            if isBatchMode { toggleSelection(key.id) } else { activate(tab) }
        }) {
            HStack(spacing: 7) {
                if isBatchMode { WorkbenchRowCheckbox(isChecked: checked) }
                Image(systemName: "key.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(TermFlowPalette.accent)
                    .frame(width: 24, height: 24)
                    .background(RoundedRectangle(cornerRadius: 6)
                        .fill(TermFlowPalette.accent.opacity(0.12)))
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 5) {
                        Text(displayName(key.name, fallback: "未命名密钥"))
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(TermFlowPalette.textPrimary)
                            .lineLimit(1)
                        if !key.algorithm.isSupportedBySSHEngine {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.system(size: 8))
                                .foregroundStyle(TermFlowPalette.statusWarn)
                        }
                    }
                    Text("\(key.algorithm.label) · \(refs) 个身份")
                        .font(.system(size: 9))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                        .lineLimit(1)
                }
                Spacer(minLength: 2)
            }
        }
        .contextMenu {
            Button("删除", role: .destructive) { requestDelete(key) }
        }
    }

    @ViewBuilder
    private var credentialList: some View {
        let items = store.credentials.filter { matches($0.name, $0.username ?? "") }
        if items.isEmpty {
            listEmpty("还没有凭据", icon: "lock.shield")
        } else {
            ForEach(items) { credential in
                credentialRow(credential)
            }
        }
    }

    private func credentialRow(_ credential: OpsCredential) -> some View {
        let refs = store.credentialReferenceCount(id: credential.id)
        let tab = KeychainTab.credential(credential.id)
        let checked = batchSelection.contains(credential.id)
        let isSelected = isBatchMode ? checked : activeTab == tab
        return WorkbenchListRow(isSelected: isSelected, action: {
            if isBatchMode { toggleSelection(credential.id) } else { activate(tab) }
        }) {
            HStack(spacing: 7) {
                if isBatchMode { WorkbenchRowCheckbox(isChecked: checked) }
                Image(systemName: "lock.shield")
                    .font(.system(size: 11))
                    .foregroundStyle(TermFlowPalette.accent)
                    .frame(width: 24, height: 24)
                    .background(RoundedRectangle(cornerRadius: 6)
                        .fill(TermFlowPalette.accent.opacity(0.12)))
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 5) {
                        Text(displayName(credential.name, fallback: "未命名凭据"))
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(TermFlowPalette.textPrimary)
                            .lineLimit(1)
                        if !store.credentialHasSecret(id: credential.id) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.system(size: 8))
                                .foregroundStyle(TermFlowPalette.statusWarn)
                        }
                    }
                    Text("\(credential.kind.label) · \(refs) 个资源")
                        .font(.system(size: 9))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                        .lineLimit(1)
                }
                Spacer(minLength: 2)
            }
        }
        .contextMenu {
            Button("编辑") { editor = .credential(credential) }
            Button("删除", role: .destructive) { requestDelete(credential) }
        }
    }

    @ViewBuilder
    private var certificateList: some View {
        let items = store.certificates.filter { matches($0.name, $0.keyID, $0.keyType) }
        if items.isEmpty {
            listEmpty("还没有 SSH 证书", icon: "checkmark.seal")
        } else {
            ForEach(items) { certificate in
                certificateRow(certificate)
            }
        }
    }

    private func certificateRow(_ certificate: OpsSSHCertificate) -> some View {
        let refs = store.certificateReferenceCount(id: certificate.id)
        let tab = KeychainTab.certificate(certificate.id)
        let checked = batchSelection.contains(certificate.id)
        let isSelected = isBatchMode ? checked : activeTab == tab
        let issues = certificate.issues()
        return WorkbenchListRow(isSelected: isSelected, action: {
            if isBatchMode { toggleSelection(certificate.id) } else { activate(tab) }
        }) {
            HStack(spacing: 7) {
                if isBatchMode { WorkbenchRowCheckbox(isChecked: checked) }
                Image(systemName: "checkmark.seal.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(TermFlowPalette.accent)
                    .frame(width: 24, height: 24)
                    .background(RoundedRectangle(cornerRadius: 6)
                        .fill(TermFlowPalette.accent.opacity(0.12)))
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 5) {
                        Text(displayName(certificate.name, fallback: "未命名证书"))
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(TermFlowPalette.textPrimary)
                            .lineLimit(1)
                        if !issues.isEmpty {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.system(size: 8))
                                .foregroundStyle(TermFlowPalette.statusWarn)
                        }
                    }
                    Text("\(SSHAgentKeyTags.label(for: certificate.keyType)) · \(refs) 个身份")
                        .font(.system(size: 9))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                        .lineLimit(1)
                }
                Spacer(minLength: 2)
            }
        }
        .contextMenu {
            Button("编辑") { editor = .certificate(certificate) }
            Button("删除", role: .destructive) { requestDelete(certificate) }
        }
    }

    // MARK: - 右侧多视图主工作区

    private var workspace: some View {
        VStack(spacing: 0) {
            if !openTabs.isEmpty {
                WorkbenchTabBar(tabs: openTabs.map(tabItem),
                                active: $activeTab,
                                onClose: closeTab)
            }
            if let tab = activeTab {
                switch tab {
                case .identity(let id):
                    if let identity = store.identities.first(where: { $0.id == id }) {
                        identityDetail(identity)
                    } else {
                        missingPlaceholder
                    }
                case .key(let id):
                    if let key = store.sshKeys.first(where: { $0.id == id }) {
                        keyDetail(key)
                    } else {
                        missingPlaceholder
                    }
                case .certificate(let id):
                    if let certificate = store.certificates.first(where: { $0.id == id }) {
                        certificateDetail(certificate)
                    } else {
                        missingPlaceholder
                    }
                case .credential(let id):
                    if let credential = store.credentials.first(where: { $0.id == id }) {
                        credentialDetail(credential)
                    } else {
                        missingPlaceholder
                    }
                }
            } else {
                WorkbenchDetailPlaceholder(icon: "key.fill",
                                           title: "选择或新建一条资源",
                                           message: "单击左侧条目在此打开；可同时打开多个身份 / 密钥 / 凭据，用顶部标签切换与关闭。")
            }
        }
    }

    private var missingPlaceholder: some View {
        WorkbenchDetailPlaceholder(icon: "questionmark.folder",
                                   title: "对象已不存在",
                                   message: "该条目可能已被删除，请从左侧重新选择。")
    }

    private func tabItem(for tab: KeychainTab) -> WorkbenchTabItem<KeychainTab> {
        switch tab {
        case .identity(let id):
            let name = store.identities.first { $0.id == id }?.name ?? ""
            return WorkbenchTabItem(id: tab,
                                    title: displayName(name, fallback: "未命名身份"),
                                    icon: "person.crop.circle")
        case .key(let id):
            let name = store.sshKeys.first { $0.id == id }?.name ?? ""
            return WorkbenchTabItem(id: tab,
                                    title: displayName(name, fallback: "未命名密钥"),
                                    icon: "key.fill")
        case .certificate(let id):
            let name = store.certificates.first { $0.id == id }?.name ?? ""
            return WorkbenchTabItem(id: tab,
                                    title: displayName(name, fallback: "未命名证书"),
                                    icon: "checkmark.seal.fill")
        case .credential(let id):
            let name = store.credentials.first { $0.id == id }?.name ?? ""
            return WorkbenchTabItem(id: tab,
                                    title: displayName(name, fallback: "未命名凭据"),
                                    icon: "lock.shield")
        }
    }

    private func identityDetail(_ identity: OpsIdentity) -> some View {
        let refs = store.identityReferenceCount(id: identity.id)
        let issues = identity.validationIssues()
        let keyName = identity.keyID.flatMap { id in store.sshKeys.first { $0.id == id }?.name }
        let credentialName = identity.credentialID.flatMap { id in
            store.credentials.first { $0.id == id }?.name
        }
        return VStack(spacing: 0) {
            WorkbenchDetailHeader(icon: identity.authType == .password ? "lock.fill" : "key.fill",
                                  title: displayName(identity.name, fallback: "未命名身份"),
                                  subtitle: "\(identity.authLabel) · \(identity.username)") {
                HStack(spacing: 8) {
                    Button("编辑") { editor = .identity(identity) }
                        .buttonStyle(TermFlowPageButtonStyle(kind: .standard))
                    TermFlowIconButton(systemImage: "trash", size: .compact, role: .destructive,
                                       help: "删除身份") {
                        requestDelete(identity)
                    }
                }
            }
            Rectangle().fill(TermFlowPalette.divider).frame(height: 1)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if !issues.isEmpty {
                        detailWarning(issues)
                    }
                    detailGroup("基本信息") {
                        WorkbenchDetailRow(label: "名称", value: displayName(identity.name, fallback: "未命名身份"))
                        WorkbenchDetailRow(label: "用户名", value: identity.username.isEmpty ? "—" : identity.username)
                        WorkbenchDetailRow(label: "认证方式", value: identity.authLabel)
                    }
                    detailGroup("引用") {
                        WorkbenchDetailRow(label: "SSH Key", value: keyName ?? "—")
                        WorkbenchDetailRow(label: "凭据", value: credentialName ?? "—")
                        WorkbenchDetailRow(label: "会话引用", value: "\(refs) 个")
                    }
                    detailGroup("时间") {
                        WorkbenchDetailRow(label: "创建于",
                                           value: identity.createdAt.formatted(date: .numeric, time: .shortened))
                        WorkbenchDetailRow(label: "更新于",
                                           value: identity.updatedAt.formatted(date: .numeric, time: .shortened))
                    }
                }
                .padding(18)
            }
        }
    }

    private func keyDetail(_ key: OpsSSHKey) -> some View {
        let refs = store.keyReferenceCount(id: key.id)
        return VStack(spacing: 0) {
            WorkbenchDetailHeader(icon: "key.fill",
                                  title: displayName(key.name, fallback: "未命名密钥"),
                                  subtitle: "\(key.algorithm.label) · \(key.source.label)") {
                TermFlowIconButton(systemImage: "trash", size: .compact, role: .destructive,
                                   help: "删除密钥") {
                    requestDelete(key)
                }
            }
            Rectangle().fill(TermFlowPalette.divider).frame(height: 1)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if !key.algorithm.isSupportedBySSHEngine {
                        detailWarning(["当前 SSH 引擎不支持 RSA 认证；密钥可保存与查看，但不能用于登录"])
                    }
                    detailGroup("密钥信息") {
                        WorkbenchDetailRow(label: "算法", value: key.algorithm.label)
                        WorkbenchDetailRow(label: "指纹", value: key.fingerprintSHA256, isMonospaced: true)
                        WorkbenchDetailRow(label: "口令", value: key.hasPassphrase ? "已设置" : "无")
                        WorkbenchDetailRow(label: "来源", value: key.source.label)
                        WorkbenchDetailRow(label: "身份引用", value: "\(refs) 个")
                    }
                    if !key.publicKey.isEmpty {
                        detailGroup("公钥") {
                            Text(key.publicKey)
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(TermFlowPalette.textSecondary)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    detailGroup("时间") {
                        WorkbenchDetailRow(label: "创建于",
                                           value: key.createdAt.formatted(date: .numeric, time: .shortened))
                        WorkbenchDetailRow(label: "更新于",
                                           value: key.updatedAt.formatted(date: .numeric, time: .shortened))
                    }
                }
                .padding(18)
            }
        }
    }

    private func certificateDetail(_ certificate: OpsSSHCertificate) -> some View {
        let refs = store.certificateReferenceCount(id: certificate.id)
        let issues = certificate.issues()
        return VStack(spacing: 0) {
            WorkbenchDetailHeader(icon: "checkmark.seal.fill",
                                  title: displayName(certificate.name, fallback: "未命名证书"),
                                  subtitle: "\(SSHAgentKeyTags.label(for: certificate.keyType)) · \(certificate.keyID.isEmpty ? "无 Key ID" : certificate.keyID)") {
                Button("编辑") { editor = .certificate(certificate) }
                    .buttonStyle(TermFlowPageButtonStyle(kind: .standard))
                TermFlowIconButton(systemImage: "trash", size: .compact, role: .destructive,
                                   help: "删除证书") {
                    requestDelete(certificate)
                }
            }
            Rectangle().fill(TermFlowPalette.divider).frame(height: 1)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if !issues.isEmpty {
                        detailWarning(issues)
                    }
                    detailGroup("证书信息") {
                        WorkbenchDetailRow(label: "类型", value: certificate.keyType)
                        WorkbenchDetailRow(label: "公钥算法", value: certificate.baseAlgorithm)
                        WorkbenchDetailRow(label: "Key ID",
                                           value: certificate.keyID.isEmpty ? "—" : certificate.keyID)
                        WorkbenchDetailRow(label: "主体", value: certificate.principals.isEmpty
                                           ? "（不限主体）"
                                           : certificate.principals.joined(separator: ", "))
                        WorkbenchDetailRow(label: "有效期", value: (certificate.validAfter != nil && certificate.validBefore != nil)
                                           ? "\(certificate.validAfter!.formatted(date: .numeric, time: .shortened)) → \(certificate.validBefore!.formatted(date: .numeric, time: .shortened))"
                                           : "—")
                    }
                    detailGroup("指纹") {
                        WorkbenchDetailRow(label: "CA", value: certificate.caFingerprintSHA256, isMonospaced: true)
                        WorkbenchDetailRow(label: "公钥", value: certificate.publicKeyFingerprintSHA256, isMonospaced: true)
                        WorkbenchDetailRow(label: "身份引用", value: "\(refs) 个")
                    }
                    detailGroup("时间") {
                        WorkbenchDetailRow(label: "创建于",
                                           value: certificate.createdAt.formatted(date: .numeric, time: .shortened))
                        WorkbenchDetailRow(label: "更新于",
                                           value: certificate.updatedAt.formatted(date: .numeric, time: .shortened))
                    }
                }
                .padding(18)
            }
        }
    }

    private func credentialDetail(_ credential: OpsCredential) -> some View {
        let refs = store.credentialReferenceCount(id: credential.id)
        let hasSecret = store.credentialHasSecret(id: credential.id)
        return VStack(spacing: 0) {
            WorkbenchDetailHeader(icon: "lock.shield",
                                  title: displayName(credential.name, fallback: "未命名凭据"),
                                  subtitle: credential.kind.label) {
                Button("编辑") { editor = .credential(credential) }
                    .buttonStyle(TermFlowPageButtonStyle(kind: .standard))
                TermFlowIconButton(systemImage: "trash", size: .compact, role: .destructive,
                                   help: "删除凭据") {
                    requestDelete(credential)
                }
            }
            Rectangle().fill(TermFlowPalette.divider).frame(height: 1)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if !hasSecret {
                        detailWarning(["尚未设置秘密内容，引用该凭据的资源将无法认证"])
                    }
                    detailGroup("基本信息") {
                        WorkbenchDetailRow(label: "名称", value: displayName(credential.name, fallback: "未命名凭据"))
                        WorkbenchDetailRow(label: "类型", value: credential.kind.label)
                        WorkbenchDetailRow(label: "用户名",
                                           value: (credential.username?.isEmpty == false)
                                               ? credential.username! : "—")
                        WorkbenchDetailRow(label: "秘密", value: hasSecret ? "已保存" : "未设置")
                    }
                    detailGroup("引用") {
                        WorkbenchDetailRow(label: "资源引用", value: "\(refs) 个")
                    }
                    detailGroup("时间") {
                        WorkbenchDetailRow(label: "创建于",
                                           value: credential.createdAt.formatted(date: .numeric, time: .shortened))
                        WorkbenchDetailRow(label: "更新于",
                                           value: credential.updatedAt.formatted(date: .numeric, time: .shortened))
                    }
                }
                .padding(18)
            }
        }
    }

    // MARK: - 选中与多视图

    private var visibleSectionIDs: [UUID] {
        switch section {
        case .identities: return store.identities.filter { matches($0.name, $0.username) }.map(\.id)
        case .keys: return store.sshKeys.filter { matches($0.name, $0.fingerprintSHA256) }.map(\.id)
        case .certificates: return store.certificates.filter { matches($0.name, $0.keyID, $0.keyType) }.map(\.id)
        case .credentials: return store.credentials.filter { matches($0.name, $0.username ?? "") }.map(\.id)
        }
    }

    private var allVisibleSelected: Bool {
        let ids = visibleSectionIDs
        return !ids.isEmpty && ids.allSatisfy { batchSelection.contains($0) }
    }

    private func toggleSelectAll() {
        let ids = visibleSectionIDs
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

    private func activate(_ tab: KeychainTab) {
        var open = openTabs
        var active = activeTab
        WorkbenchTabs.open(tab, in: &open, active: &active)
        openTabs = open
        activeTab = active
    }

    private func closeTab(_ tab: KeychainTab) {
        var open = openTabs
        var active = activeTab
        WorkbenchTabs.close(tab, in: &open, active: &active)
        openTabs = open
        activeTab = active
    }

    private func tabID(for id: UUID, section: Section) -> KeychainTab {
        switch section {
        case .identities: return .identity(id)
        case .keys: return .key(id)
        case .certificates: return .certificate(id)
        case .credentials: return .credential(id)
        }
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
            Text(issues.joined(separator: "；"))
                .font(.system(size: 10))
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
            Text("私钥、密码与口令均存储于本地加密库；SQLite 不保存秘密内容。")
                .font(.system(size: 10))
            Spacer()
        }
        .foregroundStyle(TermFlowPalette.textTertiary)
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
        .background(TermFlowPalette.panelSubBackground.opacity(0.6))
    }

    private func listEmpty(_ title: String, icon: String) -> some View {
        VStack(spacing: 6) {
            Image(systemName: icon)
                .font(.system(size: 18, weight: .light))
                .foregroundStyle(TermFlowPalette.textTertiary)
            Text(title)
                .font(.system(size: 10))
                .foregroundStyle(TermFlowPalette.textTertiary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 28)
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

    // MARK: - 操作

    private func addItem() {
        switch section {
        case .identities: editor = .identity(nil)
        case .keys: editor = .key
        case .certificates: editor = .certificate(nil)
        case .credentials: editor = .credential(nil)
        }
    }

    private func requestDelete(_ identity: OpsIdentity) {
        let refs = store.identityReferenceCount(id: identity.id)
        let tab = KeychainTab.identity(identity.id)
        pendingDelete = PendingDelete(
            title: "删除身份「\(identity.name)」？",
            message: refs > 0
                ? "仍有 \(refs) 个会话引用该身份，删除会被阻止。请先在会话中解除引用。"
                : "删除后不可撤销；已保存的会话配置不受影响。",
            action: {
                try store.deleteIdentity(id: identity.id)
                closeTab(tab)
            }
        )
    }

    private func requestDelete(_ key: OpsSSHKey) {
        let refs = store.keyReferenceCount(id: key.id)
        let tab = KeychainTab.key(key.id)
        pendingDelete = PendingDelete(
            title: "删除密钥「\(key.name)」？",
            message: refs > 0
                ? "仍有 \(refs) 个身份引用该密钥，删除会被阻止。"
                : "受管私钥文件与口令会一并删除，且不可恢复。",
            action: {
                try store.deleteSSHKey(id: key.id)
                closeTab(tab)
            }
        )
    }

    private func requestDelete(_ certificate: OpsSSHCertificate) {
        let refs = store.certificateReferenceCount(id: certificate.id)
        let tab = KeychainTab.certificate(certificate.id)
        pendingDelete = PendingDelete(
            title: "删除证书「\(certificate.name)」？",
            message: refs > 0
                ? "仍有 \(refs) 个身份引用该证书，删除会被阻止。"
                : "证书内容会从本地库删除；私钥与受管文件不受影响。",
            action: {
                try store.deleteCertificate(id: certificate.id)
                closeTab(tab)
            }
        )
    }

    private func requestDelete(_ credential: OpsCredential) {
        let refs = store.credentialReferenceCount(id: credential.id)
        let tab = KeychainTab.credential(credential.id)
        pendingDelete = PendingDelete(
            title: "删除凭据「\(credential.name)」？",
            message: refs > 0
                ? "仍有 \(refs) 个资源引用该凭据，删除会被阻止。"
                : "凭据秘密会从本地加密库删除，且不可恢复。",
            action: {
                try store.deleteCredential(id: credential.id)
                closeTab(tab)
            }
        )
    }

    private func requestBatchDelete() {
        let ids = batchSelection
        guard !ids.isEmpty else { return }
        let sectionAtRequest = section
        pendingDelete = PendingDelete(
            title: "删除选中的 \(ids.count) 项？",
            message: "被其他资源引用的条目会删除失败并保留；此操作不可撤销。",
            action: {
                var failed = 0
                for id in ids {
                    do {
                        switch sectionAtRequest {
                        case .identities: try store.deleteIdentity(id: id)
                        case .keys: try store.deleteSSHKey(id: id)
                        case .certificates: try store.deleteCertificate(id: id)
                        case .credentials: try store.deleteCredential(id: id)
                        }
                        closeTab(tabID(for: id, section: sectionAtRequest))
                    } catch {
                        failed += 1
                    }
                }
                batchSelection.removeAll()
                if failed > 0 {
                    errorMessage = "\(failed) 项删除失败（可能仍被引用）"
                }
            }
        )
    }

    private func displayName(_ value: String, fallback: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? fallback : trimmed
    }

    private func matches(_ values: String...) -> Bool {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return true }
        return values.contains { $0.localizedCaseInsensitiveContains(query) }
    }
}

// MARK: - 身份编辑

private struct IdentityEditorSheet: View {
    @ObservedObject var store: WorkbenchKeyStore
    let identity: OpsIdentity?
    let onClose: () -> Void
    let onError: (String) -> Void

    @State private var name = ""
    @State private var username = ""
    @State private var authType: OpsIdentityAuthType = .password
    @State private var keyID: UUID?
    @State private var credentialID: UUID?
    @State private var certificateID: UUID?
    @State private var agentIdentity: String = ""
    @State private var agentIdentities: [SSHAgentIdentity] = []
    @State private var agentError: String?
    /// 密码认证：默认直接输入密码（保存时自动维护一条专属凭据）；
    /// 复用已有凭据降为高级选项（共享给代理/RDP 时才需要）。
    @State private var reusesExistingCredential = false
    @State private var password = ""
    /// 编辑既有身份时，专属凭据里是否已保存密码（留空则保持不变）。
    @State private var storedPasswordAvailable = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(identity == nil ? "新建身份" : "编辑身份")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(TermFlowPalette.textPrimary)

            field("名称") {
                TermFlowTextField("例如：生产 Root", text: $name)
            }
            field("用户名") {
                VStack(alignment: .leading, spacing: 4) {
                    TermFlowTextField("root", text: $username)
                    Text("仅用于在会话里预填登录用户名；实际握手以会话的「用户名」为准。")
                        .font(.system(size: 10))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                }
            }
            field("认证方式") {
                TermFlowStandardSegmentedPicker(
                    segments: OpsIdentityAuthType.allCases.map { type in
                        TermFlowSegment(item: type,
                                        title: type.label,
                                        systemImage: {
                                                 switch type {
                                                 case .password: return "lock.fill"
                                                 case .key: return "key.fill"
                                                 case .agent: return "person.badge.key.fill"
                                                 case .certificate: return "checkmark.seal.fill"
                                                 }
                                             }())
                    },
                    selection: $authType)
            }

            switch authType {
            case .password:
                passwordSection
            case .key:
                field("SSH Key") { keyPicker }
            case .certificate:
                field("私钥（签名用）") { keyPicker }
                field("证书") { certificatePicker }
                Text("证书提供公钥侧（由 CA 签名），私钥负责签名；两者必须是同一对密钥。过期或不匹配的证书会在连接前报错，不会静默失败。")
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textTertiary)
            case .agent:
                field("Agent 身份") { agentPicker }
                Text("签名请求通过 SSH_AUTH_SOCK 转发给本机 ssh-agent，TermFlow 不读取私钥内容。仅支持 Ed25519 / ECDSA（含证书身份）。")
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                if let agentError {
                    Text(agentError)
                        .font(.system(size: 10))
                        .foregroundStyle(TermFlowPalette.statusWarn)
                }
            }

            if let issues = currentValidationIssues, !issues.isEmpty {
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
        .frame(width: 460)
        .onAppear(perform: load)
    }

    private var currentValidationIssues: [String]? {
        var value = identity ?? OpsIdentity()
        value.name = name
        value.username = username
        value.authType = authType
        value.keyID = keyID
        value.credentialID = credentialID
        value.certificateID = certificateID
        value.agentMode = authType == .agent ? "agent" : "none"
        value.agentIdentity = authType == .agent ? agentIdentity : ""
        var issues = value.validationIssues(requiringCredentialReference: reusesExistingCredential)
        if authType == .password {
            if reusesExistingCredential {
                if credentialID == nil { issues.append("请选择要复用的凭据") }
            } else if password.isEmpty && !storedPasswordAvailable {
                issues.append("请输入登录密码")
            }
        }
        return issues
    }

    private var isValid: Bool { currentValidationIssues?.isEmpty == true }

    /// 密码认证：默认直接输入（后台自动维护专属凭据），共享凭据走高级选项。
    private var passwordSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            if reusesExistingCredential {
                field("凭据") { credentialPicker(kind: .sshPassword) }
                Text("复用钥匙串里已有的密码凭据；改动该凭据会影响所有引用它的身份/代理/RDP 会话。")
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textTertiary)
            } else {
                field("密码") {
                    TermFlowTextField(storedPasswordAvailable ? "已保存密码，留空表示不修改" : "输入登录密码",
                                      text: $password,
                                      isSecure: true)
                }
                Text("密码保存在本机加密库，不写入会话配置；使用该身份的会话直接取用，不会再弹密码框。")
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textTertiary)
            }
            Toggle("高级：复用钥匙串中已有的凭据", isOn: $reusesExistingCredential)
                .toggleStyle(.checkbox)
                .font(.system(size: 10))
                .foregroundStyle(TermFlowPalette.textSecondary)
        }
        .onChange(of: reusesExistingCredential) { _, reuses in
            // 切到复用模式后，已输入的明文密码不再参与保存
            if reuses { password = "" }
        }
    }

    private var keyPicker: some View {
        Picker("", selection: $keyID) {
            Text("未选择").tag(UUID?.none)
            ForEach(store.sshKeys) { key in
                Text("\(key.name) · \(key.algorithm.label)").tag(UUID?.some(key.id))
            }
        }
        .labelsHidden()
    }

    private var certificatePicker: some View {
        Picker("", selection: $certificateID) {
            Text("未选择").tag(UUID?.none)
            ForEach(store.certificates) { certificate in
                Text("\(certificate.name) · \(SSHAgentKeyTags.label(for: certificate.keyType))")
                    .tag(UUID?.some(certificate.id))
            }
        }
        .labelsHidden()
    }

    private var agentPicker: some View {
        VStack(alignment: .leading, spacing: 5) {
            Picker("", selection: $agentIdentity) {
                Text("未选择").tag("")
                ForEach(agentIdentities.filter(\.isSupported), id: \.base64Blob) { identity in
                    Text("\(identity.displayName) · \(SSHAgentKeyTags.label(for: identity.algorithm))")
                        .tag(identity.base64Blob)
                }
            }
            .labelsHidden()
            HStack(spacing: 8) {
                Button("刷新身份列表") { loadAgentIdentities() }
                    .buttonStyle(TermFlowPageButtonStyle(kind: .standard))
                Text("共 \(agentIdentities.count) 个身份")
                    .font(.system(size: 9))
                    .foregroundStyle(TermFlowPalette.textTertiary)
            }
        }
    }

    private func loadAgentIdentities() {
        do {
            agentIdentities = try store.agentIdentities()
            agentError = agentIdentities.isEmpty ? "ssh-agent 中没有可用身份（先执行 ssh-add）" : nil
            // 已选身份可能已被 ssh-add -d 移除：保留选择但提示重新选择。
            if !agentIdentity.isEmpty,
               !agentIdentities.contains(where: { $0.base64Blob == agentIdentity }) {
                agentError = "已选身份已不在 ssh-agent 中，请重新选择"
            }
        } catch {
            agentIdentities = []
            agentError = error.localizedDescription
        }
    }

    private func load() {
        loadAgentIdentities()
        guard let identity else { return }
        name = identity.name
        username = identity.username
        authType = identity.authType
        keyID = identity.keyID
        credentialID = identity.credentialID
        certificateID = identity.certificateID
        agentIdentity = identity.agentIdentity
        if identity.authType == .password, let credentialID = identity.credentialID {
            storedPasswordAvailable = store.credentialHasSecret(id: credentialID)
            // 被多个资源共享的凭据默认保持「复用」，避免编辑身份时悄悄分叉出第二份密码
            reusesExistingCredential = store.credentialReferenceCount(id: credentialID) > 1
        }
    }

    private func save() {
        var value = identity ?? OpsIdentity()
        value.name = name
        value.username = username
        value.authType = authType
        value.keyID = (authType == .key || authType == .certificate) ? keyID : nil
        value.certificateID = authType == .certificate ? certificateID : nil
        value.agentMode = authType == .agent ? "agent" : "none"
        value.agentIdentity = authType == .agent ? agentIdentity : ""
        do {
            if authType == .password {
                if reusesExistingCredential {
                    guard credentialID != nil else {
                        onError("请选择要复用的凭据")
                        return
                    }
                    value.credentialID = credentialID
                } else {
                    // 直接输入密码：后台维护专属凭据（新建或原地更新），不向用户索取凭据名
                    value.credentialID = try store.upsertIdentityPasswordCredential(
                        identityName: name,
                        username: username,
                        existingCredentialID: credentialID,
                        previousIdentityName: identity?.name,
                        password: password)
                }
            } else {
                value.credentialID = nil
            }
            try store.saveIdentity(value)
            onClose()
        } catch {
            onError(error.localizedDescription)
        }
    }

    private func credentialPicker(kind: OpsCredentialKind) -> some View {
        Picker("", selection: $credentialID) {
            Text("未选择").tag(UUID?.none)
            ForEach(store.credentials.filter { $0.kind == kind }) { credential in
                Text(credential.name).tag(UUID?.some(credential.id))
            }
        }
        .labelsHidden()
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

// MARK: - SSH Key 编辑（导入 / 生成）

private struct SSHKeyEditorSheet: View {
    @ObservedObject var store: WorkbenchKeyStore
    let onClose: () -> Void
    let onError: (String) -> Void

    private enum Mode: String, CaseIterable, Identifiable {
        case generate = "生成"
        case importKey = "导入"
        var id: String { rawValue }
    }

    @State private var mode: Mode = .generate
    @State private var name = ""
    @State private var algorithm: OpsSSHKeyAlgorithm = .ed25519
    @State private var passphrase = ""
    @State private var comment = ""
    @State private var importURL: URL?
    @State private var showsImporter = false
    @State private var busy = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("SSH 密钥")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(TermFlowPalette.textPrimary)

            TermFlowStandardSegmentedPicker(
                segments: Mode.allCases.map { mode in
                    TermFlowSegment(item: mode,
                                    title: mode.rawValue,
                                    systemImage: mode == .generate
                                             ? "wand.and.stars"
                                             : "square.and.arrow.down")
                },
                selection: $mode)

            TermFlowTextField("名称", text: $name)

            if mode == .generate {
                VStack(alignment: .leading, spacing: 5) {
                    Text("算法")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(TermFlowPalette.textSecondary)
                    TermFlowMenuPicker(items: OpsSSHKeyAlgorithm.allCases,
                                       selection: $algorithm,
                                       title: { $0.label })
                }
                TermFlowTextField("注释（可选）", text: $comment)
            } else {
                HStack(spacing: 8) {
                    Button("选择私钥文件…") { showsImporter = true }
                        .buttonStyle(TermFlowPageButtonStyle(kind: .standard))
                        .clickableCursor()
                    Text(importURL?.lastPathComponent ?? "未选择")
                        .font(.system(size: 10))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                        .lineLimit(1)
                }
                Text("加密私钥需填写口令；RSA 加密私钥还需同目录 .pub 文件才能读取公钥。")
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textTertiary)
            }

            TermFlowTextField("口令（可选）", text: $passphrase, isSecure: true)

            if mode == .generate, !algorithm.isSupportedBySSHEngine {
                Text("当前 SSH 引擎不支持 RSA 认证（Citadel 0.12 仅 SHA-1 签名）；密钥可保存与查看，但不能用于登录。")
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.statusWarn)
            }

            HStack {
                Spacer()
                Button("取消", action: onClose)
                    .buttonStyle(TermFlowPageButtonStyle(kind: .standard))
                Button(mode == .generate ? "生成" : "导入") { perform() }
                    .buttonStyle(TermFlowPageButtonStyle(kind: .primary))
                    .keyboardShortcut(.defaultAction)
                    .disabled(busy || name.trimmingCharacters(in: .whitespaces).isEmpty
                              || (mode == .importKey && importURL == nil))
            }
        }
        .padding(20)
        .frame(width: 470)
        .fileImporter(isPresented: $showsImporter,
                      allowedContentTypes: [.data, .text],
                      allowsMultipleSelection: false) { result in
            if case .success(let urls) = result {
                importURL = urls.first
            }
        }
    }

    private func perform() {
        busy = true
        defer { busy = false }
        do {
            if mode == .generate {
                _ = try store.generateSSHKey(name: name,
                                             algorithm: algorithm,
                                             passphrase: passphrase.isEmpty ? nil : passphrase,
                                             comment: comment.isEmpty ? nil : comment)
            } else if let importURL {
                _ = try store.importSSHKey(from: importURL,
                                           name: name,
                                           passphrase: passphrase.isEmpty ? nil : passphrase,
                                           comment: comment.isEmpty ? nil : comment)
            }
            onClose()
        } catch {
            onError(error.localizedDescription)
        }
    }
}

// MARK: - SSH Certificate 编辑（导入 / 粘贴）

private struct CertificateEditorSheet: View {
    @ObservedObject var store: WorkbenchKeyStore
    let certificate: OpsSSHCertificate?
    let onClose: () -> Void
    let onError: (String) -> Void

    @State private var name = ""
    @State private var text = ""
    @State private var sourcePath: String?
    @State private var showsImporter = false
    @State private var preview: OpenSSHCertificateInfo?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(certificate == nil ? "导入 SSH 证书" : "编辑 SSH 证书")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(TermFlowPalette.textPrimary)

            TermFlowTextField("名称", text: $name)

            HStack(spacing: 8) {
                Button("选择证书文件…") { showsImporter = true }
                Text(sourcePath.map { ($0 as NSString).lastPathComponent } ?? "未选择")
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                    .lineLimit(1)
                Spacer()
            }

            Text("或直接粘贴 `*-cert-v01@openssh.com AAAA…` 证书内容：")
                .font(.system(size: 10))
                .foregroundStyle(TermFlowPalette.textSecondary)

            TextEditor(text: $text)
                .font(.system(size: 10, design: .monospaced))
                .frame(height: 90)
                .overlay(RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(TermFlowPalette.textTertiary.opacity(0.18)))
                .onChange(of: text) { _, _ in refreshPreview() }

            if let preview {
                VStack(alignment: .leading, spacing: 3) {
                    Text("类型：\(preview.algorithm)")
                    Text("Key ID：\(preview.keyID.isEmpty ? "—" : preview.keyID)")
                    Text("主体：\(preview.principalsLabel)")
                    Text("有效期：\(preview.validityLabel)")
                    Text("CA：\(preview.caFingerprintSHA256)")
                    if preview.isExpired() {
                        Text("该证书已过期，连接前会被阻止")
                            .foregroundStyle(TermFlowPalette.statusWarn)
                    }
                }
                .font(.system(size: 9, design: .monospaced))
                .foregroundStyle(TermFlowPalette.textTertiary)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            Text("证书是公开信息，保存在本地数据库；私钥仍然只走受管文件与加密库。")
                .font(.system(size: 10))
                .foregroundStyle(TermFlowPalette.textTertiary)

            HStack {
                Spacer()
                Button("取消", action: onClose)
                    .buttonStyle(TermFlowPageButtonStyle(kind: .standard))
                Button("保存") { save() }
                    .buttonStyle(TermFlowPageButtonStyle(kind: .primary))
                    .keyboardShortcut(.defaultAction)
                    .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty
                              || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 520)
        .fileImporter(isPresented: $showsImporter,
                      allowedContentTypes: [.data, .text],
                      allowsMultipleSelection: false) { result in
            guard case .success(let urls) = result, let url = urls.first else { return }
            do {
                text = try String(contentsOf: url, encoding: .utf8)
                sourcePath = url.path
                if name.trimmingCharacters(in: .whitespaces).isEmpty {
                    name = url.lastPathComponent.replacingOccurrences(of: "-cert.pub", with: "")
                }
                refreshPreview()
            } catch {
                onError("无法读取证书文件：\(error.localizedDescription)")
            }
        }
        .onAppear {
            guard let certificate else { return }
            name = certificate.name
            text = certificate.certificateText
            sourcePath = certificate.publicCertPath.isEmpty ? nil : certificate.publicCertPath
            refreshPreview()
        }
    }

    private func refreshPreview() {
        preview = try? OpenSSHCertificate.parse(text: text)
    }

    private func save() {
        do {
            _ = try store.saveCertificate(id: certificate?.id,
                                          name: name,
                                          certificateText: text,
                                          sourcePath: sourcePath)
            onClose()
        } catch {
            onError(error.localizedDescription)
        }
    }
}

// MARK: - 凭据编辑

private struct CredentialEditorSheet: View {
    @ObservedObject var store: WorkbenchKeyStore
    let credential: OpsCredential?
    let onClose: () -> Void
    let onError: (String) -> Void

    @State private var name = ""
    @State private var kind: OpsCredentialKind = .sshPassword
    @State private var username = ""
    @State private var secret = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(credential == nil ? "新建凭据" : "编辑凭据")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(TermFlowPalette.textPrimary)

            TermFlowTextField("名称", text: $name)

            VStack(alignment: .leading, spacing: 5) {
                Text("类型")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                TermFlowStandardSegmentedPicker(
                    segments: OpsCredentialKind.allCases.map { kind in
                        TermFlowSegment(item: kind,
                                        title: kind.label,
                                        systemImage: {
                                                 switch kind {
                                                 case .sshPassword: return "terminal"
                                                 case .proxyPassword: return "shield.lefthalf.filled"
                                                 case .rdpPassword: return "display"
                                                 }
                                             }())
                    },
                    selection: $kind)
            }

            TermFlowTextField("用户名（可选）", text: $username)

            TermFlowTextField(credential == nil ? "秘密（密码 / 认证串）" : "新秘密（留空保持）",
                              text: $secret, isSecure: true)

            Text("秘密只写入本地加密库；普通配置与 SQLite 不保存。")
                .font(.system(size: 10))
                .foregroundStyle(TermFlowPalette.textTertiary)

            HStack {
                Spacer()
                Button("取消", action: onClose)
                    .buttonStyle(TermFlowPageButtonStyle(kind: .standard))
                Button("保存") { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 440)
        .onAppear {
            guard let credential else { return }
            name = credential.name
            kind = credential.kind
            username = credential.username ?? ""
        }
    }

    private func save() {
        do {
            _ = try store.saveCredential(id: credential?.id,
                                         name: name,
                                         kind: kind,
                                         username: username.isEmpty ? nil : username,
                                         secret: secret.isEmpty ? nil : secret)
            onClose()
        } catch {
            onError(error.localizedDescription)
        }
    }
}
