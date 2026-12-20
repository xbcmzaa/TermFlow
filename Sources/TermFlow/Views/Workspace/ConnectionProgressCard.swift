import SwiftUI

// MARK: - 非 SSH 会话连接过程（v0.33.3）
//
// Telnet / 串口 / VNC 原先只有状态条文案，连接期间中央区是空白。
// 这里复用 RDP/SSH 的「阶段 + 耗时」形态，数据全部来自真实回调（不再展示滚动日志）：
// - Telnet：TCP 建连 → Telnet 选项协商 → 首屏输出
// - 串口：打开设备 → 应用串口参数 → 等待设备输出
// - VNC：TCP 建连 → RFB 握手/认证 → 首帧画面

struct ConnectionProgressEntry: Identifiable, Sendable {
    enum Level: Sendable {
        case info
        case success
        case failure
    }

    let id = UUID()
    let date = Date()
    let text: String
    let level: Level

    init(_ text: String, level: Level = .info) {
        self.text = text
        self.level = level
    }
}

struct ConnectionProgressCard: View {
    let icon: String
    let title: String
    let target: String
    let stages: [String]
    let activeStage: Int
    let startedAt: Date?
    let failure: String?
    /// 已完成（串口等瞬时连接：短暂展示「已就绪」后自动收起）
    var isCompleted: Bool = false
    var onCancel: (() -> Void)? = nil
    var onRetry: (() -> Void)? = nil
    var onClose: (() -> Void)? = nil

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
        .frame(width: 400)
        .background(TermFlowPalette.panelBackground)
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(TermFlowPalette.divider))
        .shadow(color: .black.opacity(0.3), radius: 20, y: 6)
    }

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 15))
                .foregroundStyle(failure == nil ? TermFlowPalette.accent : TermFlowPalette.statusError)
            VStack(alignment: .leading, spacing: 1) {
                Text(headerTitle)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(failure == nil ? TermFlowPalette.textPrimary : TermFlowPalette.statusError)
                Text(target)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(TermFlowPalette.textSecondary)
            }
            Spacer()
            if failure == nil, let startedAt {
                ElapsedSeconds(since: startedAt)
            }
        }
        .padding(.horizontal, 14)
        .frame(height: 46)
    }

    private var steps: some View {
        ConnectionStepStrip(steps: stepItems)
    }

    private var stepItems: [ConnectionStepItem] {
        stages.enumerated().map { offset, stage in
            let number = offset + 1
            let state: ConnectionStepState
            if failure != nil {
                if number == activeStage {
                    state = .failed
                } else if number < activeStage {
                    state = .done
                } else {
                    state = .pending
                }
            } else if isCompleted || number < activeStage {
                state = .done
            } else if number == activeStage {
                state = .active
            } else {
                state = .pending
            }
            return ConnectionStepItem(id: offset, title: stage, state: state)
        }
    }

    private var headerTitle: String {
        if failure != nil { return "\(title.replacingOccurrences(of: "正在连接", with: ""))连接失败" }
        if isCompleted { return "连接成功" }
        return title
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let failure {
                Text(failure)
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.statusError)
                    .lineLimit(2)
                    .help(failure)
                    .frame(maxWidth: .infinity, alignment: .leading)
                HStack(spacing: 8) {
                    Spacer()
                    if let onRetry {
                        TermFlowPrimaryButton("重试", action: onRetry)
                    }
                    if let onClose {
                        Button("关闭", action: onClose)
                            .buttonStyle(TermFlowPageButtonStyle(kind: .standard))
                            .controlSize(.regular)
                    }
                }
            } else if isCompleted {
                HStack(spacing: 8) {
                    Text("会话已就绪")
                        .font(.system(size: 9))
                        .foregroundStyle(TermFlowPalette.statusOK)
                    Spacer()
                }
            } else {
                HStack(spacing: 8) {
                    if let onCancel {
                        Button("取消连接", role: .destructive, action: onCancel)
                            .controlSize(.regular)
                    }
                    Text("连接成功后自动进入会话")
                        .font(.system(size: 9))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                    Spacer()
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
    }
}

/// 连接过程全屏遮罩（中央区不可误触，不拦截菜单/快捷键）
struct ConnectionProgressOverlay: View {
    let icon: String
    let title: String
    let target: String
    let stages: [String]
    let activeStage: Int
    let startedAt: Date?
    let failure: String?
    var isCompleted: Bool = false
    var onCancel: (() -> Void)? = nil
    var onRetry: (() -> Void)? = nil
    var onClose: (() -> Void)? = nil

    var body: some View {
        ZStack {
            Rectangle()
                .fill(Color.black.opacity(0.38))
                .ignoresSafeArea()
            ConnectionProgressCard(icon: icon, title: title, target: target,
                                   stages: stages, activeStage: activeStage,
                                   startedAt: startedAt, failure: failure,
                                   isCompleted: isCompleted,
                                   onCancel: onCancel, onRetry: onRetry, onClose: onClose)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .transition(.opacity)
    }
}

private struct ElapsedSeconds: View {
    let since: Date
    @State private var now = Date()

    var body: some View {
        Text(text)
            .font(.system(size: 11, design: .monospaced))
            .foregroundStyle(TermFlowPalette.textTertiary)
            .monospacedDigit()
            .onReceive(Timer.publish(every: 0.1, on: .main, in: .common).autoconnect()) { _ in
                now = Date()
            }
    }

    private var text: String {
        String(format: "%.1fs", max(0, now.timeIntervalSince(since)))
    }
}
