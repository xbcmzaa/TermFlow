import SwiftUI
import AppKit

// MARK: - 非 SSH 会话连接过程（v0.33.3）
//
// Telnet / 串口 / VNC 原先只有状态条文案，连接期间中央区是空白。
// 这里复用 RDP/SSH 的「阶段 + 日志 + 耗时」形态，数据全部来自真实回调：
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
    let logs: [ConnectionProgressEntry]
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
            HStack(spacing: 0) {
                steps
                    .frame(width: 220)
                    .padding(.vertical, 8)
                    .background(TermFlowPalette.panelSubBackground.opacity(0.45))
                Divider().overlay(TermFlowPalette.divider)
                logPanel
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Divider().overlay(TermFlowPalette.divider)
            footer
        }
        .frame(width: 600, height: 340)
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
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(stages.enumerated()), id: \.offset) { index, stage in
                stepRow(index: index + 1, title: stage)
            }
            Spacer(minLength: 4)
        }
        .padding(.horizontal, 8)
    }

    private var headerTitle: String {
        if failure != nil { return "\(title.replacingOccurrences(of: "正在连接", with: ""))连接失败" }
        if isCompleted { return "连接成功" }
        return title
    }

    private func stepRow(index: Int, title: String) -> some View {
        let done = failure == nil && (isCompleted || index < activeStage)
        let active = !isCompleted && index == activeStage && failure == nil
        return HStack(spacing: 8) {
            Group {
                if failure != nil && active {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(TermFlowPalette.statusError)
                } else if done {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(TermFlowPalette.statusOK)
                } else if active {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: "circle.dotted")
                        .foregroundStyle(TermFlowPalette.textTertiary)
                }
            }
            .frame(width: 16, height: 16)

            Text(title)
                .font(.system(size: 11, weight: active || done ? .medium : .regular))
                .foregroundStyle(failure != nil && active
                                 ? TermFlowPalette.statusError
                                 : done || active ? TermFlowPalette.textPrimary
                                                  : TermFlowPalette.textSecondary)
            Spacer(minLength: 0)
        }
        .frame(height: 31)
        .padding(.horizontal, 6)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(active ? TermFlowPalette.accent.opacity(0.10) : Color.clear)
        )
    }

    private var logPanel: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Text("连接日志")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                Spacer()
                Text("\(logs.count) 行")
                    .font(.system(size: 9))
                    .foregroundStyle(TermFlowPalette.textTertiary)
            }
            .padding(.horizontal, 10)
            .frame(height: 26)

            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(logs) { entry in
                            HStack(alignment: .top, spacing: 6) {
                                Text(Self.timeText(entry.date))
                                    .foregroundStyle(TermFlowPalette.textTertiary)
                                Text(entry.text)
                                    .foregroundStyle(color(for: entry.level))
                            }
                            .font(.system(size: 10, design: .monospaced))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .id(entry.id)
                        }
                        Color.clear.frame(height: 2).id("bottom")
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                }
                .background(TermFlowPalette.terminalBackground.opacity(0.35))
                .onChange(of: logs.count) { _, _ in
                    withAnimation(.easeOut(duration: 0.12)) {
                        proxy.scrollTo("bottom", anchor: .bottom)
                    }
                }
                .onAppear { proxy.scrollTo("bottom", anchor: .bottom) }
            }
        }
    }

    private func color(for level: ConnectionProgressEntry.Level) -> Color {
        switch level {
        case .info: return TermFlowPalette.textSecondary
        case .success: return TermFlowPalette.statusOK
        case .failure: return TermFlowPalette.statusError
        }
    }

    private static func timeText(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.SSS"
        return "[\(formatter.string(from: date))]"
    }

    private var footer: some View {
        HStack(spacing: 8) {
            if let failure {
                Text(failure)
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.statusError)
                    .lineLimit(2)
                    .help(failure)
            } else if isCompleted {
                Text("会话已就绪")
                    .font(.system(size: 9))
                    .foregroundStyle(TermFlowPalette.statusOK)
            } else {
                Text("连接由真实事件驱动，成功后自动进入会话")
                    .font(.system(size: 9))
                    .foregroundStyle(TermFlowPalette.textTertiary)
            }
            Spacer()
            if failure != nil {
                if let onRetry {
                    TermFlowPrimaryButton("重试", action: onRetry)
                }
                if let onClose {
                    Button("关闭", action: onClose)
                        .buttonStyle(TermFlowPageButtonStyle(kind: .standard))
                        .controlSize(.regular)
                }
            } else if let onCancel {
                Button("取消连接", role: .destructive, action: onCancel)
                    .controlSize(.regular)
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
    let logs: [ConnectionProgressEntry]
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
                                   startedAt: startedAt, logs: logs, failure: failure,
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
