import SwiftUI

// MARK: - 广播目标选择（TF-BROADCAST-MULTISHELL）
//
// 交互边界（任务书 §5）：
// - 开关保持 v0.11.0 的位置与手感：点图标 → 面板里的开关 = 原「广播输入」。
// - 开启后**只**向明确选中的 Shell 分发；焦点 Shell 不会自动成为唯一目标。
// - 目标以「会话 → Shell」两级展示，可跨 SSH 会话混选，也可只选同一会话里的部分 Shell。
// - 数量与名称始终可见（不静默）；关闭状态不参与分发，面板只给入口。

/// 终端二级标签栏右侧的广播入口：图标（开启时显示目标数量）。
struct BroadcastTargetButton: View {

    @ObservedObject var appState: AppState
    /// 当前焦点 Shell（仅用于在面板里标注，不参与目标判定）
    var focusedShellID: UUID?

    @State private var showingPicker = false

    private var isOn: Bool { appState.broadcastEnabled }
    private var count: Int { appState.broadcastTargetCount }

    var body: some View {
        Button { showingPicker.toggle() } label: {
            HStack(spacing: 3) {
                Image(systemName: isOn ? "dot.radiowaves.left.and.right.fill"
                                       : "dot.radiowaves.left.and.right")
                    .font(.system(size: 11))
                if isOn {
                    Text("\(count)")
                        .font(.system(size: 10, weight: .semibold).monospacedDigit())
                }
            }
            .foregroundStyle(isOn ? TermFlowPalette.accent : TermFlowPalette.textSecondary)
            .padding(.horizontal, isOn ? 5 : 0)
            .frame(minWidth: 22, minHeight: 22)
            .background(isOn ? TermFlowPalette.accent.opacity(0.14) : Color.clear)
            .clipShape(RoundedRectangle(cornerRadius: 4))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(isOn ? "广播输入已开启 · \(count) 个目标" : "广播输入（选择要同步输入的 Shell）")
        .popover(isPresented: $showingPicker, arrowEdge: .bottom) {
            BroadcastTargetPopover(appState: appState, focusedShellID: focusedShellID)
                .frame(width: 312)
                .background(TermFlowPalette.panelBackground)
        }
    }
}

/// 广播目标面板：开关 + 目标清单（按 SSH 会话分组）+ 全选/清空 + 安全提示。
struct BroadcastTargetPopover: View {

    @ObservedObject var appState: AppState
    var focusedShellID: UUID?

    private var isOn: Bool { appState.broadcastEnabled }

    private var enabledBinding: Binding<Bool> {
        Binding(get: { appState.broadcastEnabled },
                set: { newValue in
                    guard newValue != appState.broadcastEnabled else { return }
                    appState.toggleBroadcastInput()
                })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider().overlay(TermFlowPalette.divider)
            if isOn {
                shellList
                Divider().overlay(TermFlowPalette.divider)
                footer
            } else {
                Text("开启后，键盘输入只同步到下面勾选的 Shell；焦点 Shell 自己仍按正常通道接收。")
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
            }
        }
        .padding(.vertical, 10)
    }

    // MARK: 头部

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: isOn ? "dot.radiowaves.left.and.right.fill"
                                   : "dot.radiowaves.left.and.right")
                .font(.system(size: 12))
                .foregroundStyle(isOn ? TermFlowPalette.accent : TermFlowPalette.textSecondary)
            Text("广播输入")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(TermFlowPalette.textPrimary)
            Spacer(minLength: 4)
            Toggle("", isOn: enabledBinding)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.mini)
                .help("广播输入开关")
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 6)
    }

    // MARK: 目标清单

    private var shellList: some View {
        let groups = appState.broadcastShellGroups
        return ScrollView {
            VStack(alignment: .leading, spacing: 2) {
                if groups.isEmpty {
                    Text("当前没有打开的 SSH Shell")
                        .font(.system(size: 11))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                }
                ForEach(Array(groups.enumerated()), id: \.element.sessionID) { _, group in
                    Text(group.sessionName)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(TermFlowPalette.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .padding(.horizontal, 12)
                        .padding(.top, 6)
                        .padding(.bottom, 2)
                    ForEach(group.shells) { shell in
                        row(for: shell)
                    }
                }
            }
            .padding(.bottom, 6)
        }
        .frame(maxHeight: 236)
    }

    private func row(for shell: BroadcastShell) -> some View {
        let picked = appState.isBroadcastTarget(shell.id)
        let isFocus = shell.id == focusedShellID
        return Button {
            appState.toggleBroadcastTarget(shell.id)
        } label: {
            HStack(spacing: 7) {
                Image(systemName: picked ? "checkmark.square.fill" : "square")
                    .font(.system(size: 12))
                    .foregroundStyle(picked ? TermFlowPalette.accent : TermFlowPalette.textTertiary)
                Text(shell.displayName)
                    .font(.system(size: 11))
                    .foregroundStyle(TermFlowPalette.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if isFocus {
                    Text("焦点")
                        .font(.system(size: 9))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(TermFlowPalette.panelSubBackground)
                        .clipShape(RoundedRectangle(cornerRadius: 3))
                }
                Spacer(minLength: 4)
                if !shell.isConnected {
                    Text("未连接")
                        .font(.system(size: 9))
                        .foregroundStyle(TermFlowPalette.statusWarn)
                }
            }
            .padding(.horizontal, 12)
            .frame(height: 22)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(picked ? "从广播目标移除" : "加入广播目标")
    }

    // MARK: 底部

    private var footer: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Button("全选") { appState.selectAllBroadcastTargets() }
                    .buttonStyle(.plain)
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.accent)
                Button("取消全选") { appState.clearBroadcastTargets() }
                    .buttonStyle(.plain)
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                Spacer(minLength: 4)
                Text("已选 \(appState.broadcastTargetCount) · 已连接 \(appState.broadcastLiveTargetCount)")
                    .font(.system(size: 10).monospacedDigit())
                    .foregroundStyle(TermFlowPalette.textTertiary)
            }
            .padding(.horizontal, 12)
            .padding(.top, 8)

            Text("广播是原样输入同步：密码、sudo、rm 等输入同样会发到已选 Shell。焦点 Shell 由键盘自身通道接收，不会重复发送。")
                .font(.system(size: 9))
                .foregroundStyle(TermFlowPalette.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 12)
        }
    }
}
