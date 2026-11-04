import SwiftUI
import AppKit

/// 会话新建/编辑表单（Sheet）
/// 表单状态由 SessionEditorModel（ObservableObject）承载，视图重建不丢输入
struct SessionEditorView: View {
    @EnvironmentObject var appState: AppState
    @ObservedObject var model: SessionEditorModel
    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    LabeledTextField(label: "名称", placeholder: "可选，如：生产-数据库", text: $model.config.name)
                    HStack(alignment: .firstTextBaseline) {
                        LabeledTextField(label: "主机", placeholder: "IP 或域名", text: $model.config.host)
                            .frame(maxWidth: .infinity)
                        LabeledTextField(label: "端口", placeholder: "22", text: $model.portText)
                            .frame(width: 90)
                    }
                    LabeledTextField(label: "用户名", placeholder: "root", text: $model.config.username)
                    LabeledTextField(label: "分组", placeholder: "可选，如：生产环境", text: $model.config.group)
                    Toggle("收藏（侧栏置顶显示）", isOn: $model.config.isFavorite)
                }

                Section("跳板机") {
                    Picker(selection: $model.config.jumpSessionID) {
                        Text("无（直连）").tag(UUID?.none)
                        ForEach(availableJumpHosts, id: \.id) { candidate in
                            Text(candidate.displayName).tag(UUID?.some(candidate.id))
                        }
                    } label: {
                        Text("经此会话跳转")
                    }
                    if model.config.jumpSessionID != nil {
                        Text("连接将先登录跳板会话，再经其转发抵达本会话；凭据、主机密钥分别独立校验")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Section("认证") {
                    Picker("方式", selection: $model.config.auth) {
                        ForEach(AuthMethod.allCases, id: \.self) { method in
                            Text(method.label).tag(method)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()

                    if model.config.auth == .password {
                        SecureField(
                            model.isNew ? "密码（存入钥匙串）" : "留空保持原密码不变",
                            text: $model.passwordInput
                        )
                    } else {
                        HStack {
                            LabeledTextField(label: "私钥", placeholder: "~/.ssh/id_ed25519", text: $model.config.keyPath)
                            Button("浏览…") { chooseKeyFile() }
                        }
                        Text("支持无口令的 OpenSSH ed25519 密钥")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .formStyle(.grouped)

            Divider()

            HStack {
                Button("取消", role: .cancel) {
                    appState.activeSheet = nil
                }
                Spacer()
                if !model.isNew {
                    Button("保存并连接") {
                        appState.saveAndConnect(model)
                    }
                    .disabled(!model.isValid)
                }
                Button(model.isNew ? "保存" : "保存") {
                    appState.saveEditor(model)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!model.isValid)
            }
            .padding(12)
        }
        .frame(width: 460)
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

/// 统一样式的 Labeled TextField
struct LabeledTextField: View {
    let label: String
    var placeholder: String
    @Binding var text: String

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
            TextField(placeholder, text: $text)
                .textFieldStyle(.roundedBorder)
        }
    }
}
