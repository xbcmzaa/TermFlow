import SwiftUI
import AppKit

// MARK: - 新建/编辑连接（v0.14.1 HIG 重设计）
// 设计依据（Apple HIG）：
//  - macOS 表单用系统 grouped Form + LabeledContent：标签列统一对齐，控件统一左缘，
//    不再混用「竖排标签 + 无标签控件 + 隐藏标签 Picker」三种排版；
//  - 按任务分组：连接 / 认证 / 跳板机；只有真正的高级项才单列一组；
//  - 必填校验在底部给明确原因（不是只把按钮变灰）；
//  - 操作区：取消在左，主操作“保存”在右下（default action），"保存并连接"为次要操作。

struct SessionEditorView: View {
    @EnvironmentObject var appState: AppState
    @ObservedObject var model: SessionEditorModel

    var body: some View {
        VStack(spacing: 0) {
            header

            Form {
                connectionSection
                authSection
                jumpSection
                appearanceSection
            }
            .formStyle(.grouped)

            footer
        }
        .frame(width: 560)
        .background(TermFlowPalette.windowBackground)
    }

    // MARK: 标题

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 3) {
                Text(model.isNew ? "新建连接" : "编辑连接")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(TermFlowPalette.textPrimary)
                Text("填写 SSH 服务器地址与登录方式")
                    .font(.system(size: 11))
                    .foregroundStyle(TermFlowPalette.textSecondary)
            }
            Spacer()
        }
        .padding(.horizontal, 20)
        .padding(.top, 18)
        .padding(.bottom, 12)
    }

    // MARK: 连接

    private var connectionSection: some View {
        Section {
            LabeledContent("名称") {
                TextField("可选，如：生产-数据库", text: $model.config.name)
            }
            LabeledContent("主机") {
                TextField("IP 或域名", text: $model.config.host)
            }
            LabeledContent("端口") {
                HStack {
                    TextField("22", text: $model.portText)
                        .frame(width: 80)
                    Spacer()
                }
            }
            LabeledContent("用户名") {
                TextField("root", text: $model.config.username)
            }
            LabeledContent("分组") {
                TextField("可选，如：生产环境", text: $model.config.group)
            }
            Toggle("收藏（在连接列表中置顶）", isOn: $model.config.isFavorite)
        } header: {
            Text("连接")
        }
    }

    // MARK: 认证

    private var authSection: some View {
        Section {
            LabeledContent("方式") {
                Picker("认证方式", selection: $model.config.auth) {
                    ForEach(AuthMethod.allCases, id: \.self) { method in
                        Text(method.label).tag(method)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 160)
            }

            if model.config.auth == .password {
                LabeledContent("密码") {
                    SecureField(model.isNew ? "输入密码" : "留空则保持原密码", text: $model.passwordInput)
                }
            } else {
                LabeledContent("私钥") {
                    HStack(spacing: 8) {
                        TextField("~/.ssh/id_ed25519", text: $model.config.keyPath)
                        Button("选择…") { chooseKeyFile() }
                    }
                }
            }
        } header: {
            Text("认证")
        } footer: {
            Text(model.config.auth == .password
                 ? "密码保存在系统钥匙串，不会写入配置文件。"
                 : "支持无口令的 OpenSSH ed25519 私钥。")
        }
    }

    // MARK: 跳板机（高级）

    private var jumpSection: some View {
        Section {
            LabeledContent("跳板机") {
                Picker("跳板机", selection: $model.config.jumpSessionID) {
                    Text("无（直连）").tag(UUID?.none)
                    ForEach(availableJumpHosts, id: \.id) { candidate in
                        Text(candidate.displayName).tag(UUID?.some(candidate.id))
                    }
                }
                .labelsHidden()
                .frame(maxWidth: 280)
            }
        } header: {
            Text("跳板机")
        } footer: {
            Text("连接将先登录跳板会话，再经其转发抵达本会话；两段凭据与主机密钥分别校验。")
        }
    }

    // MARK: 终端外观（单服务器主题）

    private var appearanceSection: some View {
        Section {
            LabeledContent("主题") {
                Picker("终端主题", selection: $model.config.themeID) {
                    Text("跟随全局").tag("")
                    ForEach(TerminalTheme.builtins) { theme in
                        Text(theme.name).tag(theme.id)
                    }
                }
                .labelsHidden()
                .frame(maxWidth: 240)
            }
        } header: {
            Text("终端外观")
        } footer: {
            Text("仅影响该服务器的终端配色；会话格头的调色板按钮可做本次会话的临时覆盖。")
        }
    }

    // MARK: 底部操作区

    private var footer: some View {
        VStack(spacing: 0) {
            Rectangle().fill(TermFlowPalette.divider).frame(height: 1)

            HStack(spacing: 10) {
                if let hint = validationHint {
                    Label(hint.text, systemImage: hint.isError ? "exclamationmark.circle" : "info.circle")
                        .font(.system(size: 11))
                        .foregroundStyle(hint.isError ? TermFlowPalette.statusWarn : TermFlowPalette.textTertiary)
                }

                Spacer(minLength: 12)

                Button("取消") { appState.activeSheet = nil }
                    .keyboardShortcut(.cancelAction)

                if !model.isNew {
                    Button("保存并连接") { appState.saveAndConnect(model) }
                        .disabled(!model.isValid)
                }

                Button("保存") { appState.saveEditor(model) }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!model.isValid)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .background(TermFlowPalette.panelSubBackground)
    }

    /// 明确告诉用户为什么不能保存（而非只灰掉按钮）。
    /// 初始为空属于正常状态，用中性提示；只有格式错误才用警示色，避免一打开就“报警”。
    private var validationHint: (text: String, isError: Bool)? {
        if model.config.host.trimmingCharacters(in: .whitespaces).isEmpty
            || model.config.username.trimmingCharacters(in: .whitespaces).isEmpty {
            return ("主机与用户名为必填项", false)
        }
        if Int(model.portText).map({ (1...65535).contains($0) }) != true {
            return ("端口需为 1–65535", true)
        }
        return nil
    }

    // MARK: 辅助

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