import SwiftUI

/// 连接时缺少密码的凭据输入弹窗（终端 / 文件管理两种意图）
/// 状态由 CredentialPromptModel 承载，视图重建不丢输入
struct CredentialPromptView: View {
    @EnvironmentObject var appState: AppState
    @ObservedObject var model: CredentialPromptModel
    @FocusState private var fieldFocused: Bool

    var body: some View {
        VStack(spacing: 16) {
            VStack(spacing: 6) {
                Image(systemName: model.kind == .keyPassphrase
                      ? "lock.doc"
                      : (model.intent == .terminal ? "key.horizontal" : "externaldrive.badge.person.crop"))
                    .font(.system(size: 28))
                    .foregroundStyle(.secondary)
                Text(model.kind == .keyPassphrase
                     ? "需要私钥口令"
                     : (model.intent == .terminal ? "需要密码" : "打开文件管理"))
                    .font(.headline)
                Text("\(model.config.username)@\(model.config.endpoint)")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                if model.kind == .keyPassphrase {
                    Text("该会话的私钥文件已加密，连接需提供口令")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.top, 8)

            SecureField(model.kind.subtitle, text: $model.password)
                .textFieldStyle(.roundedBorder)
                .frame(width: 260)
                .focused($fieldFocused)
                .onSubmit(appState.confirmCredential)

            Toggle(model.kind.saveLabel, isOn: $model.saveToKeychain)
                .frame(width: 260, alignment: .leading)

            HStack {
                Button("取消") {
                    appState.activeSheet = nil
                }
                Spacer()
                Button("连接") {
                    appState.confirmCredential()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(model.password.isEmpty)
            }
            .frame(width: 260)
            .padding(.bottom, 8)
        }
        .padding(20)
        .onAppear { fieldFocused = true }
    }
}
