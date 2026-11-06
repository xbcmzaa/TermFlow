import SwiftUI
import AppKit

// MARK: - 新建 / 编辑会话（v0.23.1 重构：参考用户提供的设计稿）
// 结构（自上而下）：
//  头部（图标 + 标题 + 副标题 + 关闭）
//  协议标签（SSH / Telnet / 串口 / RDP / VNC，当前仅 SSH 可用）
//  连接信息卡片（名称 / 主机地址 + 端口 / 用户名 / 认证方式 2×2 / 登录密码）
//  可选设置折叠卡（分组 / 收藏 / 跳板机 / 终端主题）
//  底栏（测试连接 + 校验提示，取消 / 保存并连接 / 创建）
// 说明：
//  - 输入框使用自定义描边输入框（聚焦时描边转强调色），避免 v0.18.1 前
//    “占位文字与背景融为一体、分不清哪里能输入”的问题；
//  - 「测试连接」只做 TCP 可达性探测（TCPProbe），不发送任何凭据。

struct SessionEditorView: View {
    @EnvironmentObject var appState: AppState
    @ObservedObject var model: SessionEditorModel

    @State private var showOptional: Bool

    /// - Parameter initiallyExpandedOptional: 初始展开「可选设置」（默认收起；测试/预览可指定）
    init(model: SessionEditorModel, initiallyExpandedOptional: Bool = false) {
        _model = ObservedObject(wrappedValue: model)
        _showOptional = State(initialValue: initiallyExpandedOptional)
    }
    @State private var revealPassword = false
    @State private var selectedProtocol: SessionProtocol = .ssh
    @State private var testing = false
    @State private var testResult: TCPProbe.Result?
    @FocusState private var focusedField: Field?

    private enum Field: Hashable {
        case name, host, port, username, password, keyPath, group
    }

    private enum SessionProtocol: String, CaseIterable, Identifiable {
        case ssh = "SSH"
        case telnet = "Telnet"
        case serial = "串口"
        case rdp = "RDP"
        case vnc = "VNC"

        var id: String { rawValue }
        /// 当前仅实现 SSH；其余协议置灰，避免给出不可用的入口
        var isSupported: Bool { self == .ssh }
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
                    connectionCard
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
        .onChange(of: model.config.host) { _, _ in testResult = nil }
        .onChange(of: model.portText) { _, _ in testResult = nil }
    }

    // MARK: - 头部

    private var header: some View {
        HStack(alignment: .center, spacing: 12) {
            RoundedRectangle(cornerRadius: 9)
                .fill(TermFlowPalette.accent.opacity(0.14))
                .frame(width: 38, height: 38)
                .overlay(
                    Image(systemName: "server.rack")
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
                Text(model.isNew ? "只需填写主机和认证，其余可选"
                                : "修改后保存即生效；密码留空保持不变")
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

    // MARK: - 协议标签

    private var protocolTabs: some View {
        HStack(spacing: 3) {
            ForEach(SessionProtocol.allCases) { proto in
                if proto.isSupported {
                    Button {
                        selectedProtocol = proto
                    } label: {
                        protocolLabel(proto, selected: selectedProtocol == proto)
                    }
                    .buttonStyle(.plain)
                    .help("SSH 会话")
                } else {
                    // 未实现协议：静态展示（保持可读），避免禁用态把文字压得过淡
                    protocolLabel(proto, selected: false)
                        .help("暂未支持 \(proto.rawValue)")
                }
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
        Text(proto.rawValue)
            .font(.system(size: 11, weight: selected ? .semibold : .medium))
            .foregroundStyle(selected ? TermFlowPalette.accent
                             : (proto.isSupported ? TermFlowPalette.textSecondary : TermFlowPalette.textTertiary))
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

    // MARK: - 连接信息

    private var connectionCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            sectionHeader("连接信息", icon: "list.bullet.rectangle")

            VStack(alignment: .leading, spacing: 5) {
                fieldLabel("名称")
                textInput("留空自动生成", text: $model.config.name, field: .name)
            }

            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 5) {
                    fieldLabel("主机地址", required: true)
                    textInput("10.0.1.21 或 example.com", text: $model.config.host, field: .host)
                }
                VStack(alignment: .leading, spacing: 5) {
                    fieldLabel("端口")
                    textInput("22（默认）", text: $model.portText, field: .port)
                }
                .frame(width: 110)
            }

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
                    passwordInput
                }
            } else {
                VStack(alignment: .leading, spacing: 5) {
                    fieldLabel("私钥")
                    HStack(spacing: 8) {
                        textInput("~/.ssh/id_ed25519", text: $model.config.keyPath, field: .keyPath)
                        Button("选择…") { chooseKeyFile() }
                            .controlSize(.regular)
                    }
                }
            }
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
                    Text("可选设置")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(TermFlowPalette.textPrimary)
                    Text("分组 · 跳板机 · 登录命令 · 主题 · 超时 · 备注")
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
                    // 分组
                    VStack(alignment: .leading, spacing: 6) {
                        fieldTitle("分组", icon: "folder")
                        textInput("如：生产环境（留空 = 未分组）", text: $model.config.group, field: .group)
                    }

                    // 跳板机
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
                        .frame(maxWidth: .infinity, alignment: .leading)
                        hintText("按顺序经过跳板机连接目标服务器；跳板机自身可再设跳板，形成多级跳板链。")
                    }

                    // 登录后执行命令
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

                    // 终端主题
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
                        .frame(maxWidth: .infinity, alignment: .leading)
                        hintText("仅作用于该会话终端；选择「跟随全局」使用设置页的外观配色。")
                    }

                    // 连接超时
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
                                .padding(.leading, 2)
                                .foregroundStyle(TermFlowPalette.textSecondary)
                            Spacer(minLength: 0)
                        }
                        hintText("SSH 建连等待上限，3–300 秒，默认 30 秒；网络较慢时可适当加大。")
                    }

                    // 备注
                    VStack(alignment: .leading, spacing: 6) {
                        fieldTitle("备注", icon: "note.text")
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

                    // 收藏
                    Toggle("收藏（会话列表中置顶）", isOn: $model.config.isFavorite)
                        .font(.system(size: 11))
                        .toggleStyle(.checkbox)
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

    // MARK: - 输入控件

    private func sectionHeader(_ title: String, icon: String) -> some View {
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

    /// 下拉选择框外观（浅灰填充 + 右侧双箭头），与参考稿一致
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

    /// 「仅本机」标记：登录命令等只落本地库、不参与同步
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

    private var passwordInput: some View {
        HStack(spacing: 6) {
            if revealPassword {
                TextField(model.isNew ? "留空则连接时输入，不保存" : "留空保持原密码",
                          text: $model.passwordInput)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
                    .focused($focusedField, equals: .password)
            } else {
                SecureField(model.isNew ? "留空则连接时输入，不保存" : "留空保持原密码",
                            text: $model.passwordInput)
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
                .fill(TermFlowPalette.controlBackground)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7)
                .strokeBorder(focusedField == .password ? TermFlowPalette.accent : TermFlowPalette.divider,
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
                    .fill(selected ? TermFlowPalette.accent.opacity(0.14) : TermFlowPalette.controlBackground)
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
                .fill(TermFlowPalette.controlBackground.opacity(0.55))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7)
                .strokeBorder(TermFlowPalette.divider.opacity(0.7))
        )
        .opacity(0.6)
        .help("暂未支持")
    }

    // MARK: - 测试连接

    private var portValue: Int? {
        let trimmed = model.portText.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { return 22 }
        guard let port = Int(trimmed), (1...65535).contains(port) else { return nil }
        return port
    }

    private var canRunTest: Bool {
        !model.config.host.trimmingCharacters(in: .whitespaces).isEmpty && portValue != nil
    }

    private func runConnectionTest() {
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

    // MARK: - 校验与辅助

    /// 明确告诉用户为什么不能保存（而非只灰掉按钮）。
    private var validationHint: (text: String, isError: Bool)? {
        if model.config.host.trimmingCharacters(in: .whitespaces).isEmpty {
            return ("主机地址为必填项", false)
        }
        if model.config.username.trimmingCharacters(in: .whitespaces).isEmpty {
            return ("用户名为必填项", false)
        }
        let trimmed = model.portText.trimmingCharacters(in: .whitespaces)
        if !trimmed.isEmpty, Int(trimmed).map({ (1...65535).contains($0) }) != true {
            return ("端口需为 1–65535，或留空用默认 22", true)
        }
        if !(3...300).contains(model.config.connectTimeoutSeconds) {
            return ("连接超时需为 3–300 秒", true)
        }
        return nil
    }

    /// 可选跳板：排除自身 + 会形成环的会话（A 跳 B、B 又跳 A）
    private var availableJumpHosts: [SessionConfig] {
        appState.store.sessions.filter { appState.canJump(via: $0, to: model.config) }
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
}