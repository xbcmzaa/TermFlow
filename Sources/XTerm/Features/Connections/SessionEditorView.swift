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
//  - 输入框使用浅灰填充 + 细描边（聚焦转强调色），延续 v0.19.3「输入区可辨识」；
//  - 「测试连接」对网络协议做 TCP 可达性探测，串口检查设备是否可打开；
//  - 协议专属参数保存在 SessionConfig.protoSettings，随会话库持久化。

struct SessionEditorView: View {
    @EnvironmentObject var appState: AppState
    @ObservedObject var model: SessionEditorModel

    @State private var showOptional: Bool
    @State private var revealPassword = false
    @State private var selectedProtocol: SessionProtocol
    @State private var testing = false
    @State private var testResult: TCPProbe.Result?
    @State private var availableSerialPorts: [String] = []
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
        .frame(width: 600)
        .frame(minHeight: 700)
        .background(TermFlowPalette.windowBackground)
        .onChange(of: selectedProtocol) { oldValue, newValue in
            applyProtocolChange(from: oldValue, to: newValue)
        }
        .onChange(of: model.config.host) { _, _ in testResult = nil }
        .onChange(of: model.portText) { _, _ in testResult = nil }
        .onChange(of: model.config.protoSettings.serialPath) { _, _ in testResult = nil }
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

            Button {
                appState.activeSheet = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("关闭")
        }
        .padding(.horizontal, 20)
        .padding(.top, 18)
        .padding(.bottom, 14)
    }

    private var headerIcon: String {
        switch selectedProtocol {
        case .ssh, .telnet: return "server.rack"
        case .serial: return "cable.connector"
        case .rdp, .vnc: return "display"
        }
    }

    private var subtitle: String {
        if !model.isNew { return "修改后保存即生效；密码留空保持不变" }
        switch selectedProtocol {
        case .serial: return "选择串口与波特率即可，其余可选"
        default: return "只需填写主机和认证，其余可选"
        }
    }

    // MARK: - 协议标签

    private var protocolTabs: some View {
        HStack(spacing: 3) {
            ForEach(SessionProtocol.allCases, id: \.self) { proto in
                Button {
                    selectedProtocol = proto
                } label: {
                    protocolLabel(proto, selected: selectedProtocol == proto)
                }
                .buttonStyle(.plain)
                .help(proto.label)
            }
        }
        .padding(3)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(TermFlowPalette.panelSubBackground)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(TermFlowPalette.divider.opacity(0.6))
        )
        .padding(.horizontal, 20)
        .padding(.bottom, 14)
    }

    private func protocolLabel(_ proto: SessionProtocol, selected: Bool) -> some View {
        Text(proto.label)
            .font(.system(size: 11, weight: selected ? .semibold : .medium))
            .foregroundStyle(selected ? TermFlowPalette.accent : TermFlowPalette.textSecondary)
            .frame(maxWidth: .infinity)
            .frame(height: 26)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(selected ? TermFlowPalette.accent.opacity(0.16) : Color.clear)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(selected ? TermFlowPalette.accent.opacity(0.35) : Color.clear)
            )
            .contentShape(Rectangle())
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

            VStack(alignment: .leading, spacing: 5) {
                fieldLabel("名称")
                textInput("留空自动生成", text: $model.config.name, field: .name)
            }

            hostPortRow(hostPlaceholder: "10.0.1.21 或 example.com",
                        portPlaceholder: "22（默认）")

            VStack(alignment: .leading, spacing: 5) {
                fieldLabel("用户名", required: true)
                textInput("登录账号", text: $model.config.username, field: .username)
            }

            VStack(alignment: .leading, spacing: 7) {
                fieldLabel("认证方式")
                LazyVGrid(columns: [
                    GridItem(.flexible(), spacing: 10),
                    GridItem(.flexible(), spacing: 10),
                ], spacing: 10) {
                    authOption(.password, icon: "lock.fill")
                    authOption(.key, icon: "key.fill")
                    unavailableAuthOption("SSH Agent", icon: "person.badge.key")
                    unavailableAuthOption("交互式（kbd-int）", icon: "keyboard")
                }
            }

            if model.config.auth == .password {
                VStack(alignment: .leading, spacing: 5) {
                    fieldLabel("登录密码")
                    passwordInput(placeholder: model.isNew ? "留空则连接时输入，不保存" : "留空保持原密码")
                }
            } else {
                VStack(alignment: .leading, spacing: 5) {
                    fieldLabel("私钥")
                    HStack(spacing: 8) {
                        textInput("~/.ssh/id_ed25519", text: $model.config.keyPath, field: .keyPath)
                        Button("选择…") { chooseKeyFile() }
                    }
                }
            }
        }
    }

    // MARK: Telnet

    private var telnetConnectionCard: some View {
        card {
            cardHeader("连接信息", icon: "network")

            VStack(alignment: .leading, spacing: 5) {
                fieldLabel("名称")
                textInput("留空自动生成", text: $model.config.name, field: .name)
            }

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
                        selectLabel(model.config.protoSettings.terminalEncoding)
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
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

            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 5) {
                    fieldLabel("名称")
                    textInput("留空自动生成", text: $model.config.name, field: .name)
                }
                VStack(alignment: .leading, spacing: 5) {
                    fieldLabel("分组")
                    textInput("如：生产环境", text: $model.config.group, field: .group)
                }
                .frame(width: 170)
            }

            VStack(alignment: .leading, spacing: 5) {
                fieldLabel("串口路径", required: true)
                HStack(spacing: 8) {
                    textInput("/dev/cu.usbserial-0001", text: $model.config.protoSettings.serialPath,
                              field: .serialPath)
                    Button("检测串口") {
                        availableSerialPorts = SerialPortEnumerator.availablePorts()
                        if let first = availableSerialPorts.first,
                           model.config.protoSettings.serialPath.isEmpty {
                            model.config.protoSettings.serialPath = first
                        }
                    }
                }
                if !availableSerialPorts.isEmpty {
                    hintText("检测到：" + availableSerialPorts.joined(separator: "  ·  "))
                }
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
                        selectLabel(model.config.protoSettings.terminalEncoding)
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                }
            }
        }
    }

    private var baudMenu: some View {
        Menu {
            ForEach(Self.baudRates, id: \.self) { rate in
                Button("\(rate)") { model.config.protoSettings.baudRate = rate }
            }
        } label: {
            selectLabel("\(model.config.protoSettings.baudRate)")
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
    }

    // MARK: RDP

    private var rdpConnectionCard: some View {
        card {
            cardHeader("远程桌面连接", icon: "display")

            VStack(alignment: .leading, spacing: 5) {
                fieldLabel("名称")
                textInput("留空自动生成", text: $model.config.name, field: .name)
            }

            hostPortRow(hostPlaceholder: "192.168.1.100",
                        portPlaceholder: "3389（默认）")

            VStack(alignment: .leading, spacing: 5) {
                fieldLabel("RDP 引擎")
                HStack(spacing: 6) {
                    selectLabel("FreeRDP")
                        .opacity(0.9)
                    Text(RDPLauncher.isEngineAvailable ? "内置可用" : "未随包提供")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(RDPLauncher.isEngineAvailable ? TermFlowPalette.statusOK : TermFlowPalette.statusWarn)
                }
                .help(RDPLauncher.isEngineAvailable
                      ? "使用随包内置的 FreeRDP 运行时，无需额外安装"
                      : "未找到内置运行时；可执行 brew install freerdp 后使用系统安装版本")
            }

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
                passwordInput(placeholder: model.isNew ? "留空则连接时输入" : "留空保持原密码")
            }

            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 5) {
                    fieldLabel("分辨率")
                    Menu {
                        ForEach(Self.resolutions, id: \.value) { item in
                            Button(item.label) { model.config.protoSettings.resolution = item.value }
                        }
                    } label: {
                        selectLabel(Self.resolutionLabel(model.config.protoSettings.resolution))
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                }
                VStack(alignment: .leading, spacing: 5) {
                    fieldLabel("色彩深度")
                    Menu {
                        ForEach([16, 24, 32], id: \.self) { depth in
                            Button("\(depth) 位") { model.config.protoSettings.colorDepth = depth }
                        }
                    } label: {
                        selectLabel("\(model.config.protoSettings.colorDepth) 位")
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                }
                .frame(width: 150)
            }

            hintText("使用内置 FreeRDP 引擎连接远程桌面；分辨率选择「连接时自适应」会跟随窗口大小。")
        }
    }

    // MARK: VNC

    private var vncConnectionCard: some View {
        card {
            cardHeader("VNC 远程桌面", icon: "display")

            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 5) {
                    fieldLabel("显示模式")
                    Menu {
                        Button("适应窗口") { model.config.protoSettings.displayMode = "fit" }
                        Button("实际大小") { model.config.protoSettings.displayMode = "actual" }
                    } label: {
                        selectLabel(model.config.protoSettings.displayMode == "actual" ? "实际大小" : "适应窗口")
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                }
                VStack(alignment: .leading, spacing: 5) {
                    fieldLabel("画质")
                    Menu {
                        Button("高质量") { model.config.protoSettings.quality = "high" }
                        Button("均衡") { model.config.protoSettings.quality = "balanced" }
                        Button("低带宽") { model.config.protoSettings.quality = "low" }
                    } label: {
                        selectLabel(Self.qualityLabel(model.config.protoSettings.quality))
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                }
                .frame(width: 150)
            }

            VStack(alignment: .leading, spacing: 5) {
                fieldLabel("名称")
                textInput("留空自动生成", text: $model.config.name, field: .name)
            }

            hostPortRow(hostPlaceholder: "192.168.1.100",
                        portPlaceholder: "5900（默认）")

            VStack(alignment: .leading, spacing: 5) {
                fieldLabel("VNC 密码（可选）")
                passwordInput(placeholder: model.isNew ? "留空则连接时输入" : "留空保持原密码")
                hintText("VNC 协议密码最多 8 位，超出部分无效。")
            }

            VStack(alignment: .leading, spacing: 5) {
                fieldLabel("连接模式")
                Picker("连接模式", selection: $model.config.protoSettings.viewOnly) {
                    Text("可交互").tag(false)
                    Text("只读观看").tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }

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
            .buttonStyle(.plain)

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
        case .ssh: return "分组 · 跳板机 · 登录命令 · 主题 · 超时 · 备注"
        case .telnet: return "终端行为与连接参数"
        case .serial: return "数据位 / 停止位 / 校验位 / 流控"
        case .rdp: return "分组 · 超时 · 网关 · 备注"
        case .vnc: return "分组 · 超时 · 备注"
        }
    }

    @ViewBuilder
    private var optionalContent: some View {
        switch selectedProtocol {
        case .ssh: sshOptionalContent
        case .telnet: telnetOptionalContent
        case .serial: serialOptionalContent
        case .rdp: rdpOptionalContent
        case .vnc: vncOptionalContent
        }
    }

    @ViewBuilder
    private var sshOptionalContent: some View {
        VStack(alignment: .leading, spacing: 6) {
            fieldTitle("分组", icon: "folder")
            textInput("如：生产环境（留空 = 未分组）", text: $model.config.group, field: .group)
        }

        VStack(alignment: .leading, spacing: 6) {
            fieldTitle("跳板机", icon: "arrow.triangle.branch")
            Menu {
                Button("直接连接") { model.config.jumpSessionID = nil }
                if !availableJumpHosts.isEmpty { Divider() }
                ForEach(availableJumpHosts) { candidate in
                    Button(candidate.displayName) { model.config.jumpSessionID = candidate.id }
                }
            } label: {
                selectLabel(jumpLabel)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            hintText("按顺序经过跳板机连接目标服务器；跳板机自身可再设跳板，形成多级跳板链。")
        }

        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                fieldTitle("登录后执行命令", icon: "terminal")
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

        VStack(alignment: .leading, spacing: 6) {
            fieldTitle("终端主题", icon: "paintpalette")
            Menu {
                Button("跟随全局") { model.config.themeID = "" }
                Divider()
                ForEach(TerminalTheme.builtins) { theme in
                    Button(theme.name) { model.config.themeID = theme.id }
                }
            } label: {
                selectLabel(themeLabel)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            hintText("仅作用于该会话终端；选择「跟随全局」使用设置页的外观配色。")
        }

        VStack(alignment: .leading, spacing: 6) {
            fieldTitle("连接超时", icon: "clock")
            HStack(spacing: 8) {
                TextField("30", value: $model.config.connectTimeoutSeconds, format: .number)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
                    .padding(.horizontal, 9)
                    .frame(width: 110, height: 30)
                    .background(
                        RoundedRectangle(cornerRadius: 7)
                            .fill(TermFlowPalette.panelSubBackground)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 7)
                            .strokeBorder(TermFlowPalette.divider)
                    )
                Text("秒")
                    .font(.system(size: 11))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                Spacer(minLength: 0)
            }
            hintText("SSH 建连等待上限，3–300 秒，默认 30 秒；网络较慢时可适当加大。")
        }

        VStack(alignment: .leading, spacing: 6) {
            fieldTitle("备注", icon: "note.text")
            noteEditor
        }

        Toggle("收藏（会话列表中置顶）", isOn: $model.config.isFavorite)
            .font(.system(size: 11))
            .toggleStyle(.checkbox)
    }

    @ViewBuilder
    private var telnetOptionalContent: some View {
        VStack(alignment: .leading, spacing: 6) {
            fieldTitle("分组", icon: "folder")
            textInput("如：生产环境（留空 = 未分组）", text: $model.config.group, field: .group)
        }

        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                fieldTitle("终端类型", icon: "terminal")
                Menu {
                    ForEach(Self.terminalTypes, id: \.self) { type in
                        Button(type) { model.config.protoSettings.terminalType = type }
                    }
                } label: {
                    selectLabel(model.config.protoSettings.terminalType)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
            }
            VStack(alignment: .leading, spacing: 6) {
                fieldTitle("连接超时（ms）", icon: "clock")
                timeoutField
            }
            .frame(width: 160)
        }

        Toggle("收藏（会话列表中置顶）", isOn: $model.config.isFavorite)
            .font(.system(size: 11))
            .toggleStyle(.checkbox)
    }

    @ViewBuilder
    private var serialOptionalContent: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                fieldTitle("数据位", icon: "number")
                Menu {
                    ForEach([5, 6, 7, 8], id: \.self) { bits in
                        Button("\(bits)") { model.config.protoSettings.dataBits = bits }
                    }
                } label: {
                    selectLabel("\(model.config.protoSettings.dataBits)")
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
            }
            VStack(alignment: .leading, spacing: 6) {
                fieldTitle("停止位", icon: "number")
                Menu {
                    ForEach([1, 2], id: \.self) { bits in
                        Button("\(bits)") { model.config.protoSettings.stopBits = bits }
                    }
                } label: {
                    selectLabel("\(model.config.protoSettings.stopBits)")
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
            }
        }

        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                fieldTitle("校验位", icon: "checkmark.shield")
                Menu {
                    ForEach(Self.parityOptions, id: \.value) { item in
                        Button(item.label) { model.config.protoSettings.parity = item.value }
                    }
                } label: {
                    selectLabel(Self.parityLabel(model.config.protoSettings.parity))
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
            }
            VStack(alignment: .leading, spacing: 6) {
                fieldTitle("流控", icon: "arrow.left.arrow.right")
                Menu {
                    ForEach(Self.flowOptions, id: \.value) { item in
                        Button(item.label) { model.config.protoSettings.flowControl = item.value }
                    }
                } label: {
                    selectLabel(Self.flowLabel(model.config.protoSettings.flowControl))
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
            }
        }

        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                fieldTitle("终端类型", icon: "terminal")
                Menu {
                    ForEach(Self.terminalTypes, id: \.self) { type in
                        Button(type) { model.config.protoSettings.terminalType = type }
                    }
                } label: {
                    selectLabel(model.config.protoSettings.terminalType)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
            }
            VStack(alignment: .leading, spacing: 6) {
                fieldTitle("连接超时（ms）", icon: "clock")
                timeoutField
            }
            .frame(width: 160)
        }

        Toggle("收藏（会话列表中置顶）", isOn: $model.config.isFavorite)
            .font(.system(size: 11))
            .toggleStyle(.checkbox)
    }

    @ViewBuilder
    private var rdpOptionalContent: some View {
        VStack(alignment: .leading, spacing: 6) {
            fieldTitle("分组", icon: "folder")
            textInput("如：生产环境（留空 = 未分组）", text: $model.config.group, field: .group)
        }

        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                fieldTitle("连接超时（ms）", icon: "clock")
                timeoutField
            }
            VStack(alignment: .leading, spacing: 6) {
                fieldTitle("网关（预留）", icon: "network.badge.shield.half.filled")
                textInput("rdp-gateway.example.com", text: $model.config.protoSettings.gateway, field: .domain)
            }
        }

        VStack(alignment: .leading, spacing: 6) {
            fieldTitle("备注", icon: "note.text")
            noteEditor
        }

        Toggle("收藏（会话列表中置顶）", isOn: $model.config.isFavorite)
            .font(.system(size: 11))
            .toggleStyle(.checkbox)
    }

    @ViewBuilder
    private var vncOptionalContent: some View {
        VStack(alignment: .leading, spacing: 6) {
            fieldTitle("分组", icon: "folder")
            textInput("如：生产环境（留空 = 未分组）", text: $model.config.group, field: .group)
        }

        VStack(alignment: .leading, spacing: 6) {
            fieldTitle("连接超时（ms）", icon: "clock")
            timeoutField
        }

        VStack(alignment: .leading, spacing: 6) {
            fieldTitle("备注", icon: "note.text")
            noteEditor
        }

        Toggle("收藏（会话列表中置顶）", isOn: $model.config.isFavorite)
            .font(.system(size: 11))
            .toggleStyle(.checkbox)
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
                .textFieldStyle(.plain)
                .font(.system(size: 12))
                .padding(.horizontal, 9)
                .frame(height: 30)
                .background(
                    RoundedRectangle(cornerRadius: 7)
                        .fill(TermFlowPalette.panelSubBackground)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7)
                        .strokeBorder(TermFlowPalette.divider)
                )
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
                        HStack(spacing: 5) {
                            if testing {
                                ProgressView()
                                    .controlSize(.small)
                            } else {
                                Image(systemName: "bolt.horizontal.circle")
                            }
                            Text(testing ? "测试中…" : "测试连接")
                        }
                    }
                    .controlSize(.regular)
                    .disabled(testing || !canRunTest)

                    if let result = testResult {
                        Label(result.message,
                              systemImage: result.reachable ? "checkmark.circle.fill" : "xmark.octagon.fill")
                            .font(.system(size: 10))
                            .foregroundStyle(result.reachable ? TermFlowPalette.statusOK : TermFlowPalette.statusError)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    } else if let hint = validationHint {
                        Label(hint.text, systemImage: hint.isError ? "exclamationmark.circle" : "info.circle")
                            .font(.system(size: 10))
                            .foregroundStyle(hint.isError ? TermFlowPalette.statusWarn : TermFlowPalette.textTertiary)
                    }
                }

                Spacer(minLength: 12)

                Button("取消") { appState.activeSheet = nil }
                    .keyboardShortcut(.cancelAction)

                if !model.isNew {
                    Button("保存并连接") { appState.saveAndConnect(model) }
                        .disabled(!model.isValid)
                }

                Button {
                    appState.saveEditor(model)
                } label: {
                    Label(model.isNew ? "创建" : "保存", systemImage: "checkmark")
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(!model.isValid)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .background(TermFlowPalette.panelSubBackground)
    }

    // MARK: - 通用控件

    private func card<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            content()
        }
        .padding(14)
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
            .frame(width: 110)
        }
    }

    private func fieldLabel(_ text: String, required: Bool = false) -> some View {
        HStack(spacing: 2) {
            Text(text)
                .font(.system(size: 11))
                .foregroundStyle(TermFlowPalette.textSecondary)
            if required {
                Text("*")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(TermFlowPalette.statusError)
            }
            Spacer(minLength: 0)
        }
    }

    private func fieldTitle(_ title: String, icon: String) -> some View {
        HStack(spacing: 5) {
            Image(systemName: icon)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(TermFlowPalette.textSecondary)
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(TermFlowPalette.textPrimary)
            Spacer(minLength: 0)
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

    private func selectLabel(_ text: String) -> some View {
        HStack(spacing: 6) {
            Text(text)
                .font(.system(size: 12))
                .foregroundStyle(TermFlowPalette.textPrimary)
                .lineLimit(1)
            Spacer(minLength: 0)
            Image(systemName: "chevron.up.chevron.down")
                .font(.system(size: 8, weight: .medium))
                .foregroundStyle(TermFlowPalette.textTertiary)
        }
        .padding(.horizontal, 9)
        .frame(height: 30)
        .background(
            RoundedRectangle(cornerRadius: 7)
                .fill(TermFlowPalette.panelSubBackground)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7)
                .strokeBorder(TermFlowPalette.divider)
        )
        .contentShape(Rectangle())
    }

    private func textInput(_ placeholder: String,
                           text: Binding<String>,
                           field: Field) -> some View {
        TextField(placeholder, text: text)
            .textFieldStyle(.plain)
            .font(.system(size: 12))
            .padding(.horizontal, 9)
            .frame(height: 32)
            .background(
                RoundedRectangle(cornerRadius: 7)
                    .fill(TermFlowPalette.panelSubBackground)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7)
                    .strokeBorder(focusedField == field ? TermFlowPalette.accent : TermFlowPalette.divider.opacity(0.7),
                                  lineWidth: focusedField == field ? 1.5 : 1)
            )
            .focused($focusedField, equals: field)
    }

    private func passwordInput(placeholder: String) -> some View {
        HStack(spacing: 6) {
            if revealPassword {
                TextField(placeholder, text: $model.passwordInput)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
                    .focused($focusedField, equals: .password)
            } else {
                SecureField(placeholder, text: $model.passwordInput)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
                    .focused($focusedField, equals: .password)
            }

            Button {
                revealPassword.toggle()
            } label: {
                Image(systemName: revealPassword ? "eye.slash" : "eye")
                    .font(.system(size: 11))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                    .frame(width: 20, height: 20)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(revealPassword ? "隐藏密码" : "显示密码")
        }
        .padding(.horizontal, 9)
        .frame(height: 32)
        .background(
            RoundedRectangle(cornerRadius: 7)
                .fill(TermFlowPalette.panelSubBackground)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7)
                .strokeBorder(focusedField == .password ? TermFlowPalette.accent : TermFlowPalette.divider.opacity(0.7),
                              lineWidth: focusedField == .password ? 1.5 : 1)
        )
    }

    private func authOption(_ method: AuthMethod, icon: String) -> some View {
        let selected = model.config.auth == method
        return Button {
            model.config.auth = method
        } label: {
            HStack(spacing: 7) {
                Image(systemName: icon)
                    .font(.system(size: 11))
                Text(method.label)
                    .font(.system(size: 12))
                Spacer(minLength: 0)
            }
            .foregroundStyle(selected ? TermFlowPalette.accent : TermFlowPalette.textSecondary)
            .padding(.horizontal, 10)
            .frame(height: 34)
            .background(
                RoundedRectangle(cornerRadius: 7)
                    .fill(selected ? TermFlowPalette.accent.opacity(0.14) : TermFlowPalette.panelSubBackground)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7)
                    .strokeBorder(selected ? TermFlowPalette.accent : TermFlowPalette.divider,
                                  lineWidth: selected ? 1.2 : 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func unavailableAuthOption(_ title: String, icon: String) -> some View {
        HStack(spacing: 7) {
            Image(systemName: icon)
                .font(.system(size: 11))
            Text(title)
                .font(.system(size: 12))
            Spacer(minLength: 0)
        }
        .foregroundStyle(TermFlowPalette.textTertiary)
        .padding(.horizontal, 10)
        .frame(height: 34)
        .background(
            RoundedRectangle(cornerRadius: 7)
                .fill(TermFlowPalette.panelSubBackground.opacity(0.55))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7)
                .strokeBorder(TermFlowPalette.divider.opacity(0.7))
        )
        .opacity(0.6)
        .help("暂未支持")
    }

    // MARK: - 协议切换与默认值

    private func applyProtocolChange(from oldValue: SessionProtocol, to newValue: SessionProtocol) {
        model.config.proto = newValue
        let trimmed = model.portText.trimmingCharacters(in: .whitespaces)
        let oldDefault = oldValue.defaultPort.map(String.init) ?? ""
        if trimmed.isEmpty || trimmed == oldDefault,
           let newDefault = newValue.defaultPort {
            model.portText = String(newDefault)
        }
        if newValue == .serial, model.config.protoSettings.serialPath.isEmpty,
           let first = SerialPortEnumerator.availablePorts().first {
            model.config.protoSettings.serialPath = first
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

    private var jumpLabel: String {
        guard let id = model.config.jumpSessionID,
              let host = appState.store.sessions.first(where: { $0.id == id }) else {
            return "直接连接"
        }
        return host.displayName
    }

    private var themeLabel: String {
        model.config.themeID.isEmpty
            ? "跟随全局"
            : TerminalTheme.builtin(id: model.config.themeID).name
    }

    private func chooseKeyFile() {
        let panel = NSOpenPanel()
        panel.title = "选择私钥文件"
        panel.directoryURL = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".ssh")
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        if panel.runModal() == .OK, let url = panel.url {
            model.config.keyPath = url.path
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
    private static let resolutions: [(value: String, label: String)] = [
        ("auto", "连接时自适应"), ("1280x720", "1280 × 720"),
        ("1920x1080", "1920 × 1080"), ("2560x1440", "2560 × 1440"),
        ("3840x2160", "3840 × 2160（4K）"),
    ]

    private static func parityLabel(_ value: String) -> String {
        parityOptions.first(where: { $0.value == value })?.label ?? "无校验"
    }

    private static func flowLabel(_ value: String) -> String {
        flowOptions.first(where: { $0.value == value })?.label ?? "无"
    }

    private static func resolutionLabel(_ value: String) -> String {
        resolutions.first(where: { $0.value == value })?.label ?? "连接时自适应"
    }

    private static func qualityLabel(_ value: String) -> String {
        switch value {
        case "high": return "高质量"
        case "low": return "低带宽"
        default: return "均衡"
        }
    }
}