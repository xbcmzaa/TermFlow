import SwiftUI

/// RDP 连接过程视图（v0.28.39）：工作区内联状态界面（非 sheet、非系统弹窗）。
///
/// 数据源全部来自 `RDPSessionTypes.stage`——阶段只由真实协议事件
/// 推进（安全协商 / 通道建立 / 桌面尺寸确定 / 首帧），不做百分比伪造；
/// 无法细分的子步骤（TLS/NLA）在阶段描述里如实合并呈现。
///
/// 同一视图承担：连接中（取消）、失败（原因 + 重试/关闭）。连接成功后由
/// RDPWorkspaceView 切换为真实远程画面。
struct RDPConnectingView: View {
    @ObservedObject var session: RDPNativeSession
    /// 取消连接（中断并关闭标签/窗口）
    var onCancel: () -> Void
    /// 失败后重试（走 AppState.connect 完整编排）
    var onRetry: () -> Void
    /// 失败后关闭（不重试）
    var onCloseFailure: () -> Void

    private var failureMessage: String? {
        if case .failed(let message) = session.phase { return message }
        return nil
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().overlay(TermFlowPalette.divider)
            steps
                .padding(.horizontal, 12)
                .padding(.vertical, 12)
            Divider().overlay(TermFlowPalette.divider)
            footer
        }
        .frame(width: 420)
        .background(TermFlowPalette.panelBackground)
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(TermFlowPalette.divider))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("RDP 连接状态")
    }

    // MARK: 标题（目标 + 耗时）

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: "rectangle.on.rectangle")
                .font(.system(size: 15))
                .foregroundStyle(failureMessage == nil ? TermFlowPalette.accent
                                                      : TermFlowPalette.statusError)
            VStack(alignment: .leading, spacing: 1) {
                Text(failureMessage == nil ? "正在连接远程桌面" : "远程桌面连接失败")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(failureMessage == nil ? TermFlowPalette.textPrimary
                                                          : TermFlowPalette.statusError)
                Text(targetText)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(TermFlowPalette.textSecondary)
            }
            Spacer()
            if failureMessage == nil {
                ElapsedTimer(since: session.engine.connectLog.first?.date ?? Date())
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(TermFlowPalette.textTertiary)
            }
        }
        .padding(.horizontal, 14)
        .frame(height: 46)
    }

    private var targetText: String {
        let user = session.config.username
        let prefix = user.isEmpty ? "" : "\(user)@"
        return "\(prefix)\(session.config.host):\(String(session.config.port))"
    }

    // MARK: 步骤节点（只对真实事件打勾）

    private var steps: some View {
        VStack(spacing: 10) {
            ConnectionStepStrip(steps: stepItems)
            Text(currentDetail)
                .font(.system(size: 9))
                .foregroundStyle(TermFlowPalette.textTertiary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var stepItems: [ConnectionStepItem] {
        let current = session.engine.stage
        let failed = failureMessage != nil
        return RDPSessionTypes.Stage.allCases.enumerated().map { index, stage in
            let done = current.rawValue > stage.rawValue
            let state: ConnectionStepState
            if failed && current == stage {
                state = .failed
            } else if done {
                state = .done
            } else if current == stage {
                state = .active
            } else {
                state = .pending
            }
            return ConnectionStepItem(id: index, title: stage.title, state: state)
        }
    }

    private var currentDetail: String {
        if failureMessage != nil { return "连接已终止；可重试或关闭标签" }
        let stage = session.engine.stage
        if session.phase == .connected, stage == .syncing {
            return "远程桌面已建立，正在等待首帧画面…"
        }
        return stage.detail
    }

    // MARK: 底部按钮

    private var footer: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let failureMessage {
                Text(failureMessage)
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.statusError)
                    .lineLimit(2)
                    .help(failureMessage)
                    .frame(maxWidth: .infinity, alignment: .leading)
                HStack(spacing: 8) {
                    Spacer()
                    TermFlowPrimaryButton("重试", action: onRetry)
                        .keyboardShortcut(.defaultAction)
                    Button("关闭", action: onCloseFailure)
                        .buttonStyle(TermFlowPageButtonStyle(kind: .standard))
                        .controlSize(.regular)
                }
            } else {
                HStack(spacing: 8) {
                    Button("取消连接", role: .destructive, action: onCancel)
                        .controlSize(.regular)
                    Text("取消将中断连接并关闭此标签")
                        .font(.system(size: 9))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                    Spacer()
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }
}

// MARK: - 耗时（秒级展示）

private struct ElapsedTimer: View {
    let since: Date
    @State private var now = Date()

    var body: some View {
        Text(elapsedText)
            .monospacedDigit()
            .onReceive(Timer.publish(every: 0.25, on: .main, in: .common).autoconnect()) { _ in
                now = Date()
            }
    }

    private var elapsedText: String {
        let t = max(0, now.timeIntervalSince(since))
        return "\(Int(t))s"
    }
}