import SwiftUI
import AppKit

/// RDP 连接过程视图（v0.28.39）：工作区内联状态界面（非 sheet、非系统弹窗）。
///
/// 数据源全部来自 `RDPNativeEngine.stage` / `connectLog`——阶段只由真实 FreeRDP
/// 事件推进（CONNECTING / 首个通道连接 / PostConnect / 首帧），不做百分比伪造；
/// 无法细分的子步骤（TLS/NLA）在阶段描述里如实标注「由 FreeRDP 统一完成」。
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
            HStack(spacing: 0) {
                steps
                    .frame(width: 236)
                    .padding(.vertical, 8)
                    .background(TermFlowPalette.panelSubBackground.opacity(0.45))
                Divider().overlay(TermFlowPalette.divider)
                logs
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Divider().overlay(TermFlowPalette.divider)
            footer
        }
        .frame(width: 660, height: 384)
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

    // MARK: 步骤列表（只对真实事件打勾）

    private var steps: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(RDPNativeEngine.Stage.allCases, id: \.rawValue) { stage in
                stepRow(stage)
            }
            Spacer(minLength: 4)
            Text(currentDetail)
                .font(.system(size: 9))
                .foregroundStyle(TermFlowPalette.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 10)
        }
        .padding(.horizontal, 8)
    }

    private var currentDetail: String {
        if failureMessage != nil { return "连接已终止；可重试或关闭标签" }
        let stage = session.engine.stage
        if session.phase == .connected, stage == .syncing {
            return "远程桌面已建立，正在等待首帧画面…"
        }
        return stage.detail
    }

    private func stepRow(_ stage: RDPNativeEngine.Stage) -> some View {
        let current = session.engine.stage
        let failed = failureMessage != nil
        let done = current.rawValue > stage.rawValue
        let active = current == stage && !done
        return HStack(spacing: 8) {
            Group {
                if failed && active {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(TermFlowPalette.statusError)
                } else if done {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(TermFlowPalette.statusOK)
                } else if active {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Image(systemName: "circle.dotted")
                        .foregroundStyle(TermFlowPalette.textTertiary)
                }
            }
            .frame(width: 16, height: 16)

            Text(stage.title)
                .font(.system(size: 11, weight: active || done ? .medium : .regular))
                .foregroundStyle(failed && active
                                 ? TermFlowPalette.statusError
                                 : done || active ? TermFlowPalette.textPrimary
                                                  : TermFlowPalette.textSecondary)
            Spacer(minLength: 0)
        }
        .frame(height: 33)
        .padding(.horizontal, 6)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(active ? TermFlowPalette.accent.opacity(0.10) : Color.clear)
        )
    }

    // MARK: 日志面板

    private var logs: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Text("连接日志")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                Spacer()
                Text("\(session.engine.connectLog.count) 行")
                    .font(.system(size: 9))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                Button {
                    let joined = session.engine.connectLog
                        .map { Self.logText($0) }
                        .joined(separator: "\n")
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(joined, forType: .string)
                } label: {
                    Label("复制日志", systemImage: "doc.on.doc")
                        .font(.system(size: 10))
                }
                .controlSize(.small)
                .buttonStyle(.borderless).clickableCursor()
                .help("复制全部连接日志（不含密码等敏感信息）")
            }
            .padding(.horizontal, 10)
            .frame(height: 26)

            RDPConnectLogScroller(lines: session.engine.connectLog)
                .background(TermFlowPalette.terminalBackground.opacity(0.35))
        }
    }

    private static func logText(_ line: RDPNativeEngine.ConnectLogLine) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.SSS"
        return "[\(formatter.string(from: line.date))] \(line.text)"
    }

    // MARK: 底部按钮

    private var footer: some View {
        HStack(spacing: 8) {
            if let failureMessage {
                Text(failureMessage)
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.statusError)
                    .lineLimit(2)
                    .help(failureMessage)
            } else {
                Button("取消连接", role: .destructive, action: onCancel)
                    .controlSize(.regular)
                Text("取消将中断连接并关闭此标签")
                    .font(.system(size: 9))
                    .foregroundStyle(TermFlowPalette.textTertiary)
            }
            Spacer()
            if failureMessage != nil {
                TermFlowPrimaryButton("重试", action: onRetry)
                    .keyboardShortcut(.defaultAction)
                Button("关闭", action: onCloseFailure)
                    .buttonStyle(TermFlowPageButtonStyle(kind: .standard))
                    .controlSize(.regular)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }
}

// MARK: - 日志滚动区（自动滚底）

private struct RDPConnectLogScroller: View {
    let lines: [RDPNativeEngine.ConnectLogLine]

    private func color(for level: RDPNativeEngine.ConnectLogLine.Level) -> Color {
        switch level {
        case .info: return TermFlowPalette.textSecondary
        case .success: return TermFlowPalette.statusOK
        case .failure: return TermFlowPalette.statusError
        }
    }

    private func text(_ line: RDPNativeEngine.ConnectLogLine) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.SSS"
        return "[\(formatter.string(from: line.date))] \(line.text)"
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(lines) { line in
                        Text(text(line))
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(color(for: line.level))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .id(line.id)
                    }
                    Color.clear.frame(height: 2).id("bottom")
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
            }
            .onChange(of: lines.count) { _ in
                withAnimation(.easeOut(duration: 0.15)) {
                    proxy.scrollTo("bottom", anchor: .bottom)
                }
            }
            .onAppear {
                proxy.scrollTo("bottom", anchor: .bottom)
            }
        }
    }
}

// MARK: - 耗时（0.1s 粒度刷新）

private struct ElapsedTimer: View {
    let since: Date
    @State private var now = Date()

    var body: some View {
        Text(elapsedText)
            .monospacedDigit()
            .onReceive(Timer.publish(every: 0.1, on: .main, in: .common).autoconnect()) { _ in
                now = Date()
            }
    }

    private var elapsedText: String {
        let t = max(0, now.timeIntervalSince(since))
        return String(format: "%.1fs", t)
    }
}