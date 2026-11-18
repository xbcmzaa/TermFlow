import SwiftUI
import AppKit

// MARK: - 设置 › 终端与命令 › 命令补全
//
// 职责：**只配置命令补全行为**。字段与迁移前的「终端增强 → 命令补全」逐字一致，
// 不新增任何未经设计的配置项，不碰命令补全核心算法、匹配规则与终端键盘行为。
//
// 与「快捷命令」的关系：两者在设置里是两个独立分区、独立标题、独立说明——
//   快捷命令 = 保存和管理常用命令；命令补全 = 终端输入时的智能提示与补全。
// 共享知识体系不代表 UI 合并。

struct CommandCompletionSettingsPane: View {
    @ObservedObject private var settings = TerminalSettings.shared
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            Text("在终端输入命令时提供智能提示和补全。此处只配置行为；补全命令的内容管理在下方入口。")
                .font(.system(size: 12))
                .foregroundStyle(TermFlowPalette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)

            SettingsGroup("补全行为") {
                SettingsRow("命令提示", subtitle: "输入时弹出历史和常见命令建议",
                            showsDivider: true) {
                    Toggle("", isOn: $settings.suggestionEnabled)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .tint(TermFlowPalette.accent)
                }
                if settings.suggestionEnabled {
                    SettingsRow("候选数量上限") {
                        HStack(spacing: 10) {
                            Text("\(settings.maxSuggestions) 条")
                                .font(.system(size: 12, design: .monospaced))
                                .foregroundStyle(TermFlowPalette.textSecondary)
                            Stepper("", value: $settings.maxSuggestions, in: 3...15)
                                .labelsHidden()
                        }
                    }
                    SettingsRow("最少触发字符") {
                        HStack(spacing: 10) {
                            Text("\(settings.suggestionMinChars) 字符")
                                .font(.system(size: 12, design: .monospaced))
                                .foregroundStyle(TermFlowPalette.textSecondary)
                            Stepper("", value: $settings.suggestionMinChars, in: 1...3)
                                .labelsHidden()
                        }
                    }
                    SettingsRow("候选显示中文说明") {
                        Toggle("", isOn: $settings.suggestionChineseDescriptions)
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .tint(TermFlowPalette.accent)
                    }
                    SettingsRow("候选显示分类图标") {
                        Toggle("", isOn: $settings.suggestionShowIcons)
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .tint(TermFlowPalette.accent)
                    }
                    SettingsRow("显示命令知识详情",
                                subtitle: "候选下方展示参数、别名与插入模板（仅展示，不影响按键）",
                                showsDivider: true) {
                        Toggle("", isOn: $settings.suggestionShowsKnowledgeDetail)
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .tint(TermFlowPalette.accent)
                    }
                }
                // 这两项由「终端行为」迁入：无论命令提示是否开启都保留唯一入口
                SettingsRow("↑↓ 键优先切换历史命令", subtitle: "↑ / ↓ 在命令历史中切换") {
                    Toggle("", isOn: $settings.arrowKeysNavigateHistory)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .tint(TermFlowPalette.accent)
                }
                SettingsRow("远程路径补全", subtitle: "补全远端文件与目录路径", showsDivider: true) {
                    Toggle("", isOn: $settings.remotePathCompletionEnabled)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .tint(TermFlowPalette.accent)
                }
                SettingsRow("补全命令管理",
                            subtitle: "管理补全提示的置顶、频次、加锁、删除与自定义补全命令",
                            showsDivider: false) {
                    Button {
                        openWindow(id: CommandCompletionManagerView.windowID)
                    } label: {
                        HStack(spacing: 4) {
                            Text("打开管理")
                            Image(systemName: "arrow.right")
                                .font(.system(size: 10, weight: .semibold))
                        }
                    }
                    .buttonStyle(TermFlowPageButtonStyle(kind: .standard))
                    .controlSize(.small)
                    .clickableCursor()
                    .help("打开补全命令管理")
                }
            }
        }
    }
}
