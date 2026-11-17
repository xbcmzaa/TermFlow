import SwiftUI

// MARK: - VNC 工作区桌面快捷动作栏（v0.31.0；v0.33.0 随 VNC 迁入主工作区标签）
//
// 按桌面环境过滤动作（Windows/Linux/macOS/unknown 各自可见集合不同，未识别只显示
// 跨平台通用项）；按键动作经 VNCActionExecutor 成对 keyDown/keyUp 发送，
// 全屏为客户端窗口行为走窗口 API。仅连接建立后可发送按键。

struct VNCQuickActionsBar: View {
    @ObservedObject var model: VNCWindowModel
    var isDetached: Bool = false
    var onToggleDetached: (() -> Void)? = nil
    /// 直接绑定全屏控制器，避免独立窗口下依赖可选 handler 的时序
    var onToggleFullScreen: (() -> Void)? = nil
    @ObservedObject private var settings = TerminalSettings.shared

    /// 桌面环境：会话内选择（未识别时可在本栏直接切换，选择结果会写回会话配置）
    private var environment: TargetEnvironment { model.desktopEnvironment }

    private var actions: [VNCDesktopAction] {
        VNCDesktopActionLibrary.visible(in: environment)
    }

    var body: some View {
        HStack(spacing: 8) {
            HStack(spacing: 4) {
                Image(systemName: "rectangle.dock")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(TermFlowPalette.statusWarn)
                Text("桌面")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(TermFlowPalette.textSecondary)
            }

            Rectangle()
                .fill(TermFlowPalette.divider)
                .frame(width: 1, height: 14)

            Menu {
                ForEach(Self.environmentOptions, id: \.self) { option in
                    Button {
                        model.setDesktopEnvironment(option)
                    } label: {
                        if option == environment {
                            Label(environmentTitle(option), systemImage: "checkmark")
                        } else {
                            Text(environmentTitle(option))
                        }
                    }
                }
            } label: {
                HStack(spacing: 3) {
                    Text(environment == .unknownDesktop ? "未识别（选择环境）" : environment.label)
                        .font(.system(size: 10, weight: .medium))
                        .lineLimit(1)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 7, weight: .bold))
                }
                .foregroundStyle(TermFlowPalette.accent)
                .padding(.horizontal, 8)
                .frame(height: 24)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(TermFlowPalette.accent.opacity(0.10))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(TermFlowPalette.accent.opacity(0.22))
                )
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help(environmentHelp)

            Spacer(minLength: 0)

            ForEach(actions) { action in
                actionButton(action)
            }

            if let onToggleDetached {
                Rectangle()
                    .fill(TermFlowPalette.divider)
                    .frame(width: 1, height: 14)
                Button(action: onToggleDetached) {
                    HStack(spacing: 4) {
                        // 与 RDP 独立窗口保持同一套图标/文案
                        Image(systemName: isDetached ? "macwindow" : "macwindow.on.rectangle")
                            .font(.system(size: 9))
                        Text(isDetached ? "返回工作区" : "独立窗口")
                            .font(.system(size: 11))
                            .lineLimit(1)
                    }
                    .foregroundStyle(TermFlowPalette.textSecondary)
                    .padding(.horizontal, 8)
                    .frame(height: 24)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(TermFlowPalette.accent.opacity(0.08))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(TermFlowPalette.accent.opacity(0.25))
                    )
                }
                .buttonStyle(.plain)
                .clickableCursor()
                .help(isDetached
                      ? "把远程桌面移回 TermFlow 主工作区标签（连接不中断）"
                      : "将远程桌面移到独立窗口（原标签页移除，连接不中断）")
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 34)
        .background(TermFlowPalette.panelSubBackground)
        .overlay(alignment: .top) {
            Rectangle().fill(TermFlowPalette.divider).frame(height: 1)
        }
    }

    private static let environmentOptions: [TargetEnvironment] = [
        .unknownDesktop, .windowsDesktop, .linuxDesktop, .macosDesktop
    ]

    private var environmentHelp: String {
        var text = "桌面环境决定可见动作集合；未识别只显示跨平台通用动作"
        if let name = model.detectedDesktopName, !name.isEmpty {
            text += "。服务器桌面名：\(name)"
        }
        if environment != .unknownDesktop {
            text += model.environmentIsManual ? "（手动选择）" : "（自动识别）"
        }
        return text
    }

    private func environmentTitle(_ option: TargetEnvironment) -> String {
        switch option {
        case .windowsDesktop: return "Windows 桌面"
        case .linuxDesktop: return "Linux 桌面"
        case .macosDesktop: return "macOS 桌面"
        default: return "未识别（仅通用动作）"
        }
    }

    private func actionButton(_ action: VNCDesktopAction) -> some View {
        Button {
            perform(action)
        } label: {
            HStack(spacing: 4) {
                Image(systemName: action.symbol)
                    .font(.system(size: 9))
                Text(action.title)
                    .font(.system(size: 11))
                    .lineLimit(1)
            }
            .foregroundStyle(TermFlowPalette.textSecondary)
            .padding(.horizontal, 8)
            .frame(height: 24)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(TermFlowPalette.accent.opacity(0.08))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(TermFlowPalette.accent.opacity(0.25))
            )
        }
        .buttonStyle(.plain)
        .clickableCursor()
        .help(action.detail)
        .disabled(!isActionAvailable(action))
    }

    /// 全屏任何状态可用（客户端窗口行为）；按键动作需已连接
    private func isActionAvailable(_ action: VNCDesktopAction) -> Bool {
        switch action.kind {
        case .toggleFullScreen:
            return true
        case .keyChord:
            return model.phase == .connected
        }
    }

    private func perform(_ action: VNCDesktopAction) {
        switch action.kind {
        case .toggleFullScreen:
            (onToggleFullScreen ?? model.toggleFullScreenHandler)?()
        case .keyChord:
            guard model.phase == .connected else { return }
            VNCActionExecutor.perform(action, sender: model) { [onToggleFullScreen] in
                (onToggleFullScreen ?? model.toggleFullScreenHandler)?()
            }
        }
    }
}
