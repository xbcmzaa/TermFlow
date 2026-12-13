import SwiftUI
import AppKit

// MARK: - 连接过程弹窗（v0.28.1：点击连接的实时反馈）
//
// 形态：主窗口 overlay 浮层（非 sheet——凭据/TOFU 确认已占用 sheet 位，
// 连接中 TOFU 触发时两者可共存，弹窗顺序为 凭据(sheet) → 连接(overlay) → TOFU(sheet)）。
// 数据源：TerminalSession.connectStep / connectLog（不伪造：步骤推进点均为真实点位；
// 「建立连接」与「认证身份」在 Citadel connect 返回时一并完成，日志中如实标注）。
//
// 观察：卡片内容直接 @ObservedObject session（嵌套 ObservableObject 不会自动冒泡，
// 失败/就绪均从 session.phase 派生计算，不靠 onChange 转发——初始即失败的快照渲染
// 与真实过渡两种路径都正确）。
//
// 交互：就绪后 0.8s 自动关闭（保留短暂「全部完成」观感）；失败保留弹窗供重试；
// 取消 = 中断连接并移除标签（abort）。

struct ConnectProgressOverlay: View {
    @ObservedObject var flow: AppState.ConnectFlowState
    /// 中断连接并移除标签（取消按钮）
    var onAbort: () -> Void
    /// 仅关闭弹窗，连接后台继续（就绪自动关 / 失败关闭）
    var onDismiss: () -> Void
    /// 失败后重连（原标签原位）
    var onRetry: () -> Void
    /// v0.28.92：认证被拒后重新输入密码（原标签原位替换）
    var onReenterCredentials: () -> Void = {}

    var body: some View {
        ZStack {
            // 遮罩：点击不穿透（连接等待期间主区不可操作，避免误触）
            Rectangle()
                .fill(Color.black.opacity(0.32))
                .ignoresSafeArea()

            ConnectProgressCard(session: flow.session, startedAt: flow.startedAt,
                                onAbort: onAbort, onDismiss: onDismiss, onRetry: onRetry,
                                onReenterCredentials: onReenterCredentials)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - 卡片（直接观察 session；失败/就绪从 phase 派生）

private struct ConnectProgressCard: View {
    @ObservedObject var session: TerminalSession
    let startedAt: Date
    var onAbort: () -> Void
    var onDismiss: () -> Void
    var onRetry: () -> Void
    var onReenterCredentials: () -> Void

    /// 失败信息（从 phase 派生——初始即失败或过渡失败都正确）
    private var failureMessage: String? {
        if case .failed(let message) = session.phase { return message }
        return nil
    }

    /// 已就绪（收到首包输出；或 phase 已 connected）
    private var isReady: Bool {
        session.connectStep == .ready
    }

    @State private var autoCloseScheduled = false

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().overlay(TermFlowPalette.divider)
            body_
            Divider().overlay(TermFlowPalette.divider)
            footer
        }
        .frame(width: 640, height: 360)
        .background(TermFlowPalette.panelBackground)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(TermFlowPalette.divider))
        .shadow(color: .black.opacity(0.35), radius: 24, y: 8)
        .onChange(of: isReady) { _, ready in
            if ready { scheduleAutoClose() }
        }
        .onAppear {
            if isReady { scheduleAutoClose() }
        }
    }

    private var body_: some View {
        HStack(spacing: 0) {
            steps
                .frame(width: 168)
                .padding(.vertical, 10)
                .background(TermFlowPalette.panelSubBackground.opacity(0.5))

            logs
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // MARK: 标题（目标 + 耗时）

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: "terminal.fill")
                .font(.system(size: 14))
                .foregroundStyle(TermFlowPalette.accent)
            VStack(alignment: .leading, spacing: 1) {
                Text(failureMessage == nil ? "正在连接" : "连接失败")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(failureMessage == nil ? TermFlowPalette.textPrimary : TermFlowPalette.statusError)
                Text("\(session.config.username.isEmpty ? "" : "\(session.config.username)@")\(session.config.host):\(String(session.config.port))")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(TermFlowPalette.textSecondary)
            }
            Spacer()
            if failureMessage == nil {
                ElapsedTimer(since: startedAt)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(TermFlowPalette.textTertiary)
            }
        }
        .padding(.horizontal, 14)
        .frame(height: 44)
    }

    // MARK: 步骤列表

    private static let stepTitles: [(TerminalSession.ConnectStep, String)] = [
        (.starting, "发起连接"),
        (.connecting, "建立连接"),
        (.authenticated, "认证身份"),
        (.launchingShell, "启动 Shell"),
        (.ready, "连接就绪"),
    ]

    private var steps: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Self.stepTitles, id: \.0) { step, title in
                stepRow(step, title: title)
            }
            Spacer(minLength: 0)
            if isReady, failureMessage == nil {
                Text("已就绪，即将进入终端…")
                    .font(.system(size: 9))
                    .foregroundStyle(TermFlowPalette.statusOK)
                    .padding(.leading, 30)
            }
        }
        .padding(.horizontal, 10)
    }

    private func stepRow(_ step: TerminalSession.ConnectStep, title: String) -> some View {
        let current = session.connectStep ?? .starting
        let failed = failureMessage != nil
        let done = current.rawValue > step.rawValue || (current == .ready && step == .ready)
        let active = current == step && !done && !failed
        return HStack(spacing: 8) {
            Group {
                if failed && current == step {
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

            Text(title)
                .font(.system(size: 11, weight: active || done ? .medium : .regular))
                .foregroundStyle(failed && current == step
                                 ? TermFlowPalette.statusError
                                 : done || active ? TermFlowPalette.textPrimary : TermFlowPalette.textSecondary)
            Spacer(minLength: 0)
        }
        .frame(height: 34)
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
                Text("\(session.connectLog.count) 行")
                    .font(.system(size: 9))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                Button {
                    let joined = session.connectLog.map { $0.text }.joined(separator: "\n")
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(joined, forType: .string)
                } label: {
                    Label("复制日志", systemImage: "doc.on.doc")
                        .font(.system(size: 10))
                }
                .controlSize(.small)
                .buttonStyle(.borderless).clickableCursor()
                .help("复制全部连接日志")
            }
            .padding(.horizontal, 10)
            .frame(height: 28)

            LogScroller(lines: session.connectLog)
                .background(TermFlowPalette.terminalBackground.opacity(0.5))
        }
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
                // 取消属于破坏性操作：红色描边，与主/次按钮同 29pt 高度
                Button("取消", action: onAbort)
                    .buttonStyle(TermFlowPageButtonStyle(kind: .destructive))
                Text("取消将中断连接并移除标签")
                    .font(.system(size: 9))
                    .foregroundStyle(TermFlowPalette.textTertiary)
            }
            Spacer()
            if failureMessage != nil {
                // v0.28.92：凭据被拒时主操作是「重新输入密码」（改密码 → 原位重连），
                // 单纯重试只会拿同一条错误密码再撞一次。
                // Identity 会话的凭据在「钥匙串」，会话内输入不参与认证 → 不提供该入口。
                if session.failureNeedsCredentials, session.config.identityID == nil {
                    Button("重新输入密码", action: onReenterCredentials)
                        .buttonStyle(TermFlowPageButtonStyle(kind: .primary))
                        .keyboardShortcut(.defaultAction)
                    Button("重试", action: onRetry)
                        .buttonStyle(TermFlowPageButtonStyle(kind: .standard))
                } else {
                    // 与全局规范一致：重试 30pt 主按钮、关闭 29pt 标准按钮
                    Button("重试", action: onRetry)
                        .buttonStyle(TermFlowPageButtonStyle(kind: .primary))
                        .keyboardShortcut(.defaultAction)
                }
                Button("关闭", action: onDismiss)
                    .buttonStyle(TermFlowPageButtonStyle(kind: .standard))
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private func scheduleAutoClose() {
        guard !autoCloseScheduled else { return }
        autoCloseScheduled = true
        Task {
            try? await Task.sleep(for: .milliseconds(800))
            guard !Task.isCancelled else { return }
            onDismiss()
        }
    }
}

// MARK: - 日志滚动区（自动滚底）

private struct LogScroller: View {
    let lines: [TerminalSession.ConnectLogLine]
    @State private var revision = 0

    private func color(for level: TerminalSession.ConnectLogLine.Level) -> Color {
        switch level {
        case .info: return TermFlowPalette.textSecondary
        case .success: return TermFlowPalette.statusOK
        case .failure: return TermFlowPalette.statusError
        }
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(lines) { line in
                        Text(line.text)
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
                revision += 1   // 行已注入的快照路径：appear 后滚底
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
