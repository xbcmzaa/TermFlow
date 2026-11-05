import SwiftUI
import AppKit

// MARK: - 新建/编辑连接（v0.18.1 重排版；v0.19.3 输入框可辨识性）
// 设计依据（Apple HIG）：
//  - 按重要性排序（Layout: order content by importance）：必填三项放最前；
//  - 分组传达归属（Layout: group related items）：「服务器·必填」/「认证」/「选填」三组，
//    分组标题直接回答“哪些要填、哪些不用填”；
//  - 占位符是用途提示而非预置值（Text fields: placeholder "helps communicate its purpose"，
//    输入即消失）：新建不预填端口，改占位提示「22（留空默认）」，空值保存时按默认 22；
//  - 对齐即秩序（Layout: alignment makes an interface look organized）：
//    全部行统一 LabeledContent 标签列，Picker 宽度统一，footer 只在需要解释行为处出现；
//  - v0.19.3（用户反馈“分不清哪里能输入”）：文本输入一律系统 roundedBorder 样式——
//    与 macOS 26/27 系统设置同款带边框圆角输入框，可编辑区域一眼可辨；
//    此前 grouped Form 默认渲染成无边框裸区域，浅灰占位符与行背景融合，
//    用户无法区分“提示文字”与“输入框”。

struct SessionEditorView: View {
    @EnvironmentObject var appState: AppState
    @ObservedObject var model: SessionEditorModel

    var body: some View {
        VStack(spacing: 0) {
            header

            Form {
                serverSection
                authSection
                optionalSection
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
                Text("填好必填三项即可保存，其余全部可选")
                    .font(.system(size: 11))
                    .foregroundStyle(TermFlowPalette.textSecondary)
            }
            Spacer()
        }
        .padding(.horizontal, 20)
        .padding(.top, 18)
        .padding(.bottom, 12)
    }

    // MARK: 服务器（必填）

    private var serverSection: some View {
        Section {
            LabeledContent("主机") {
                TextField("IP 或域名", text: $model.config.host)
                    .textFieldStyle(.roundedBorder)
            }
            LabeledContent("端口") {
                TextField("22（默认）", text: $model.portText)
                    .textFieldStyle(.roundedBorder)
            }
            LabeledContent("用户名") {
                TextField("登录账号", text: $model.config.username)
                    .textFieldStyle(.roundedBorder)
            }
        } header: {
            Text("服务器（必填）")
        } footer: {
            Text("主机与用户名必填；端口留空按 22 处理。")
        }
    }

    // MARK: 认证

    private var authSection: some View {
        Section {
            LabeledContent("登录方式") {
                Picker("登录方式", selection: $model.config.auth) {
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
                    SecureField(model.isNew ? "输入密码，可留空" : "留空保持原密码",
                                text: $model.passwordInput)
                        .textFieldStyle(.roundedBorder)
                }
            } else {
                LabeledContent("私钥") {
                    HStack(spacing: 8) {
                        TextField("~/.ssh/id_ed25519", text: $model.config.keyPath)
                            .textFieldStyle(.roundedBorder)
                        Button("选择…") { chooseKeyFile() }
                    }
                }
            }
        } header: {
            Text("认证")
        } footer: {
            Text(model.config.auth == .password
                 ? "密码经本地 AES-GCM 加密保存，不写入配置文件；留空则在连接时再输入。"
                 : "支持 OpenSSH 格式私钥（ed25519 等），加密私钥的口令可留空。")
        }
    }

    // MARK: 选填

    private var optionalSection: some View {
        Section {
            LabeledContent("名称") {
                TextField("留空显示主机名", text: $model.config.name)
                    .textFieldStyle(.roundedBorder)
            }
            LabeledContent("分组") {
                TextField("如：生产环境", text: $model.config.group)
                    .textFieldStyle(.roundedBorder)
            }
            Toggle("收藏", isOn: $model.config.isFavorite)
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
            LabeledContent("终端主题") {
                Picker("终端主题", selection: $model.config.themeID) {
                    Text("跟随全局").tag("")
                    ForEach(TerminalTheme.builtins) { theme in
                        Text(theme.name).tag(theme.id)
                    }
                }
                .labelsHidden()
                .frame(maxWidth: 280)
            }
        } header: {
            Text("选填")
        } footer: {
            Text("全部可留空；收藏的会话在列表中置顶；跳板机为先登录中转服务器再转发到本目标。")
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
        let trimmed = model.portText.trimmingCharacters(in: .whitespaces)
        if !trimmed.isEmpty, Int(trimmed).map({ (1...65535).contains($0) }) != true {
            return ("端口需为 1–65535，或留空用默认 22", true)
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
