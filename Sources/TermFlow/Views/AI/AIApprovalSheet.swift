import SwiftUI

// MARK: - 执行批准界面（Phase 7）
//
// 用户看到的是「具体目标 + 具体命令/内容 + 目的 + 影响 + 风险等级」。
// 批准只对当前步骤、当前目标、当前内容摘要有效；内容变化或目标变化后需要重新批准。

struct AIApprovalSheet: View {
    let request: AIApprovalRequest
    let onApprove: () -> Void
    let onReject: () -> Void

    @Environment(\.dismiss) private var dismiss
    /// 默认焦点放在「拒绝」：避免 Return 误触发批准并执行
    @FocusState private var rejectFocused: Bool

    private var isHighImpact: Bool {
        request.risk >= .high || request.level == .highRisk || request.level == .sudo
    }

    private var riskColor: Color {
        switch request.risk {
        case .low: return TermFlowPalette.statusOK
        case .medium: return TermFlowPalette.statusInfo
        case .high: return TermFlowPalette.statusWarn
        case .critical: return TermFlowPalette.statusError
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: request.level == .sudo ? "lock.shield.fill" : "hand.raised.fill")
                    .font(.system(size: 13))
                    .foregroundStyle(riskColor)
                VStack(alignment: .leading, spacing: 1) {
                    Text("需要你的批准")
                        .font(.system(size: 13, weight: .semibold))
                    Text("\(request.targetName) · \(request.targetHost)")
                        .font(.system(size: 9.5))
                        .foregroundStyle(TermFlowPalette.textSecondary)
                }
                Spacer()
                Text("\(request.level.label) · \(request.risk.label)风险")
                    .font(.system(size: 9, weight: .medium))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(riskColor.opacity(0.14))
                    .foregroundStyle(riskColor)
                    .clipShape(RoundedRectangle(cornerRadius: 5))
            }

            VStack(alignment: .leading, spacing: 2) {
                Text("工具：\(request.toolName) · \(request.title)")
                    .font(.system(size: 10, weight: .medium))
                Text("目的：\(request.purpose)")
                    .font(.system(size: 9.5))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                Text("影响：\(request.impact)")
                    .font(.system(size: 9.5))
                    .foregroundStyle(TermFlowPalette.textSecondary)
            }

            VStack(alignment: .leading, spacing: 3) {
                Text("将执行的内容")
                    .font(.system(size: 9, weight: .medium))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                ScrollView {
                    Text(request.commandText.isEmpty ? "（只读查询）" : request.commandText)
                        .font(.system(size: 9, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(6)
                }
                .frame(maxHeight: 160)
                .background(TermFlowPalette.terminalBackground)
                .clipShape(RoundedRectangle(cornerRadius: 5))

                if request.hiddenSecretCount > 0 {
                    Label("命令中有 \(request.hiddenSecretCount) 处敏感参数已隐藏；执行时使用原始值，此处只展示安全版本。",
                          systemImage: "eye.slash")
                        .font(.system(size: 8.5))
                        .foregroundStyle(TermFlowPalette.textSecondary)
                }
            }

            if request.level == .sudo {
                Label("该操作使用 sudo（远端以 sudo -n 执行，不会询问或保存密码）。",
                      systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 8.5))
                    .foregroundStyle(TermFlowPalette.statusWarn)
            }

            if isHighImpact {
                VStack(alignment: .leading, spacing: 3) {
                    Label("高风险操作", systemImage: "exclamationmark.octagon.fill")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(TermFlowPalette.statusError)
                    Text("该操作影响较大且可能不可逆。请确认目标服务器与执行内容；批准仅对本次步骤有效，不会复用到其他步骤或服务器。")
                        .font(.system(size: 9))
                        .foregroundStyle(TermFlowPalette.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(7)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 6)
                        .fill(TermFlowPalette.statusError.opacity(0.10))
                )
            }

            Text("批准仅对本次步骤有效；命令内容变化、目标服务器切换、连接断开或身份冲突后会自动失效。")
                .font(.system(size: 8.5))
                .foregroundStyle(TermFlowPalette.textTertiary)
                .fixedSize(horizontal: false, vertical: true)

            HStack {
                Spacer()
                Button("拒绝") {
                    onReject()
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                .focused($rejectFocused)
                Button("批准并执行") {
                    onApprove()
                    dismiss()
                }
            }
        }
        .padding(14)
        .frame(width: 460)
        .interactiveDismissDisabled(true)
        .onAppear { rejectFocused = true }
    }
}
