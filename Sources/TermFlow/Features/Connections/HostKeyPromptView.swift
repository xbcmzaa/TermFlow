import SwiftUI

/// 主机密钥确认弹窗（TOFU）
/// - 首次连接：展示指纹，用户确认信任后才继续
/// - 密钥变更：红色高危警告（可能被中间人攻击），默认拒绝
struct HostKeyPromptView: View {
    @EnvironmentObject var appState: AppState
    @ObservedObject var model: HostKeyPromptModel

    var body: some View {
        VStack(spacing: 14) {
            // 图标 + 标题
            VStack(spacing: 6) {
                Image(systemName: model.isKeyChange ? "exclamationmark.triangle.fill" : "lock.shield")
                    .font(.system(size: 30))
                    .foregroundStyle(model.isKeyChange ? TermFlowPalette.statusError : TermFlowPalette.accent)
                Text(model.isKeyChange ? "主机密钥已变更" : "首次连接该服务器")
                    .font(.headline)
                Text(model.endpointText)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .padding(.top, 8)

            Text(model.isKeyChange
                 ? "该服务器的主机密钥与已信任记录不一致。这通常意味着服务器重装/换 IP，但也可能是中间人攻击。请确认后方可继续。"
                 : "无法验证该服务器的真实性，只能核对指纹。与服务器管理员核对下列指纹一致后再信任。")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .frame(width: 300, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)

            // 指纹信息卡
            VStack(alignment: .leading, spacing: 8) {
                if model.isKeyChange, let existing = model.existing {
                    fingerprintRow(label: "已信任指纹", value: existing.fingerprint, color: .secondary)
                    Divider()
                    fingerprintRow(label: "当前指纹", value: model.challenge.fingerprint, color: TermFlowPalette.statusError)
                } else {
                    fingerprintRow(label: "密钥类型", value: model.challenge.keyType, color: .secondary)
                    fingerprintRow(label: "指纹", value: model.challenge.fingerprint, color: .primary)
                }
            }
            .padding(10)
            .frame(width: 300, alignment: .leading)
            .background(TermFlowPalette.rowHover)
            .overlay(
                RoundedRectangle(cornerRadius: 4)
                    .strokeBorder(TermFlowPalette.textSecondary.opacity(0.3))
            )

            // 操作按钮
            HStack {
                Button("拒绝连接") {
                    appState.activeSheet = nil  // 触发 didSet → resolve(false)
                }
                Spacer()
                if model.isKeyChange {
                    Button("仍要信任并连接", role: .destructive) {
                        model.resolve(true)
                    }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(TermFlowPageButtonStyle(kind: .primary))
                    .controlSize(.regular)
                    .tint(TermFlowPalette.statusError)
                    .clickableCursor()
                } else {
                    TermFlowPrimaryButton("信任并连接") {
                        model.resolve(true)
                    }
                    .keyboardShortcut(.defaultAction)
                }
            }
            .frame(width: 320)
            .padding(.bottom, 8)
        }
        .padding(20)
        .frame(width: 360)
    }

    private func fingerprintRow(label: String, value: String, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.system(size: 10))
                .foregroundStyle(TermFlowPalette.textSecondary)
            Text(value)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(color)
                .textSelection(.enabled)
        }
    }
}
