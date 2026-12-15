import SwiftUI
import AppKit

// MARK: - 新建 / 编辑会话（v0.26.0：SSH / Telnet / 串口 / RDP / VNC）
// 结构（自上而下）：
//  头部（图标 + 标题 + 副标题 + 关闭）
//  协议标签（统一容器内 5 个等宽分段）
//  协议专属表单卡片（连接信息 / 串口连接 / 远程桌面连接 / VNC 远程桌面）
//  可选设置折叠卡（按协议给出真实可用的高级项）
//  底栏（测试连接 + 校验提示，取消 / 保存并连接 / 创建）
//
// 说明：
//  - 输入框使用原生 roundedBorder，聚焦与禁用态由系统处理；
//  - 「测试连接」对网络协议做 TCP 可达性探测，串口检查设备是否可打开；
//  - 协议专属参数保存在 SessionConfig.protoSettings，随会话库持久化。

struct SessionEditorView: View {
    @EnvironmentObject var appState: AppState
    @ObservedObject var model: SessionEditorModel

    @State private var showOptional: Bool
    @State private var revealPassword = false
    /// v0.28.133：私钥口令显隐 / 拖拽悬停高亮
    @State private var revealPassphrase = false
    @State private var keyDropTargeted = false
    @State private var selectedProtocol: SessionProtocol
    @State private var testing = false
    @State private var testResult: TCPProbe.Result?
    @State private var showForwardEditor = false
    @State private var forwardError: String?
    @FocusState private var focusedField: Field?

    private enum Field: Hashable {
        case name, host, port, username, password, keyPath, group, domain
        case serialPath, note, terminalType, timeout
    }

    init(model: SessionEditorModel, initiallyExpandedOptional: Bool = false) {
        _model = ObservedObject(wrappedValue: model)
        _showOptional = State(initialValue: initiallyExpandedOptional)
        _selectedProtocol = State(initialValue: model.config.proto)
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            protocolTabs

            Rectangle()
                .fill(TermFlowPalette.divider)
                .frame(height: 1)

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    protocolCards
                    optionalCard
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 16)
            }
            .scrollIndicators(.automatic)

            footer
        }
        // 宽度自适应 560–680（TF-UI-AUDIT-01）：窄屏不挤压字段，宽屏不显得空
        .frame(minWidth: 560, idealWidth: 620, maxWidth: 680)
        // v0.28.133：私钥区块较长，弹窗高度跟随窗口自适应：
        // 大窗口下一屏显示全部字段；窗口较矮时收紧滚动区，保证底部按钮不被窗口裁掉
        .frame(minHeight: 600, maxHeight: .infinity)
        .background(TermFlowPalette.windowBackground)
        .onChange(of: selectedProtocol) { oldValue, newValue in
            applyProtocolChange(from: oldValue, to: newValue)
        }
        .onChange(of: model.config.host) { _, _ in testResult = nil }
        .onChange(of: model.portText) { _, _ in testResult = nil }
        .onChange(of: model.config.protoSettings.serialPath) { _, _ in testResult = nil }
        .onAppear { migrateLegacyRDPDrivePathIfNeeded() }
    }

    // MARK: - 头部

    private var header: some View {
        HStack(alignment: .center, spacing: 12) {
            RoundedRectangle(cornerRadius: 9)
                .fill(TermFlowPalette.accent.opacity(0.14))
                .frame(width: 38, height: 38)
                .overlay(
                    Image(systemName: headerIcon)
                        .font(.system(size: 17, weight: .medium))
                        .foregroundStyle(TermFlowPalette.accent)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 9)
                        .strokeBorder(TermFlowPalette.accent.opacity(0.18))
                )

            VStack(alignment: .leading, spacing: 3) {
                Text(model.isNew ? "新建会话" : "编辑会话")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(TermFlowPalette.textPrimary)
                Text(subtitle)
                    .font(.system(size: 11))
                    .foregroundStyle(TermFlowPalette.textSecondary)
            }

            Spacer(minLength: 8)

            TermFlowIconButton(systemImage: "xmark", help: "关闭") {
                appState.activeSheet = nil
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 18)
        .padding(.bottom, 14)
    }

    // 固定图标：不随协议切换变化，避免头部在 SSH / RDP 间跳动
    private var headerIcon: String { "rectangle.stack" }

    private var subtitle: String {
        if !model.isNew { return "修改后保存即生效；密码留空保持不变" }
        switch selectedProtocol {
        case .serial: return "选择串口与波特率即可，其余可选"
        default: return "只需填写主机和认证，其余可选"
        }
    }

    // MARK: - 协议标签

    private var protocolTabs: some View {
        TermFlowStandardSegmentedPicker(
            segments: SessionProtocol.allCases.map {
                TermFlowSegment(item: $0, title: $0.label,
                                systemImage: protocolSymbol($0))
            },
            selection: $selectedProtocol)
        .help(selectedProtocol.label)
        .padding(.horizontal, 20)
        .padding(.bottom, 14)
    }

    /// 协议图标：与分段控件、头部图标保持同一语义
    private func protocolSymbol(_ proto: SessionProtocol) -> String {
        switch proto {
        case .ssh: return "terminal"
        case .telnet: return "network"
        case .serial: return "cable.connector"
        case .rdp: return "display"
        case .vnc: return "rectangle.on.rectangle"
        }
    }

    // MARK: - 协议表单

    @ViewBuilder
    private var protocolCards: some View {
        switch selectedProtocol {
        case .ssh:
            sshConnectionCard
        case .telnet:
            telnetConnectionCard
        case .serial:
            serialConnectionCard
        case .rdp:
            rdpConnectionCard
        case .vnc:
            vncConnectionCard
        }
    }

    // MARK: SSH

    private var sshConnectionCard: some View {
        card {
            cardHeader("连接信息", icon: "list.bullet.rectangle")

            nameGroupRow()

            hostPortRow(hostPlaceholder: "10.0.1.21 或 example.com",
                        portPlaceholder: "22（默认）")

            targetPlatformRow

            VStack(alignment: .leading, spacing: 5) {
                fieldLabel("用户名", required: true)
                textInput("登录账号", text: $model.config.username, field: .username)
            }

            VStack(alignment: .leading, spacing: 7) {
                fieldLabel("身份")
                sshIdentityPicker
                if let identity = selectedIdentity {
                    identitySummary(identity)
                    // 用户名优先级：握手只读会话用户名，身份用户名仅做预填
                    hintText("登录用户名以上方「用户名」为准；身份里的用户名只用于新建会话时预填。")
                } else {
                    hintText("不使用身份时，认证信息保存在本会话；推荐在「钥匙串」中创建可复用身份。")
                }
            }

            if model.config.identityID == nil {
                VStack(alignment: .leading, spacing: 7) {
                    fieldLabel("认证方式")
                    TermFlowStandardSegmentedPicker(
                        segments: [
                            TermFlowSegment(item: AuthMethod.password,
                                            title: AuthMethod.password.label,
                                            systemImage: "lock.fill"),
                            TermFlowSegment(item: AuthMethod.key,
                                            title: AuthMethod.key.label,
                                            systemImage: "key.fill")
                        ],
                        selection: $model.config.auth)
                }

                if model.config.auth == .password {
                    VStack(alignment: .leading, spacing: 5) {
                        fieldLabel("登录密码")
                        passwordInput(placeholder: model.isNew ? "留空则连接时输入，不保存" : "留空保持原密码")
                    }
                } else {
                    sshKeySection
                }
            }
        }
    }

    // MARK: SSH 私钥（v0.28.133：拖拽文件 / 粘贴原文 / 填写路径 / 口令）

    private var sshKeySection: some View {
        VStack(alignment: .leading, spacing: 8) {
            keyDropZone

            VStack(alignment: .leading, spacing: 5) {
                Label("或粘贴私钥内容", systemImage: "key")
                    .font(.system(size: 11))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                privateKeyEditor
                hintText(model.privateKeyText.isEmpty
                         ? "OpenSSH 格式私钥原文"
                         : "OpenSSH 格式私钥原文（保存后生效，优先于下方文件路径）")
            }

            keyPathDivider

            textInput("例：~/.ssh/my_server_key", text: $model.config.keyPath, field: .keyPath)

            VStack(alignment: .leading, spacing: 5) {
                fieldLabel("私钥口令")
                keyPassphraseInput
            }
        }
    }

    /// 拖拽区：拖入文件即写入路径，也可点击选择文件
    private var keyDropZone: some View {
        HStack(spacing: 12) {
            ZStack {
                Circle()
                    .fill(TermFlowPalette.accent.opacity(keyDropTargeted ? 0.20 : 0.10))
                    .frame(width: 30, height: 30)
                Image(systemName: "key")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(TermFlowPalette.accent)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(keyDropTitle)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(TermFlowPalette.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(keyDropSubtitle)
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .frame(maxWidth: .infinity)
        .frame(height: 56)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(keyDropTargeted ? TermFlowPalette.accent.opacity(0.08)
                                      : TermFlowPalette.panelSubBackground.opacity(0.75))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(
                    keyDropTargeted ? TermFlowPalette.accent : TermFlowPalette.divider,
                    style: StrokeStyle(lineWidth: 1.5, dash: [5, 4])
                )
        )
        .contentShape(Rectangle())
        .clickableCursor()
        .onTapGesture { chooseKeyFile() }
        .dropDestination(for: URL.self) { urls, _ in
            guard let url = urls.first, url.isFileURL else { return false }
            acceptDroppedKey(url)
            return true
        } isTargeted: { targeting in
            keyDropTargeted = targeting
        }
        .help("把私钥文件拖到这里，或点击选择文件（支持 ed25519 / ECDSA）")
    }

    private var trimmedKeyPath: String {
        model.config.keyPath.trimmingCharacters(in: .whitespaces)
    }

    private var keyDropTitle: String {
        if !model.privateKeyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "已粘贴私钥内容"
        }
        if trimmedKeyPath.isEmpty { return "拖拽私钥文件到此处" }
        if ManagedKeyFile.isManaged(path: trimmedKeyPath) { return "已保存粘贴的私钥内容" }
        return (trimmedKeyPath as NSString).lastPathComponent
    }

    private var keyDropSubtitle: String {
        if !model.privateKeyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "保存后写入受管密钥文件（优先于下方路径）"
        }
        if trimmedKeyPath.isEmpty { return "支持 ed25519 / ECDSA 私钥，也可点击选择文件" }
        if ManagedKeyFile.isManaged(path: trimmedKeyPath) { return "本地受管密钥文件（仅本机，权限 0600）" }
        return trimmedKeyPath
    }

    /// 私钥原文输入（TextEditor 无占位符，用叠层文字模拟参考截图）
    private var privateKeyEditor: some View {
        ZStack(alignment: .topLeading) {
            TextEditor(text: $model.privateKeyText)
                .font(.system(size: 10.5, design: .monospaced))
                .scrollContentBackground(.hidden)
                .padding(.horizontal, 5)
                .padding(.vertical, 4)
            if model.privateKeyText.isEmpty {
                Text("-----BEGIN OPENSSH PRIVATE KEY-----\n...")
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 9)
                    .allowsHitTesting(false)
            }
        }
        .frame(height: 64)
        .background(
            RoundedRectangle(cornerRadius: 8).fill(TermFlowPalette.panelSubBackground)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8).strokeBorder(TermFlowPalette.divider)
        )
    }

    private var keyPathDivider: some View {
        HStack(spacing: 10) {
            Rectangle().fill(TermFlowPalette.divider).frame(height: 1)
            Text("或填写文件路径")
                .font(.system(size: 10))
                .foregroundStyle(TermFlowPalette.textTertiary)
                .fixedSize()
            Rectangle().fill(TermFlowPalette.divider).frame(height: 1)
        }
    }

    private var keyPassphraseInput: some View {
        HStack(spacing: 6) {
            Group {
                if revealPassphrase {
                    TextField("私钥文件带口令加密时填写，不加密可留空",
                              text: $model.keyPassphraseInput)
                } else {
                    SecureField("私钥文件带口令加密时填写，不加密可留空",
                                text: $model.keyPassphraseInput)
                }
            }
            .textFieldStyle(.roundedBorder)
            .controlSize(.large)

            TermFlowIconButton(
                systemImage: revealPassphrase ? "eye.slash" : "eye",
                size: .compact,
                help: revealPassphrase ? "隐藏口令" : "显示口令"
            ) {
                revealPassphrase.toggle()
            }
        }
    }

    private func acceptDroppedKey(_ url: URL) {
        // 拖入文件：路径生效，清空粘贴内容，避免两处来源同时存在
        model.config.keyPath = url.path
        model.privateKeyText = ""
    }

    // MARK: Telnet

    private var telnetConnectionCard: some View {
        card {
            cardHeader("连接信息", icon: "network")

            nameGroupRow()

            hostPortRow(hostPlaceholder: "192.168.1.1",
                        portPlaceholder: "23（默认）")

            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 5) {
                    fieldLabel("登录用户名")
                    textInput("root", text: $model.config.username, field: .username)
                }
                VStack(alignment: .leading, spacing: 5) {
                    fieldLabel("终端编码")
                    Menu {
                        ForEach(Self.terminalEncodings, id: \.self) { encoding in
                            Button(encoding) { model.config.protoSettings.terminalEncoding = encoding }
                        }
                    } label: {
                        TermFlowMenuLabel(title: model.config.protoSettings.terminalEncoding)
                    }
                    .menuStyle(.button).buttonStyle(.plain)
                    .menuIndicator(.hidden).clickableCursor()
                }
                .frame(width: 160)
            }

            VStack(alignment: .leading, spacing: 5) {
                fieldLabel("登录密码")
                passwordInput(placeholder: model.isNew ? "留空则在登录提示时手动输入" : "留空保持原密码")
            }

            warningText("Telnet 明文传输，仅在可信内网使用")
        }
    }

    // MARK: 串口

    private var serialConnectionCard: some View {
        card {
            cardHeader("串口连接", icon: "cable.connector")

            nameGroupRow()

            VStack(alignment: .leading, spacing: 5) {
                fieldLabel("串口路径", required: true)
                SerialPortPicker(path: $model.config.protoSettings.serialPath)
            }

            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 5) {
                    fieldLabel("波特率")
                    baudMenu
                }
                VStack(alignment: .leading, spacing: 5) {
                    fieldLabel("终端编码")
                    Menu {
                        ForEach(Self.terminalEncodings, id: \.self) { encoding in
                            Button(encoding) { model.config.protoSettings.terminalEncoding = encoding }
                        }
                    } label: {
                        TermFlowMenuLabel(title: model.config.protoSettings.terminalEncoding)
                    }
                    .menuStyle(.button).buttonStyle(.plain)
                    .menuIndicator(.hidden).clickableCursor()
                }
            }

            // v0.32.0 Phase B 补充审计：串口实时补全默认禁用——
            // 半双工混叠与慢回显（9600 等）尚未实机验证，显式开启视为实验性使用。
            // 仅对「命令环境 = 网络设备」的串口会话生效；Telnet 不经此开关。
            VStack(alignment: .leading, spacing: 4) {
                Toggle("终端补全（实验性）", isOn: Binding(
                    get: { model.config.protoSettings.serialCommandSuggestionEnabled == true },
                    set: { model.config.protoSettings.serialCommandSuggestionEnabled = $0 }
                ))
                .font(.system(size: 11))
                .toggleStyle(.checkbox)
                hintText("串口为半双工线路，设备输出与输入回显可能混叠；9600 波特率慢回显尚未实机验证。"
                         + "默认关闭——仅在「快捷命令环境」指定了网络设备且明确接受风险时开启。")
            }
        }
    }

    private var baudMenu: some View {
        Menu {
            ForEach(Self.baudRates, id: \.self) { rate in
                Button("\(rate)") { model.config.protoSettings.baudRate = rate }
            }
        } label: {
            TermFlowMenuLabel(title: "\(model.config.protoSettings.baudRate)")
        }
        .menuStyle(.button).buttonStyle(.plain)
        .menuIndicator(.hidden).clickableCursor()
    }

    // MARK: RDP

    private var rdpConnectionCard: some View {
        card {
            cardHeader("远程桌面连接", icon: "display")

            nameGroupRow()

            hostPortRow(hostPlaceholder: "192.168.1.100",
                        portPlaceholder: "3389（默认）")

            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 5) {
                    fieldLabel("用户名")
                    textInput("Windows 账号", text: $model.config.username, field: .username)
                }
                VStack(alignment: .leading, spacing: 5) {
                    fieldLabel("域（可选）")
                    textInput("CORP", text: $model.config.protoSettings.domain, field: .domain)
                }
                .frame(width: 170)
            }

            VStack(alignment: .leading, spacing: 5) {
                fieldLabel("登录密码")
                passwordInput(placeholder: rdpCredential == nil
                              ? (model.isNew ? "留空则连接时输入" : "留空保持原密码")
                              : "留空保持共享凭据密码")
            }

            VStack(alignment: .leading, spacing: 5) {
                fieldLabel("凭据引用（可选）")
                rdpCredentialPicker
                if let credential = rdpCredential {
                    hintText("密码将保存到凭据「\(credential.name)」，多个 RDP 会话可复用。")
                }
            }

            rdpDriveSharesSection

            hintText("连接远程桌面；分辨率、缩放与多显示器等显示选项在连接后的工具栏「显示」面板中调整，"
                     + "这里只保存连接参数。")
        }
    }

    // MARK: RDP 本地共享目录（TF-RDP-RDPDR-02）

    private var rdpShares: [RDPDriveShare] {
        model.config.protoSettings.rdpDriveShares ?? []
    }

    /// 编辑绑定（模型字段为 Optional 以兼容旧 JSON；空数组归一化为 nil）。
    private var rdpSharesBinding: Binding<[RDPDriveShare]> {
        Binding(
            get: { model.config.protoSettings.rdpDriveShares ?? [] },
            set: { model.config.protoSettings.rdpDriveShares = $0.isEmpty ? nil : $0 }
        )
    }

    private var hasUnavailableRDPShare: Bool {
        rdpShares.contains {
            RDPDriveMapping.availability(forPath: $0.path) != .available
        }
    }

    private var rdpDriveSharesSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                fieldLabel("本地共享目录")
                Spacer(minLength: 8)
                Text("\(rdpShares.count)/\(RDPDriveMapping.maxShares)")
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                TermFlowSecondaryButton("添加目录…") { addRDPDriveShares() }
                    .disabled(rdpShares.count >= RDPDriveMapping.maxShares)
            }

            if rdpShares.isEmpty {
                Text("未共享。仅共享你显式添加的目录，不默认共享主目录或整盘。")
                    .font(.system(size: 11))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                    .padding(.vertical, 2)
            } else {
                VStack(spacing: 6) {
                    ForEach(rdpSharesBinding) { $share in
                        rdpDriveShareRow($share)
                    }
                }
            }

            if hasUnavailableRDPShare {
                Button("移除路径不可用的共享") { removeUnavailableRDPShares() }
                    .buttonStyle(.borderless)
                    .controlSize(.small)
            }

            hintText("共享名会显示在 Windows 资源管理器；只读在 Rust 文件操作层强制拦截，断开即卸载。")
                .help("共享名会显示在 Windows 资源管理器中（大小写不敏感重名自动加 -2）。"
                      + "连接后由 rdpdr 按添加顺序分配 deviceID（0 起），运行时映射状态见会话状态条。"
                      + "每个目录可单独勾选只读；只读在 Rust 文件操作层强制拦截写/删/改/锁，不是 UI 假开关。"
                      + "断开连接即卸载。")
        }
    }

    private func rdpDriveShareRow(_ share: Binding<RDPDriveShare>) -> some View {
        let availability = RDPDriveMapping.availability(forPath: share.wrappedValue.path)
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                TextField("共享名", text: share.shareName)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 11))
                    .frame(width: 168)
                    .help("Windows 中可见的共享名；留空则按目录名自动生成")
                Text(availability.title)
                    .font(.system(size: 10))
                    .foregroundStyle(availability == .available
                                     ? TermFlowPalette.statusOK : TermFlowPalette.statusWarn)
                Toggle("只读", isOn: share.readOnly)
                    .toggleStyle(.checkbox)
                    .font(.system(size: 11))
                    .help("只读映射：远端拒绝写入/删除/改名/锁")
                Spacer(minLength: 6)
                Button("更换…") {
                    chooseRDPDriveDirectory(for: share.wrappedValue.id)
                }
                .controlSize(.small)
                Button("移除") {
                    removeRDPDriveShare(id: share.wrappedValue.id)
                }
                .controlSize(.small)
            }
            Text(share.wrappedValue.path)
                .font(.system(size: 10))
                .foregroundStyle(TermFlowPalette.textSecondary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 7)
                .fill(TermFlowPalette.controlBackground.opacity(0.55))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7)
                .strokeBorder(TermFlowPalette.divider)
        )
    }

    // MARK: VNC

    private var vncConnectionCard: some View {
        card {
            cardHeader("VNC 远程桌面", icon: "display")

            nameGroupRow()

            // 统一两列等宽：不再出现「画质固定 150、显示模式自适应」的错位
            HStack(alignment: .top, spacing: EditorMetrics.rowSpacing) {
                VStack(alignment: .leading, spacing: EditorMetrics.fieldSpacing) {
                    fieldLabel("显示模式")
                    Menu {
                        Button("适应窗口") { model.config.protoSettings.displayMode = "fit" }
                        Button("清晰优先") { model.config.protoSettings.displayMode = "sharp" }
                        Button("原始大小") { model.config.protoSettings.displayMode = "actual" }
                    } label: {
                        TermFlowMenuLabel(title: Self.displayModeLabel(model.config.protoSettings.displayMode))
                    }
                    .menuStyle(.button).buttonStyle(.plain)
                    .menuIndicator(.hidden).clickableCursor()
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                VStack(alignment: .leading, spacing: EditorMetrics.fieldSpacing) {
                    fieldLabel("画质")
                    Menu {
                        Button("高质量") { model.config.protoSettings.quality = "high" }
                        Button("均衡") { model.config.protoSettings.quality = "balanced" }
                        Button("低带宽") { model.config.protoSettings.quality = "low" }
                    } label: {
                        TermFlowMenuLabel(title: Self.qualityLabel(model.config.protoSettings.quality))
                    }
                    .menuStyle(.button).buttonStyle(.plain)
                    .menuIndicator(.hidden).clickableCursor()
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            hostPortRow(hostPlaceholder: "192.168.1.100",
                        portPlaceholder: "5900（默认）")

            targetPlatformRow

            VStack(alignment: .leading, spacing: 5) {
                fieldLabel("登录账号（macOS 用户名）")
                textInput("例如 xbcmz", text: $model.config.username, field: .username)
                hintText("macOS 屏幕共享需填账号短名；第三方 VNC 可留空。")
                    .help("macOS「屏幕共享」走账户登录（ARD）时必须填目标 Mac 的账号短名；"
                          + "用 VNC 专用密码的第三方服务端（TigerVNC 等）可留空。")
            }

            VStack(alignment: .leading, spacing: 5) {
                fieldLabel("VNC 密码（可选）")
                passwordInput(placeholder: model.isNew ? "留空则连接时输入" : "留空保持原密码")
                hintText("最多 8 位；ARD 账户登录时填该账户登录密码。")
                    .help("VNC 协议密码（security type 2）最多 8 位；"
                          + "macOS 账户登录（ARD）请填该账户的登录密码，不受 8 位限制。")
            }

            VStack(alignment: .leading, spacing: 6) {
                fieldLabel("连接模式")
                // 与本页其它开关（收藏 / 只读映射 / 终端补全）统一为复选框，
                // 不再混用系统 switch（TF-UI-AUDIT-02）
                Toggle("只读观看（关闭为可交互）", isOn: $model.config.protoSettings.viewOnly)
                    .font(.system(size: 11))
                    .toggleStyle(.checkbox)
                Toggle("剪贴板同步（本地 ↔ 远端）", isOn: Binding(
                    get: { model.config.protoSettings.vncClipboardSync ?? true },
                    set: { model.config.protoSettings.vncClipboardSync = $0 }
                ))
                .font(.system(size: 11))
                .toggleStyle(.checkbox)
                Toggle("持续更新推送（Continuous Updates）", isOn: Binding(
                    get: { model.config.protoSettings.vncContinuousUpdates ?? true },
                    set: { model.config.protoSettings.vncContinuousUpdates = $0 }
                ))
                .font(.system(size: 11))
                .toggleStyle(.checkbox)
            }
            hintText("推送与剪贴板随连接生效；卡顿时可关闭推送改为逐帧拉取。")
                .help("持续更新推送默认开启：服务端主动推送画面，减少逐帧请求的往返延迟；"
                      + "若网络/解码跟不上出现卡顿可关闭，改回客户端逐帧拉取。"
                      + "剪贴板同步随连接建立生效，服务端未提供剪贴板通道时不会生效。")

            hintText("目标机需运行 VNC 服务端（如 TigerVNC / TightVNC，默认端口 5900）。")
        }
    }

    // MARK: - 可选设置

    private var optionalCard: some View {
        VStack(spacing: 0) {
            Button {
                withAnimation(.easeInOut(duration: 0.18)) {
                    showOptional.toggle()
                }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "slider.horizontal.3")
                        .font(.system(size: 11))
                        .foregroundStyle(TermFlowPalette.textSecondary)
                    Text(selectedProtocol == .ssh ? "可选设置" : "高级选项")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(TermFlowPalette.textPrimary)
                    Text(optionalSummary)
                        .font(.system(size: 10))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                    Spacer(minLength: 8)
                    Text(showOptional ? "收起" : "展开")
                        .font(.system(size: 10))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                        .rotationEffect(.degrees(showOptional ? 180 : 0))
                }
                .padding(.horizontal, 14)
                .frame(height: 40)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain).clickableCursor()

            if showOptional {
                Rectangle()
                    .fill(TermFlowPalette.divider)
                    .frame(height: 1)

                VStack(alignment: .leading, spacing: 18) {
                    optionalContent
                }
                .padding(14)
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(TermFlowPalette.panelBackground)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(TermFlowPalette.divider)
        )
    }

    private var optionalSummary: String {
        switch selectedProtocol {
        case .ssh: return "跳板机 · 代理 · 登录命令 · 超时 · 备注"
        case .telnet: return "终端类型 · 超时 · 收藏"
        case .serial: return "数据位 / 停止位 / 校验位 / 流控"
        case .rdp: return "超时 · 网关 · 备注 · 收藏"
        case .vnc: return "超时 · 备注 · 文件备用连接"
        }
    }

    @ViewBuilder
    private var optionalContent: some View {
        VStack(alignment: .leading, spacing: 18) {
            switch selectedProtocol {
            case .ssh: sshOptionalContent
            case .telnet: telnetOptionalContent
            case .serial: serialOptionalContent
            case .rdp: rdpOptionalContent
            case .vnc: vncOptionalContent
            }

            // v0.31.0 命令中心：快捷命令上下文手动指定
            // （SSH/Telnet/串口指定设备环境与厂商，SSH 额外指定 Shell，VNC 指定桌面环境）
            if selectedProtocol != .rdp {
                commandContextSection
            }
        }
    }

    // MARK: 命令上下文（快捷命令环境/厂商/Shell 手动指定）

    private var commandContextSection: some View {
        advancedGroup("快捷命令环境", icon: "sparkles",
                      hint: selectedProtocol == .vnc
                      ? "未识别时只显示跨平台通用桌面动作；指定后按桌面系统过滤"
                      : "未指定时按自动识别（SSH 依据系统探测）过滤；网络设备与精简环境建议手动指定") {
            HStack(spacing: 10) {
                environmentMenu
                if selectedProtocol != .vnc {
                    vendorMenu
                }
                if selectedProtocol == .ssh {
                    shellMenu
                    initMenu
                }
            }
        }
    }

    private var environmentMenu: some View {
        let options: [TargetEnvironment?] = selectedProtocol == .vnc
            ? [nil, .windowsDesktop, .linuxDesktop, .macosDesktop, .unknownDesktop]
            : [nil, .linuxPosix, .linuxBusybox,
               .ciscoIOS, .huaweiVRP, .h3cComware, .ruijieRGOS]
        let current = model.config.protoSettings.commandEnvironment
            .flatMap { TargetEnvironment(rawValue: $0) }
        return Menu {
            ForEach(Array(options.enumerated()), id: \.offset) { _, option in
                Button {
                    model.config.protoSettings.commandEnvironment = option?.rawValue
                } label: {
                    if option == current {
                        Label(environmentMenuTitle(option), systemImage: "checkmark")
                    } else {
                        Text(environmentMenuTitle(option))
                    }
                }
            }
        } label: {
            TermFlowMenuLabel(title: environmentMenuTitle(current))
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .clickableCursor()
        .fixedSize()
    }

    private func environmentMenuTitle(_ option: TargetEnvironment?) -> String {
        guard let option else {
            return selectedProtocol == .vnc ? "未识别（通用动作）" : "自动识别"
        }
        return option.label
    }

    private var vendorMenu: some View {
        let current = model.config.protoSettings.commandVendor
            .flatMap { DeviceVendor(rawValue: $0) }
        let options: [DeviceVendor?] = [nil, .linux, .cisco, .huawei, .h3c, .ruijie]
        return Menu {
            ForEach(Array(options.enumerated()), id: \.offset) { _, option in
                Button {
                    model.config.protoSettings.commandVendor = option?.rawValue
                } label: {
                    if option == current {
                        Label(option?.label ?? "自动", systemImage: "checkmark")
                    } else {
                        Text(option?.label ?? "自动")
                    }
                }
            }
        } label: {
            TermFlowMenuLabel(title: current?.label ?? "厂商：自动")
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .clickableCursor()
        .fixedSize()
    }

    private var shellMenu: some View {
        let current = model.config.protoSettings.commandShell
            .flatMap { ShellType(rawValue: $0) }
        let options: [ShellType?] = [nil, .bash, .zsh, .sh, .dash, .ash, .fish]
        return Menu {
            ForEach(Array(options.enumerated()), id: \.offset) { _, option in
                Button {
                    model.config.protoSettings.commandShell = option?.rawValue
                } label: {
                    if option == current {
                        Label(option?.label ?? "未识别", systemImage: "checkmark")
                    } else {
                        Text(option?.label ?? "未识别")
                    }
                }
            }
        } label: {
            TermFlowMenuLabel(title: "Shell：\(current?.label ?? "未识别")")
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .clickableCursor()
        .fixedSize()
    }

    /// init 系统手动指定（v0.31.1）：systemd 依赖命令的显示只认实测/手动信号；
    /// 未指定时依赖监控采集实测 PID 1 自动填充
    private var initMenu: some View {
        let current = model.config.protoSettings.commandInit
        let options: [(value: String?, title: String)] = [
            (nil, "自动识别"), ("systemd", "systemd"), ("init", "传统 init"), ("openrc", "OpenRC"),
        ]
        return Menu {
            ForEach(Array(options.enumerated()), id: \.offset) { _, option in
                Button {
                    model.config.protoSettings.commandInit = option.value
                } label: {
                    if option.value == current {
                        Label(option.title, systemImage: "checkmark")
                    } else {
                        Text(option.title)
                    }
                }
            }
        } label: {
            let title = current.flatMap { value in
                options.first { $0.value == value }?.title ?? value
            } ?? "自动识别"
            return TermFlowMenuLabel(title: "init：\(title)")
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .clickableCursor()
        .fixedSize()
        .help("systemd 相关命令（如服务状态、日志）只在实测到 systemd 或手动指定后显示")
    }

    @ViewBuilder
    private var sshOptionalContent: some View {
        advancedGroup("跳板机", icon: "arrow.triangle.branch",
                      hint: "按顺序经过跳板机连接目标服务器；跳板机自身可再设跳板，形成多级跳板链。") {
            TermFlowMenuPicker(
                items: [UUID?.none] + availableJumpHosts.map { Optional($0.id) },
                selection: $model.config.jumpSessionID,
                title: { id in
                    guard let id, let host = availableJumpHosts.first(where: { $0.id == id })
                    else { return "直接连接" }
                    return host.displayName
                }
            )
        }

        advancedGroup("代理", icon: "network.badge.shield.half.filled",
                      hint: "代理只改变 SSH 的 TCP 到达路径；主机密钥仍按目标主机校验。存在跳板链时只有最外层跳板使用代理。") {
            Menu {
                Button("直连（不使用代理）") {
                    model.config.proxyMode = .direct
                    model.config.proxyProfileID = nil
                }
                let profiles = appState.keychain.proxyProfiles.filter { $0.enabled }
                if !profiles.isEmpty { Divider() }
                ForEach(profiles) { profile in
                    Button {
                        model.config.proxyMode = .profile
                        model.config.proxyProfileID = profile.id
                    } label: {
                        Text("\(profile.name) · \(profile.kind.label)")
                    }
                }
            } label: {
                TermFlowMenuLabel(title: proxySelectionTitle)
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .clickableCursor()

            if let profile = selectedProxyProfile {
                if !profile.enabled {
                    warningText("该代理配置已禁用，连接会明确报错（不会静默直连）。")
                } else if !profile.validationIssues().isEmpty {
                    warningText("代理配置不完整：\(profile.validationIssues().joined(separator: "；"))")
                }
            } else if model.config.proxyMode == .profile {
                warningText("引用的代理配置已不存在，连接会明确报错。")
            }
        }

        // 端口转发（仅已有会话可编辑：新会话尚未落库，规则无处归属）
        if !model.isNew {
            sshForwardSection
        }

        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                fieldLabel("登录后执行命令", icon: "terminal")
                localOnlyBadge
                Spacer(minLength: 4)
                Text("\(model.config.loginCommand.count) / 8,192")
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundStyle(TermFlowPalette.textTertiary)
            }

            ZStack(alignment: .topLeading) {
                if model.config.loginCommand.isEmpty {
                    Text("例如：cd /opt/app")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 8)
                }
                TextEditor(text: $model.config.loginCommand)
                    .font(.system(size: 11, design: .monospaced))
                    .scrollContentBackground(.hidden)
                    .padding(4)
                    .frame(height: 64)
            }
            .background(
                RoundedRectangle(cornerRadius: 7)
                    .fill(TermFlowPalette.panelSubBackground)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7)
                    .strokeBorder(TermFlowPalette.divider)
            )

            hintText("仅本机保存，不参与云同步；普通 SSH 新终端就绪后执行一次，自动重连不执行。支持多行命令。")
        }
        .onChange(of: model.config.loginCommand) { _, newValue in
            if newValue.count > 8192 {
                model.config.loginCommand = String(newValue.prefix(8192))
            }
        }

        advancedGroup("连接超时", icon: "clock",
                      hint: "SSH 建连等待上限，3–300 秒，默认 30 秒；网络较慢时可适当加大。") {
            HStack(spacing: 8) {
                TextField("30", value: $model.config.connectTimeoutSeconds, format: .number)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.large)
                    .frame(width: EditorMetrics.portWidth)
                Text("秒")
                    .font(.system(size: 11))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                Spacer(minLength: 0)
            }
        }

        advancedGroup("备注", icon: "note.text") {
            noteEditor
        }

        Toggle("收藏（会话列表中置顶）", isOn: $model.config.isFavorite)
            .font(.system(size: 11))
            .toggleStyle(.checkbox)
    }

    /// 会话配置内的端口转发（TF-OPS-WORKBENCH-02 §8.1）：
    /// 只做规则的创建 / 查看 / 删除，运行状态与 SOCKS5 认证仍在「端口转发」工作台管理。
    private var sshForwardSection: some View {
        let rules = appState.tunnels.rules(for: model.config.id)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                fieldLabel("端口转发", icon: "arrow.left.and.right.circle")
                Spacer(minLength: 4)
                Button("添加规则") { showForwardEditor = true }
                    .buttonStyle(TermFlowPageButtonStyle(kind: .standard))
                    .controlSize(.small)
                    .clickableCursor()
            }
            if rules.isEmpty {
                hintText("暂无规则。可在此创建本地 -L / 远程 -R / 动态 -D 转发；运行与 SOCKS5 认证在「端口转发」工作台管理。")
            } else {
                ForEach(rules) { rule in
                    HStack(spacing: 6) {
                        Image(systemName: rule.kind == .dynamic ? "network"
                              : (rule.kind == .remote ? "arrow.up.forward" : "arrow.down.forward"))
                            .font(.system(size: 9))
                            .foregroundStyle(TermFlowPalette.textSecondary)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(rule.name.isEmpty ? rule.kind.label : rule.name)
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(TermFlowPalette.textPrimary)
                                .lineLimit(1)
                            Text(forwardEndpointText(rule))
                                .font(.system(size: 8.5, design: .monospaced))
                                .foregroundStyle(TermFlowPalette.textTertiary)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 4)
                        if appState.tunnels.isRunning(rule) {
                            Text("运行中")
                                .font(.system(size: 8))
                                .foregroundStyle(TermFlowPalette.statusOK)
                        }
                        Button {
                            do {
                                try appState.tunnels.delete(rule)
                            } catch {
                                forwardError = "删除转发规则失败：\(error.localizedDescription)"
                            }
                        } label: {
                            Image(systemName: "trash")
                                .font(.system(size: 9))
                        }
                        .buttonStyle(.plain)
                        .clickableCursor()
                        .help("删除该转发规则")
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 4)
                    .background(TermFlowPalette.panelSubBackground.opacity(0.5))
                    .clipShape(RoundedRectangle(cornerRadius: 5))
                }
                hintText("运行中的规则不会因编辑会话而自动启动；请到「端口转发」工作台启动 / 停止。")
            }
            if let forwardError {
                warningText(forwardError)
            }
        }
        .sheet(isPresented: $showForwardEditor) {
            CompactForwardRuleEditor(sessionID: model.config.id,
                                     sessionName: model.config.displayName,
                                     onDone: { showForwardEditor = false },
                                     onError: { forwardError = $0 })
        }
    }

    private func forwardEndpointText(_ rule: OpsForwardRule) -> String {
        let listen = "\(rule.localHost):\(String(rule.localPort))"
        switch rule.kind {
        case .dynamic: return "\(listen) → SOCKS5"
        case .local: return "\(listen) → \(rule.remoteHost):\(String(rule.remotePort))"
        case .remote: return "远端 \(rule.remoteHost):\(String(rule.remotePort)) → \(listen)"
        }
    }

    @ViewBuilder
    private var telnetOptionalContent: some View {
        HStack(alignment: .top, spacing: 12) {
            advancedGroup("终端类型", icon: "terminal") {
                Menu {
                    ForEach(Self.terminalTypes, id: \.self) { type in
                        Button(type) { model.config.protoSettings.terminalType = type }
                    }
                } label: {
                    TermFlowMenuLabel(title: model.config.protoSettings.terminalType)
                }
                .menuStyle(.button).buttonStyle(.plain)
                .menuIndicator(.hidden).clickableCursor()
            }
            advancedGroup("连接超时（ms）", icon: "clock") {
                timeoutField
            }
            .frame(width: EditorMetrics.groupWidth)
        }

        Toggle("收藏（会话列表中置顶）", isOn: $model.config.isFavorite)
            .font(.system(size: 11))
            .toggleStyle(.checkbox)
    }

    @ViewBuilder
    private var serialOptionalContent: some View {
        HStack(alignment: .top, spacing: 12) {
            advancedGroup("数据位", icon: "number") {
                Menu {
                    ForEach([5, 6, 7, 8], id: \.self) { bits in
                        Button("\(bits)") { model.config.protoSettings.dataBits = bits }
                    }
                } label: {
                    TermFlowMenuLabel(title: "\(model.config.protoSettings.dataBits)")
                }
                .menuStyle(.button).buttonStyle(.plain)
                .menuIndicator(.hidden).clickableCursor()
            }
            advancedGroup("停止位", icon: "number") {
                Menu {
                    ForEach([1, 2], id: \.self) { bits in
                        Button("\(bits)") { model.config.protoSettings.stopBits = bits }
                    }
                } label: {
                    TermFlowMenuLabel(title: "\(model.config.protoSettings.stopBits)")
                }
                .menuStyle(.button).buttonStyle(.plain)
                .menuIndicator(.hidden).clickableCursor()
            }
        }

        HStack(alignment: .top, spacing: 12) {
            advancedGroup("校验位", icon: "checkmark.shield") {
                Menu {
                    ForEach(Self.parityOptions, id: \.value) { item in
                        Button(item.label) { model.config.protoSettings.parity = item.value }
                    }
                } label: {
                    TermFlowMenuLabel(title: Self.parityLabel(model.config.protoSettings.parity))
                }
                .menuStyle(.button).buttonStyle(.plain)
                .menuIndicator(.hidden).clickableCursor()
            }
            advancedGroup("流控", icon: "arrow.left.arrow.right") {
                Menu {
                    ForEach(Self.flowOptions, id: \.value) { item in
                        Button(item.label) { model.config.protoSettings.flowControl = item.value }
                    }
                } label: {
                    TermFlowMenuLabel(title: Self.flowLabel(model.config.protoSettings.flowControl))
                }
                .menuStyle(.button).buttonStyle(.plain)
                .menuIndicator(.hidden).clickableCursor()
            }
        }

        HStack(alignment: .top, spacing: 12) {
            advancedGroup("终端类型", icon: "terminal") {
                Menu {
                    ForEach(Self.terminalTypes, id: \.self) { type in
                        Button(type) { model.config.protoSettings.terminalType = type }
                    }
                } label: {
                    TermFlowMenuLabel(title: model.config.protoSettings.terminalType)
                }
                .menuStyle(.button).buttonStyle(.plain)
                .menuIndicator(.hidden).clickableCursor()
            }
            advancedGroup("连接超时（ms）", icon: "clock") {
                timeoutField
            }
            .frame(width: EditorMetrics.groupWidth)
        }

        Toggle("收藏（会话列表中置顶）", isOn: $model.config.isFavorite)
            .font(.system(size: 11))
            .toggleStyle(.checkbox)
    }

    @ViewBuilder
    private var rdpOptionalContent: some View {
        HStack(alignment: .top, spacing: 12) {
            advancedGroup("连接超时（ms）", icon: "clock") {
                timeoutField
            }
            .frame(width: EditorMetrics.groupWidth)
            advancedGroup("网关（预留）", icon: "network.badge.shield.half.filled") {
                textInput("rdp-gateway.example.com", text: $model.config.protoSettings.gateway, field: .domain)
            }
        }

        warningText("RDP 代理（HTTP / SOCKS5 / ProxyCommand）当前不可用：原生 RDP 引擎直连 TCP，没有代理通道。需要经代理访问时请改用 SSH 隧道或跳板机。")

        advancedGroup("备注", icon: "note.text") {
            noteEditor
        }

        Toggle("收藏（会话列表中置顶）", isOn: $model.config.isFavorite)
            .font(.system(size: 11))
            .toggleStyle(.checkbox)
    }

    @ViewBuilder
    private var vncOptionalContent: some View {
        advancedGroup("连接超时（ms）", icon: "clock") {
            timeoutField
        }
        .frame(width: EditorMetrics.groupWidth, alignment: .leading)

        advancedGroup("备注", icon: "note.text") {
            noteEditor
        }

        // P8-G：VNC 没有标准文件传输通道，备用方案必须由用户显式指定
        advancedGroup("文件传输备用连接", icon: "folder.badge.gearshape",
                      hint: "VNC（RFB）没有标准文件传输通道，文件操作需经一台 SSH/SFTP 服务器完成；需显式选择，不按主机名自动匹配。") {
            // 与页内其它下拉统一使用 TermFlowMenuLabel，不再用系统 popup（TF-UI-AUDIT-02）
            Menu {
                Button {
                    model.config.protoSettings.fileFallbackSessionID = nil
                } label: {
                    if model.config.protoSettings.fileFallbackSessionID == nil {
                        Label("不配置", systemImage: "checkmark")
                    } else {
                        Text("不配置")
                    }
                }
                if !fallbackCandidates.isEmpty { Divider() }
                ForEach(fallbackCandidates) { session in
                    Button {
                        model.config.protoSettings.fileFallbackSessionID = session.id
                    } label: {
                        let title = "\(session.displayName)（\(session.host):\(String(session.port))）"
                        if model.config.protoSettings.fileFallbackSessionID == session.id {
                            Label(title, systemImage: "checkmark")
                        } else {
                            Text(title)
                        }
                    }
                }
            } label: {
                TermFlowMenuLabel(title: fallbackSessionTitle)
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .clickableCursor()
        }

        Toggle("收藏（会话列表中置顶）", isOn: $model.config.isFavorite)
            .font(.system(size: 11))
            .toggleStyle(.checkbox)
    }

    /// 备用文件通道的菜单标题：未配置或引用的会话已删除时显示「不配置」
    private var fallbackSessionTitle: String {
        guard let id = model.config.protoSettings.fileFallbackSessionID,
              let session = fallbackCandidates.first(where: { $0.id == id })
        else { return "不配置" }
        return session.displayName
    }

    /// 可作备用文件通道的 SSH 配置（排除自己）
    private var fallbackCandidates: [SessionConfig] {
        appState.store.sessions
            .filter { $0.proto == .ssh && $0.id != model.config.id }
            .sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
    }

    private var noteEditor: some View {
        ZStack(alignment: .topLeading) {
            if model.config.note.isEmpty {
                Text("用途、负责人、注意事项…")
                    .font(.system(size: 11))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 8)
            }
            TextEditor(text: $model.config.note)
                .font(.system(size: 11))
                .scrollContentBackground(.hidden)
                .padding(4)
                .frame(height: 46)
        }
        .background(
            RoundedRectangle(cornerRadius: 7)
                .fill(TermFlowPalette.panelSubBackground)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7)
                .strokeBorder(TermFlowPalette.divider)
        )
    }

    private var timeoutField: some View {
        HStack(spacing: 8) {
            TextField("10000", value: $model.config.protoSettings.connectTimeoutMs, format: .number)
                .textFieldStyle(.roundedBorder)
                .controlSize(.large)
        }
    }

    // MARK: - 底栏

    private var footer: some View {
        VStack(spacing: 0) {
            Rectangle()
                .fill(TermFlowPalette.divider)
                .frame(height: 1)

            HStack(alignment: .center, spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Button {
                        runConnectionTest()
                    } label: {
                        HStack(spacing: 6) {
                            if testing {
                                ProgressView()
                                    .controlSize(.mini)
                            } else {
                                Image(systemName: "network")
                            }
                            Text(testing ? "测试中…" : "测试连接")
                        }
                        .font(.system(size: 12))
                        .foregroundStyle(TermFlowPalette.textSecondary)
                        .padding(.horizontal, 12)
                        .frame(height: 30)
                        .background(Capsule().fill(TermFlowPalette.segmentTrack))
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(testing || !canRunTest)
                    .clickableCursor()

                    if let result = testResult {
                        Label(result.message,
                              systemImage: result.reachable ? "checkmark.circle.fill" : "xmark.octagon.fill")
                            .font(.system(size: 10))
                            .foregroundStyle(result.reachable ? TermFlowPalette.statusOK : TermFlowPalette.statusError)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }

                Spacer(minLength: 12)

                // 底部动作组：取消 / 保存并连接都用带边框的胶囊按钮，
                // 避免此前 borderless 看起来像纯文字、与主按钮层级混乱
                HStack(spacing: 8) {
                    Button("取消") { appState.activeSheet = nil }
                        .buttonStyle(.bordered)
                        .buttonBorderShape(.capsule)
                        .controlSize(.large)
                        .keyboardShortcut(.cancelAction)

                    if !model.isNew {
                        Button {
                            appState.saveAndConnect(model)
                        } label: {
                            Label("保存并连接", systemImage: "play.fill")
                                .labelStyle(.titleAndIcon)
                        }
                        .buttonStyle(.bordered)
                        .buttonBorderShape(.capsule)
                        .controlSize(.large)
                        .tint(TermFlowPalette.accent)
                        .disabled(!model.isValid)
                        .keyboardShortcut(.return, modifiers: .command)
                        .help("保存修改后立即发起连接（⌘↩）")
                    }

                    TermFlowPrimaryButton(
                        model.isNew ? "创建" : "保存",
                        systemImage: "checkmark",
                        controlSize: .large
                    ) {
                        appState.saveEditor(model)
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!model.isValid)
                    .buttonBorderShape(.capsule)
                }
                .fixedSize()
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .background(TermFlowPalette.panelSubBackground)
    }

    // MARK: - 通用控件

    /// 会话编辑器统一尺寸（TF-UI-AUDIT-01）：字段间距、标签宽度、卡片内边距集中在这里，
    /// 避免各协议卡片各自写 spacing / width 导致基线不齐。
    private enum EditorMetrics {
        static let cardPadding: CGFloat = 14
        static let cardSpacing: CGFloat = 12
        static let fieldSpacing: CGFloat = 5
        static let rowSpacing: CGFloat = 12
        /// 行内菜单字段的标签宽度（目标系统 / 显示模式等）
        static let labelWidth: CGFloat = 72
        static let portWidth: CGFloat = 110
        static let groupWidth: CGFloat = 170
    }

    /// 行内菜单字段：左标签定宽、右侧控件占满剩余宽度（不再出现各卡片控件宽度不一）
    private func labeledRow<Content: View>(_ label: String,
                                           @ViewBuilder content: () -> Content) -> some View {
        HStack(alignment: .center, spacing: 10) {
            Text(label)
                .font(.system(size: 11))
                .foregroundStyle(TermFlowPalette.textSecondary)
                .frame(width: EditorMetrics.labelWidth, alignment: .leading)
            content()
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func card<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: EditorMetrics.cardSpacing) {
            content()
        }
        .padding(EditorMetrics.cardPadding)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(TermFlowPalette.panelBackground)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(TermFlowPalette.divider)
        )
    }

    private func cardHeader(_ title: String, icon: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: icon)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(TermFlowPalette.accent)
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(TermFlowPalette.textSecondary)
            Spacer(minLength: 0)
        }
    }

    /// 名称 + 分组：与 Netcatty 的「通用」信息同层，建会话时就能归组，
    /// 不再埋在「高级选项」里；分组仍可在会话列表拖拽调整。
    private func nameGroupRow() -> some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 5) {
                fieldLabel("名称")
                textInput("留空自动生成", text: $model.config.name, field: .name)
            }
            VStack(alignment: .leading, spacing: 5) {
                fieldLabel("分组")
                textInput("如：生产环境", text: $model.config.group, field: .group)
            }
            .frame(width: EditorMetrics.groupWidth)
        }
    }

    /// 目标系统（TF-NETCATTY-02）：显式声明被登录/被控端系统。
    ///
    /// 只影响会话 logo、VNC 桌面动作集合与命令环境推断，不影响传输性能。
    /// 采用行内菜单（标签定宽 + 控件占满），与显示模式/画质保持同一基线。
    private var targetPlatformRow: some View {
        labeledRow("目标系统") {
            Menu {
                ForEach(TargetPlatform.allCases, id: \.self) { platform in
                    Button {
                        model.config.protoSettings.targetPlatform =
                            platform == .auto ? nil : platform.rawValue
                    } label: {
                        if platform == selectedTargetPlatform {
                            Label(platform.label, systemImage: "checkmark")
                        } else {
                            Text(platform.label)
                        }
                    }
                }
            } label: {
                TermFlowMenuLabel(title: selectedTargetPlatform.label)
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .clickableCursor()
            .help("显式指定后，会话标签与工具栏显示对应系统图标，并据此确定 VNC 桌面动作集合")
        }
    }

    private var selectedTargetPlatform: TargetPlatform {
        if let raw = model.config.protoSettings.targetPlatform,
           let platform = TargetPlatform(rawValue: raw) {
            return platform
        }
        return .auto
    }

    private func hostPortRow(hostPlaceholder: String, portPlaceholder: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 5) {
                fieldLabel("主机", required: true)
                textInput(hostPlaceholder, text: $model.config.host, field: .host)
            }
            VStack(alignment: .leading, spacing: 5) {
                fieldLabel("端口")
                textInput(portPlaceholder, text: $model.portText, field: .port)
            }
            .frame(width: EditorMetrics.portWidth)
        }
    }

    /// 唯一的字段标题实现：普通字段用 secondary 常规字重；
    /// 传 icon 时表示分组标题（primary + semibold + 强调色图标），层级清晰但代码只有一份。
    private func fieldLabel(_ text: String, required: Bool = false, icon: String? = nil) -> some View {
        HStack(spacing: 4) {
            if let icon {
                Image(systemName: icon)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(TermFlowPalette.accent)
            }
            Text(text)
                .font(.system(size: 11, weight: icon == nil ? .regular : .semibold))
                .foregroundStyle(icon == nil ? TermFlowPalette.textSecondary : TermFlowPalette.textPrimary)
            if required {
                Text("*")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(TermFlowPalette.statusError)
            }
            Spacer(minLength: 0)
        }
    }

    /// 高级项分组：统一「图标标题 + 说明 + 表单」结构（TF-UI-AUDIT-01）
    private func advancedGroup<Content: View>(_ title: String,
                                              icon: String,
                                              hint: String? = nil,
                                              @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            fieldLabel(title, icon: icon)
            if let hint {
                hintText(hint)
            }
            content()
        }
    }

    private func hintText(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 10))
            .foregroundStyle(TermFlowPalette.textTertiary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func warningText(_ text: String) -> some View {
        Label(text, systemImage: "exclamationmark.triangle.fill")
            .font(.system(size: 10))
            .foregroundStyle(TermFlowPalette.statusWarn)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var localOnlyBadge: some View {
        HStack(spacing: 3) {
            Image(systemName: "lock.fill")
                .font(.system(size: 8, weight: .semibold))
            Text("仅本机")
                .font(.system(size: 9, weight: .medium))
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(Capsule().fill(TermFlowPalette.accent.opacity(0.12)))
        .foregroundStyle(TermFlowPalette.accent)
    }

    private func textInput(_ placeholder: String,
                           text: Binding<String>,
                           field: Field) -> some View {
        TextField(placeholder, text: text)
            .textFieldStyle(.roundedBorder)
            .controlSize(.large)
            .focused($focusedField, equals: field)
    }

    private func passwordInput(placeholder: String) -> some View {
        HStack(spacing: 6) {
            if revealPassword {
                TextField(placeholder, text: $model.passwordInput)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.large)
                    .focused($focusedField, equals: .password)
            } else {
                SecureField(placeholder, text: $model.passwordInput)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.large)
                    .focused($focusedField, equals: .password)
            }

            TermFlowIconButton(
                systemImage: revealPassword ? "eye.slash" : "eye",
                size: .compact,
                help: revealPassword ? "隐藏密码" : "显示密码"
            ) {
                revealPassword.toggle()
            }
        }
    }

    // MARK: - 钥匙串引用（TF-OPS-01 Phase 2）

    private var selectedProxyProfile: OpsProxyProfile? {
        guard model.config.proxyMode == .profile,
              let id = model.config.proxyProfileID else { return nil }
        return appState.keychain.proxyProfiles.first { $0.id == id }
    }

    private var proxySelectionTitle: String {
        guard model.config.proxyMode == .profile else { return "直连" }
        guard let profile = selectedProxyProfile else { return "代理（引用已失效）" }
        return "\(profile.name) · \(profile.kind.label)"
    }

    private var selectedIdentity: OpsIdentity? {
        guard let id = model.config.identityID else { return nil }
        return appState.keychain.identities.first { $0.id == id }
    }

    private var sshIdentityPicker: some View {
        Menu {
            Button("不使用身份（本会话直接配置）") {
                model.config.identityID = nil
            }
            if !appState.keychain.identities.isEmpty {
                Divider()
            }
            ForEach(appState.keychain.identities) { identity in
                Button {
                    applyIdentity(identity)
                } label: {
                    Text("\(identity.name) · \(identity.username)")
                }
            }
        } label: {
            TermFlowMenuLabel(
                title: selectedIdentity.map { "\($0.name) · \($0.username)" } ?? "不使用身份"
            )
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .clickableCursor()
    }

    private func applyIdentity(_ identity: OpsIdentity) {
        model.config.identityID = identity.id
        // 用户名优先级：握手始终用 SessionConfig.username；
        // 身份用户名只在会话用户名为空时预填，避免覆盖用户已填的登录账号。
        if model.config.username.trimmingCharacters(in: .whitespaces).isEmpty {
            model.config.username = identity.username
        }
        switch identity.authType {
        case .password:
            model.config.auth = .password
        case .key, .certificate, .agent:
            model.config.auth = .key
        }
        // 身份接管凭据：清掉本会话的密钥/口令输入，避免复制
        model.config.keyPath = ""
        model.privateKeyText = ""
        model.passwordInput = ""
        model.keyPassphraseInput = ""
    }

    private func identitySummary(_ identity: OpsIdentity) -> some View {
        HStack(spacing: 8) {
            Image(systemName: identity.authType == .password ? "lock.fill" : "key.fill")
                .font(.system(size: 10))
                .foregroundStyle(TermFlowPalette.accent)
            Text(identity.authLabel)
                .font(.system(size: 11))
                .foregroundStyle(TermFlowPalette.textSecondary)
            Spacer(minLength: 0)
            if identity.authType == .agent {
                // 签名经 SSH_AUTH_SOCK 转发给本机 ssh-agent（私钥不出 agent 进程）
                Text("签名由本机 ssh-agent 完成")
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textTertiary)
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 30)
        .background(RoundedRectangle(cornerRadius: 7).fill(TermFlowPalette.panelSubBackground))
    }

    private var rdpCredential: OpsCredential? {
        guard let id = model.config.rdpCredentialID else { return nil }
        return appState.keychain.credentials.first { $0.id == id }
    }

    private var rdpCredentialPicker: some View {
        Menu {
            Button("不使用共享凭据（本会话保存）") {
                model.config.rdpCredentialID = nil
            }
            let candidates = appState.keychain.credentials.filter { $0.kind == .rdpPassword }
            if !candidates.isEmpty {
                Divider()
            }
            ForEach(candidates) { credential in
                Button {
                    model.config.rdpCredentialID = credential.id
                } label: {
                    Text(credential.name)
                }
            }
        } label: {
            TermFlowMenuLabel(title: rdpCredential?.name ?? "本会话保存")
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .clickableCursor()
    }

    // MARK: - 协议切换与默认值

    private func applyProtocolChange(from oldValue: SessionProtocol, to newValue: SessionProtocol) {
        model.config.proto = newValue
        let trimmed = model.portText.trimmingCharacters(in: .whitespaces)
        let oldDefault = oldValue.defaultPort.map(String.init) ?? ""
        if trimmed.isEmpty || trimmed == oldDefault {
            // 未自定义端口：清空输入，交给占位符展示该协议默认端口，避免跨协议带值
            model.portText = ""
            if let newDefault = newValue.defaultPort {
                model.config.port = newDefault
            }
        }
        if newValue == .serial, model.config.protoSettings.serialPath.isEmpty,
           let first = SerialPortEnumerator.enumerate().first {
            model.config.protoSettings.serialPath = first.path
        }
        testResult = nil
    }

    // MARK: - 测试连接与校验

    private var portValue: Int? {
        if selectedProtocol == .serial { return nil }
        let trimmed = model.portText.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { return selectedProtocol.defaultPort }
        guard let port = Int(trimmed), (1...65535).contains(port) else { return nil }
        return port
    }

    private var canRunTest: Bool {
        switch selectedProtocol {
        case .serial:
            return !model.config.protoSettings.serialPath.trimmingCharacters(in: .whitespaces).isEmpty
        default:
            return !model.config.host.trimmingCharacters(in: .whitespaces).isEmpty && portValue != nil
        }
    }

    private func runConnectionTest() {
        if selectedProtocol == .serial {
            let path = model.config.protoSettings.serialPath.trimmingCharacters(in: .whitespaces)
            testResult = SerialPortEnumerator.isAvailable(path)
                ? TCPProbe.Result(reachable: true, message: "串口可用：\(path)")
                : TCPProbe.Result(reachable: false, message: "串口不存在或已被占用")
            return
        }

        guard let port = portValue else {
            testResult = TCPProbe.Result(reachable: false, message: "端口需为 1–65535")
            return
        }
        let host = model.config.host.trimmingCharacters(in: .whitespaces)
        guard !host.isEmpty else {
            testResult = TCPProbe.Result(reachable: false, message: "请先填写主机地址")
            return
        }

        testing = true
        testResult = nil
        Task {
            let result = await Task.detached(priority: .userInitiated) {
                TCPProbe.probe(host: host, port: port)
            }.value
            testing = false
            testResult = result
        }
    }

    private var validationHint: (text: String, isError: Bool)? {
        if selectedProtocol == .serial {
            if model.config.protoSettings.serialPath.trimmingCharacters(in: .whitespaces).isEmpty {
                return ("串口路径为必填项", false)
            }
        } else {
            if model.config.host.trimmingCharacters(in: .whitespaces).isEmpty {
                return ("主机地址为必填项", false)
            }
            if selectedProtocol == .ssh,
               model.config.username.trimmingCharacters(in: .whitespaces).isEmpty {
                return ("用户名为必填项", false)
            }
            let trimmed = model.portText.trimmingCharacters(in: .whitespaces)
            if !trimmed.isEmpty, Int(trimmed).map({ (1...65535).contains($0) }) != true {
                return ("端口需为 1–65535", true)
            }
        }
        if selectedProtocol == .ssh {
            if !(3...300).contains(model.config.connectTimeoutSeconds) {
                return ("连接超时需为 3–300 秒", true)
            }
        } else if !(1_000...120_000).contains(model.config.protoSettings.connectTimeoutMs) {
            return ("连接超时需为 1000–120000 毫秒", true)
        }
        return nil
    }

    // MARK: - 辅助

    private var availableJumpHosts: [SessionConfig] {
        appState.store.sessions.filter { appState.canJump(via: $0, to: model.config) }
    }

    /// 旧单目录配置在编辑器中显示为一行多共享目录（保存时清除旧字段）。
    private func migrateLegacyRDPDrivePathIfNeeded() {
        guard model.config.proto == .rdp else { return }
        guard (model.config.protoSettings.rdpDriveShares ?? []).isEmpty,
              let legacy = model.config.protoSettings.rdpDrivePath?
                .trimmingCharacters(in: .whitespacesAndNewlines),
              !legacy.isEmpty else { return }
        let path = RDPDriveMapping.normalizedDirectoryPath(legacy) ?? legacy
        model.config.protoSettings.rdpDriveShares = [
            RDPDriveShare(shareName: RDPDriveMapping.shareName(forPath: path), path: path,
                          readOnly: model.config.protoSettings.rdpDriveReadOnly ?? false)
        ]
        model.config.protoSettings.rdpDrivePath = nil
        model.config.protoSettings.rdpDriveReadOnly = nil
    }

    private func addRDPDriveShares() {
        let panel = NSOpenPanel()
        panel.title = "选择要共享到 Windows 的目录"
        panel.prompt = "共享此目录"
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = false
        guard panel.runModal() == .OK else { return }

        var shares = model.config.protoSettings.rdpDriveShares ?? []
        var used = Set(shares.map { $0.shareName.lowercased() })
        let readOnly = TerminalSettings.shared.rdpSharesReadOnlyByDefault
        for url in panel.urls {
            guard shares.count < RDPDriveMapping.maxShares else { break }
            let path = RDPDriveMapping.normalizedDirectoryPath(url.path) ?? url.path
            let base = RDPDriveMapping.shareName(forPath: path)
            let name = RDPDriveMapping.uniqueShareName(base, used: &used)
            shares.append(RDPDriveShare(shareName: name, path: path, readOnly: readOnly))
        }
        model.config.protoSettings.rdpDriveShares = shares.isEmpty ? nil : shares
    }

    private func chooseRDPDriveDirectory(for shareID: UUID) {
        let panel = NSOpenPanel()
        panel.title = "更换共享目录"
        panel.prompt = "使用此目录"
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        var shares = model.config.protoSettings.rdpDriveShares ?? []
        guard let index = shares.firstIndex(where: { $0.id == shareID }) else { return }
        shares[index].path = RDPDriveMapping.normalizedDirectoryPath(url.path) ?? url.path
        model.config.protoSettings.rdpDriveShares = shares
    }

    private func removeRDPDriveShare(id: UUID) {
        let shares = (model.config.protoSettings.rdpDriveShares ?? []).filter { $0.id != id }
        model.config.protoSettings.rdpDriveShares = shares.isEmpty ? nil : shares
    }

    private func removeUnavailableRDPShares() {
        let shares = (model.config.protoSettings.rdpDriveShares ?? []).filter {
            RDPDriveMapping.availability(forPath: $0.path) == .available
        }
        model.config.protoSettings.rdpDriveShares = shares.isEmpty ? nil : shares
    }

    private func chooseKeyFile() {
        let panel = NSOpenPanel()
        panel.title = "选择私钥文件"
        panel.directoryURL = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".ssh")
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        if panel.runModal() == .OK, let url = panel.url {
            acceptDroppedKey(url)
        }
    }

    // MARK: - 选项常量

    private static let terminalEncodings = ["UTF-8", "GBK", "GB18030", "Big5", "ISO-8859-1"]
    private static let terminalTypes = ["xterm-256color", "xterm", "vt100", "ansi", "linux"]
    private static let baudRates = [9_600, 19_200, 38_400, 57_600, 115_200, 230_400, 460_800, 921_600]
    private static let parityOptions: [(value: String, label: String)] = [
        ("none", "无校验"), ("even", "偶校验"), ("odd", "奇校验"), ("mark", "标记"), ("space", "空格"),
    ]
    private static let flowOptions: [(value: String, label: String)] = [
        ("none", "无"), ("software", "软件（XON/XOFF）"), ("hardware", "硬件（RTS/CTS）"),
    ]
    private static func parityLabel(_ value: String) -> String {
        parityOptions.first(where: { $0.value == value })?.label ?? "无校验"
    }

    private static func flowLabel(_ value: String) -> String {
        flowOptions.first(where: { $0.value == value })?.label ?? "无"
    }

    private static func qualityLabel(_ value: String) -> String {
        switch value {
        case "high": return "高质量"
        case "low": return "低带宽"
        default: return "均衡"
        }
    }

    private static func displayModeLabel(_ value: String) -> String {
        switch value {
        case "actual": return "原始大小"
        case "sharp": return "清晰优先"
        default: return "适应窗口"
        }
    }
}
// MARK: - 会话编辑器内的精简转发规则编辑

/// 只覆盖 -L / -R / -D 的基础字段；SOCKS5 认证与非回环监听策略
/// 属于安全敏感配置，统一在「端口转发」工作台完成，避免两套编辑入口口径不一致。
private struct CompactForwardRuleEditor: View {
    @EnvironmentObject var appState: AppState
    let sessionID: UUID
    let sessionName: String
    let onDone: () -> Void
    let onError: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var kind: OpsForwardKind = .local
    @State private var name = ""
    @State private var localHost = "127.0.0.1"
    @State private var localPort = ""
    @State private var remoteHost = ""
    @State private var remotePort = ""
    @State private var autoStart = false
    @State private var validationMessage: String?

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "arrow.left.and.right.circle")
                    .font(.system(size: 14))
                    .foregroundStyle(TermFlowPalette.accent)
                Text("添加转发规则")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(TermFlowPalette.textPrimary)
                Spacer()
                Text(sessionName)
                    .font(.system(size: 9))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 18)
            .padding(.top, 14)
            .padding(.bottom, 10)

            Rectangle().fill(TermFlowPalette.divider).frame(height: 1)

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    TermFlowSegmentedPicker(
                        items: OpsForwardKind.allCases,
                        selection: $kind,
                        title: { $0.label },
                        icon: { item in
                            switch item {
                            case .local: return "arrow.right.to.line"
                            case .remote: return "arrow.left.to.line"
                            case .dynamic: return "network"
                            }
                        }
                    )

                    labeled("规则名称") {
                        TextField("例如：本地 8080 → Web", text: $name)
                            .textFieldStyle(.roundedBorder)
                    }

                    HStack(alignment: .top, spacing: 12) {
                        labeled("本地监听地址") {
                            TextField("127.0.0.1", text: $localHost)
                                .textFieldStyle(.roundedBorder)
                        }
                        labeled("本地端口") {
                            TextField("8080", text: $localPort)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 110)
                        }
                    }

                    if kind.requiresRemoteEndpoint {
                        HStack(alignment: .top, spacing: 12) {
                            labeled("远端主机") {
                                TextField("10.0.0.8", text: $remoteHost)
                                    .textFieldStyle(.roundedBorder)
                            }
                            labeled("远端端口") {
                                TextField("80", text: $remotePort)
                                    .textFieldStyle(.roundedBorder)
                                    .frame(width: 110)
                            }
                        }
                    } else {
                        Text("动态转发在本地提供 SOCKS5 服务；启用认证与非回环监听请到「端口转发」工作台配置。")
                            .font(.system(size: 9))
                            .foregroundStyle(TermFlowPalette.textTertiary)
                    }

                    Toggle("应用启动时自动启动", isOn: $autoStart)
                        .font(.system(size: 11))
                        .toggleStyle(.checkbox)

                    if let validationMessage {
                        Text(validationMessage)
                            .font(.system(size: 10))
                            .foregroundStyle(TermFlowPalette.statusError)
                    }
                }
                .padding(18)
            }

            Rectangle().fill(TermFlowPalette.divider).frame(height: 1)

            HStack(spacing: 10) {
                Spacer()
                Button("取消") {
                    onDone()
                    dismiss()
                }
                .buttonStyle(TermFlowPageButtonStyle(kind: .standard))
                .clickableCursor()
                Button("添加") { save() }
                    .buttonStyle(TermFlowPageButtonStyle(kind: .primary))
                    .clickableCursor()
                    .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
        }
        .frame(width: 520, height: 430)
        .background(TermFlowPalette.windowBackground)
    }

    private func labeled<Content: View>(_ title: String,
                                        @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(TermFlowPalette.textSecondary)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var draft: OpsForwardRule {
        var rule = OpsForwardRule(sessionID: sessionID)
        rule.name = name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "\(kind.label) \(localPort)" : name
        rule.kind = kind
        rule.localHost = localHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "127.0.0.1" : localHost
        rule.localPort = Int(localPort.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
        rule.remoteHost = remoteHost.trimmingCharacters(in: .whitespacesAndNewlines)
        rule.remotePort = Int(remotePort.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
        rule.autoStart = autoStart
        rule.enabled = true
        return rule
    }

    private func save() {
        var rule = draft
        var issues = rule.validationIssues()
        if rule.kind == .dynamic,
           !["127.0.0.1", "localhost", "::1"].contains(rule.localHost.lowercased()) {
            issues.append("动态转发非回环监听必须启用 SOCKS5 认证；请到「端口转发」工作台配置")
        }
        guard issues.isEmpty else {
            validationMessage = issues.joined(separator: "；")
            return
        }
        do {
            _ = try appState.tunnels.save(rule)
            onDone()
            dismiss()
        } catch {
            onError("保存转发规则失败：\(error.localizedDescription)")
        }
    }
}
