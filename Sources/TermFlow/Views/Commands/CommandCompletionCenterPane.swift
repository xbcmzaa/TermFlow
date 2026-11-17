import SwiftUI
import AppKit

// MARK: - 命令中心 · 命令补全区（B4）
//
// 产品定位：**输入命令时获得智能提示与参数辅助**。
//
// 与「快捷命令」的关系：**共享命令体系，不共享交互**。
//   - 快捷命令 = 主动查找 / 管理 / 使用；
//   - 命令补全 = 被动触发（终端输入过程中）、键盘接受、不执行命令。
//
// 本区**不复制一份命令列表**，也**不重新管理命令内容** —— 它只负责：
//   1. 说清楚命令补全是什么；
//   2. 说清楚它与快捷命令的区别；
//   3. 说清楚它在哪些终端生效、当前是否启用；
//   4. 给出行为配置入口（设置页）与补全命令管理入口（独立窗口）。

struct CommandCompletionCenterPane: View {
    /// 当前会话的命令上下文（nil = 没有活动会话；由主窗口注入，便于快照与预览）
    var context: CommandCenterContext?
    @ObservedObject private var settings = TerminalSettings.shared
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                header
                whatIsIt
                difference
                whereItWorks
                currentState
                actions
            }
            .padding(22)
            .frame(maxWidth: 720, alignment: .leading)
        }
        .background(TermFlowPalette.windowBackground)
    }

    // MARK: 头部

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 9) {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(TermFlowPalette.accent.opacity(0.14))
                    .frame(width: 34, height: 34)
                    .overlay(
                        Image(systemName: CommandCenterSection.completion.icon)
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(TermFlowPalette.accent)
                    )
                VStack(alignment: .leading, spacing: 2) {
                    Text("命令补全")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(TermFlowPalette.textPrimary)
                    Text(CommandCenterSection.completion.summary)
                        .font(.system(size: 11))
                        .foregroundStyle(TermFlowPalette.textSecondary)
                }
                Spacer(minLength: 0)
            }
        }
    }

    // MARK: 是什么

    private var whatIsIt: some View {
        block("命令补全是什么") {
            VStack(alignment: .leading, spacing: 8) {
                Text("当你在终端里输入命令时，TermFlow 会在候选区给出智能候选、命令说明和参数提示。按 Tab 接受候选即可继续输入。")
                    .font(.system(size: 12))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                Text("候选来自同一套命令体系：Shell 命令知识库、网络设备命令知识库，以及你在快捷命令里收藏或自定义过的命令。")
                    .font(.system(size: 12))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                Text("补全只提供建议，不会替你执行命令。")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(TermFlowPalette.accent)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: 区别

    private var difference: some View {
        block("与快捷命令的区别") {
            VStack(spacing: 0) {
                compareRow(
                    icon: "hand.tap",
                    title: "快捷命令",
                    detail: "你主动查找并使用命令：搜索、浏览分类、查看详情、复制、插入终端。",
                    mine: true
                )
                Rectangle().fill(TermFlowPalette.divider).frame(height: 1)
                compareRow(
                    icon: "text.cursor",
                    title: "命令补全",
                    detail: "TermFlow 在你输入时主动提示：给出候选、说明与参数，按 Tab 接受。",
                    mine: false
                )
                Rectangle().fill(TermFlowPalette.divider).frame(height: 1)
                compareRow(
                    icon: "square.stack.3d.up",
                    title: "共享的部分",
                    detail: "命令来源、命令详情、收藏状态、最近使用、分类与适用环境 —— 同一套命令体系。",
                    mine: false,
                    muted: true
                )
            }
        }
    }

    private func compareRow(icon: String,
                            title: String,
                            detail: String,
                            mine: Bool,
                            muted: Bool = false) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(muted ? TermFlowPalette.textTertiary : TermFlowPalette.accent)
                .frame(width: 20, height: 20)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(TermFlowPalette.textPrimary)
                Text(detail)
                    .font(.system(size: 11))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    // MARK: 生效范围

    private var whereItWorks: some View {
        block("在哪些终端生效") {
            VStack(alignment: .leading, spacing: 7) {
                worksRow("SSH", "Shell 智能补全（Linux / 通用终端）")
                worksRow("Telnet", "Shell 智能补全")
                worksRow("串口", "Shell 智能补全")
                worksRow("SSH / Telnet / 串口（网络设备）",
                         "按厂商与 CLI 模式筛选候选：Cisco、Huawei、H3C、Ruijie")
                worksRow("VNC / RDP", "不提供命令补全（没有可输入的命令行）")
            }
        }
    }

    private func worksRow(_ scope: String, _ detail: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text(scope)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(TermFlowPalette.textPrimary)
                .frame(width: 190, alignment: .leading)
            Text(detail)
                .font(.system(size: 11))
                .foregroundStyle(TermFlowPalette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
    }

    // MARK: 当前状态

    private var currentState: some View {
        block("当前状态") {
            VStack(alignment: .leading, spacing: 9) {
                HStack(spacing: 8) {
                    Image(systemName: settings.suggestionEnabled ? "checkmark.circle.fill" : "pause.circle.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(settings.suggestionEnabled ? TermFlowPalette.statusOK : TermFlowPalette.textTertiary)
                    Text(settings.suggestionEnabled ? "命令补全已启用" : "命令补全已关闭")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(TermFlowPalette.textPrimary)
                    Spacer(minLength: 0)
                }
                stateLine("候选数量上限", "\(settings.maxSuggestions) 条")
                stateLine("最少触发字符", "\(settings.suggestionMinChars) 字符")
                stateLine("候选显示中文说明", settings.suggestionChineseDescriptions ? "开" : "关")
                stateLine("候选显示分类图标", settings.suggestionShowIcons ? "开" : "关")
                stateLine("显示命令知识详情", settings.suggestionShowsKnowledgeDetail ? "开" : "关")
                stateLine("当前终端上下文", activeContextText)
            }
        }
    }

    private func stateLine(_ title: String, _ value: String) -> some View {
        HStack(spacing: 10) {
            Text(title)
                .font(.system(size: 11))
                .foregroundStyle(TermFlowPalette.textSecondary)
            Spacer(minLength: 0)
            Text(value)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(TermFlowPalette.textPrimary)
        }
    }

    private var activeContextText: String {
        guard let context else { return "无活动会话" }
        if context.environment.isNetworkCLI {
            return "\(context.vendor.label) · \(context.environment.label)"
        }
        return "\(context.sessionProtocol.label) · \(context.environment.label)"
    }

    // MARK: 入口

    private var actions: some View {
        block("配置与管理") {
            VStack(alignment: .leading, spacing: 10) {
                actionRow(
                    icon: "slider.horizontal.3",
                    title: "补全行为配置",
                    detail: "开关、候选数量、触发字符、说明与图标显示等行为偏好（在设置页的「终端增强 › 命令补全」中调整）。",
                    buttonTitle: "前往设置"
                ) {
                    // 设置窗口未开时 `pendingSection` 会在 SettingsView 创建时生效；
                    // 已开时直接改 `section` 也生效（见 SettingsView 的 pendingSection 处理）
                    SettingsView.pendingSection = .enhancements
                    openWindow(id: TermFlowAppDelegate.settingsWindowID)
                }
                actionRow(
                    icon: "book",
                    title: "补全命令管理",
                    detail: "管理补全提示的置顶、频次、加锁、删除与自定义补全命令。",
                    buttonTitle: "打开管理"
                ) {
                    openWindow(id: CommandCompletionManagerView.windowID)
                }
            }
        }
    }

    private func actionRow(icon: String,
                           title: String,
                           detail: String,
                           buttonTitle: String,
                           action: @escaping () -> Void) -> some View {
        HStack(alignment: .top, spacing: 11) {
            Image(systemName: icon)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(TermFlowPalette.accent)
                .frame(width: 22, height: 22)
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(TermFlowPalette.textPrimary)
                Text(detail)
                    .font(.system(size: 11))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            Button(buttonTitle) { action() }
                .buttonStyle(TermFlowPageButtonStyle(kind: .standard))
                .controlSize(.small)
                .clickableCursor()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 11)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(TermFlowPalette.panelBackground)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(TermFlowPalette.divider)
        )
    }

    // MARK: 版式

    private func block<Content: View>(_ title: String,
                                      @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(title)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(TermFlowPalette.textSecondary)
            content()
        }
    }
}
