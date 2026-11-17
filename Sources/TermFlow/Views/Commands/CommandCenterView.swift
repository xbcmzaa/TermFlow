import SwiftUI
import AppKit

// MARK: - 命令中心（B4 的产品入口）
//
// ## 产品定位
// **一个命令中心，两个明确的功能**：
//   - **快捷命令** —— 主动查找、管理、使用命令；
//   - **命令补全** —— 输入命令时获得智能提示与参数辅助。
//
// 两者共享同一套命令体系（四类来源 / 统一查询服务 / 收藏 / 最近使用 / 详情），
// 但**交互触发方式、候选匹配规则、终端键盘行为、执行路径**各自独立 —— 不强行统一。
//
// ## 层级
//   主窗口「命令」入口 → 命令中心窗口
//     ├─ 快捷命令：全部命令 / 我的命令 / 收藏 / 最近使用 / 系统预置 / Shell 知识库 / 网络设备知识库
//     └─ 命令补全：是什么 / 与快捷命令的区别 / 在哪些终端生效 / 当前状态 / 去哪配置
//
// ## 与既有页面的关系
//   - 旧的「命令管理」弹窗（系统预置 + 我的命令两区）已被本窗口**吸收**并删除 ——
//     不再存在两套命令管理入口；
//   - 设置页的「命令补全」只保留**行为配置**，命令内容管理迁移到本窗口的「命令补全」区；
//   - 终端工作区的快捷命令栏与实时补全**原样保留**（使用入口 vs 管理入口）。

/// 命令中心窗口标识
enum CommandCenterWindow {
    static let windowID = "command-center"
    static let title = "命令中心"
}

/// 命令中心一级分区
enum CommandCenterSection: String, CaseIterable, Identifiable {
    case quickCommands = "快捷命令"
    case completion = "命令补全"

    var id: String { rawValue }

    var icon: String {
        switch self {
        case .quickCommands: return "terminal"
        case .completion: return "text.cursor"
        }
    }

    /// 一句话说明（首次进入即可理解用途，不做冗长新手教程）
    var summary: String {
        switch self {
        case .quickCommands:
            return "查找、管理和使用常用命令。支持自定义命令、系统命令和设备知识库。"
        case .completion:
            return "在终端输入命令时提供智能候选、命令说明和参数提示。"
        }
    }
}

// MARK: - 窗口根视图

struct CommandCenterView: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject private var settings = TerminalSettings.shared
    @StateObject private var model = CommandCenterCatalogModel(snippetStore: SnippetStore.shared)
    @State private var section: CommandCenterSection = .quickCommands

    var body: some View {
        CommandCenterLayout(section: $section,
                            model: model,
                            context: appState.activeCommandContext,
                            fillTarget: CommandCenterFillTarget.resolve(appState: appState))
            .background(TermFlowPalette.windowBackground)
            // 深浅色与主窗口一致（跟随「通用 › 外观」）
            .preferredColorScheme(settings.colorScheme)
    }
}

// MARK: - 布局（不依赖 AppState，便于快照与预览）

/// 命令中心布局：左侧分区栏 + 右侧内容区
struct CommandCenterLayout: View {
    @Binding var section: CommandCenterSection
    @ObservedObject var model: CommandCenterCatalogModel
    /// 当前会话的命令上下文（nil = 没有活动会话）
    var context: CommandCenterContext?
    /// 填入目标（nil = 没有可输入的终端）
    var fillTarget: CommandCenterFillTarget?

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Rectangle().fill(TermFlowPalette.divider).frame(width: 1)
            detail
        }
    }

    // MARK: 侧栏

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 3) {
                Text(CommandCenterWindow.title)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(TermFlowPalette.textPrimary)
                Text("同一套命令体系，两个独立功能")
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textTertiary)
            }
            .padding(.horizontal, 14)
            .padding(.top, 16)
            .padding(.bottom, 12)

            ForEach(CommandCenterSection.allCases) { item in
                sidebarItem(item)
            }

            Spacer(minLength: 0)

            Rectangle().fill(TermFlowPalette.divider).frame(height: 1)
            catalogStats
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
        }
        .frame(width: 216)
        .background(TermFlowPalette.panelBackground)
    }

    private func sidebarItem(_ item: CommandCenterSection) -> some View {
        let selected = section == item
        return Button {
            section = item
        } label: {
            HStack(alignment: .top, spacing: 9) {
                Image(systemName: item.icon)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(selected ? TermFlowPalette.accent : TermFlowPalette.textSecondary)
                    .frame(width: 18, height: 18)
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.rawValue)
                        .font(.system(size: 13, weight: selected ? .semibold : .regular))
                        .foregroundStyle(selected ? TermFlowPalette.accent : TermFlowPalette.textPrimary)
                    Text(item.summary)
                        .font(.system(size: 10))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                        .multilineTextAlignment(.leading)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 8)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(selected ? TermFlowPalette.accent.opacity(0.12) : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .clickableCursor()
        .padding(.horizontal, 8)
    }

    /// 侧栏底部：目录规模一览（让用户对「命令体系有多大」有直观感受）
    private var catalogStats: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("命令体系")
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(TermFlowPalette.textSecondary)
            statLine("我的命令", model.catalogCount(for: .userSnippet))
            statLine("系统预置", model.catalogCount(for: .systemPreset))
            statLine("Shell 知识库", model.catalogCount(for: .shellKnowledge))
            statLine("网络设备知识库", model.catalogCount(for: .vendorKnowledge))
        }
    }

    private func statLine(_ title: String, _ count: Int) -> some View {
        HStack(spacing: 6) {
            Text(title)
                .font(.system(size: 10))
                .foregroundStyle(TermFlowPalette.textTertiary)
            Spacer(minLength: 0)
            Text("\(count)")
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(TermFlowPalette.textSecondary)
        }
    }

    // MARK: 详情区

    @ViewBuilder
    private var detail: some View {
        switch section {
        case .quickCommands:
            QuickCommandCenterPane(model: model, context: context, fillTarget: fillTarget)
        case .completion:
            CommandCompletionCenterPane(context: context)
        }
    }
}

// MARK: - 填入目标

/// 命令中心的填入目标（SSH / Telnet / 串口；VNC / RDP / 文件页没有可输入的命令行）
enum CommandCenterFillTarget {
    case ssh(TerminalSession)
    case raw(any RawTerminalSession)

    /// 从当前激活标签解析填入目标（nil = 没有可用终端）
    @MainActor
    static func resolve(appState: AppState) -> CommandCenterFillTarget? {
        guard let tab = appState.openTabs.first(where: { $0.id == appState.activeTabID }) else {
            return nil
        }
        switch tab {
        case .terminal(let session):
            guard session.phase == .connected else { return nil }
            return .ssh(session)
        case .telnet(let session):
            guard session.phase == .connected else { return nil }
            return .raw(session)
        case .serial(let session):
            guard session.phase == .connected else { return nil }
            return .raw(session)
        case .vnc, .rdp, .files:
            return nil
        }
    }

    /// 发送字节（**不追加换行** —— 回车才执行，与既有填入语义一致）
    @MainActor
    func send(_ text: String) {
        switch self {
        case .ssh(let session):
            session.send(Array(text.utf8))
        case .raw(let session):
            session.send(Array(text.utf8))
        }
    }
}
