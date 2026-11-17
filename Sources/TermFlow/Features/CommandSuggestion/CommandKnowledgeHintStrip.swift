import SwiftUI

// MARK: - 命令知识详情条（Phase B / B3-B）
//
// 形态：候选弹窗内部**底部一段 50 pt 的静态信息**，跟随当前选中项变化。
//
// 三条硬约束（ADR-022）：
//   1. **不接管任何按键** —— 本视图不含 Button / 快捷键 / 焦点，纯展示；
//   2. **不新增弹窗** —— 挂在既有 `CommandSuggestionPopup` 内部，位置与尺寸随弹窗走；
//   3. **不编造事实** —— 每个字段直接取自 `UnifiedCommand`；知识库没有的字段（例如
//      「使用示例」）**不显示**，而不是用命令名拼一句假的示例。
//
// 数据来自 `ShellKnowledgeHintProvider`（统一查询层 → `ShellKnowledgeAdapter`），
// 与面板/Root 知识库同一份 JSON、同一套字段映射。

struct CommandKnowledgeHintStrip: View {

    /// 当前选中候选项对应的知识条目（非 nil 才渲染本视图）
    let command: UnifiedCommand

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            insertRow
            parameterRow
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(TermFlowPalette.panelSubBackground.opacity(0.55))
        .overlay(alignment: .top) {
            Rectangle().fill(TermFlowPalette.divider.opacity(0.6)).frame(height: 1)
        }
    }

    // MARK: 第一行：插入模板 + 事实标记

    private var insertRow: some View {
        HStack(spacing: 6) {
            tag("插入")
            Text(insertText)
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(TermFlowPalette.textPrimary)
                .lineLimit(1)
                .truncationMode(.middle)

            // 验证状态如实展示：知识库条目全部 `verified == false`（首批未实机核实）
            if command.verification != .verified {
                smallTag("未核实", color: TermFlowPalette.statusWarn)
            }
            // `requires_remote_validation` 是知识库的**原始字段**，不推断
            if command.requiresRemoteValidation {
                smallTag("需远端验证", color: TermFlowPalette.textTertiary)
            }
            Spacer(minLength: 0)
            Text(command.category.label)
                .font(.system(size: 9))
                .foregroundStyle(TermFlowPalette.textTertiary)
        }
    }

    // MARK: 第二行：参数 / 别名

    private var parameterRow: some View {
        HStack(spacing: 6) {
            tag("参数")
            Text(parameterText)
                .font(.system(size: 10))
                .foregroundStyle(TermFlowPalette.textSecondary)
                .lineLimit(1)
                .truncationMode(.tail)
            if !command.shellAliases.isEmpty {
                Text("别名 " + command.shellAliases.prefix(3).joined(separator: " / "))
                    .font(.system(size: 9))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
    }

    // MARK: 文案

    private var insertText: String {
        command.shellInsertTemplate ?? command.title
    }

    /// 参数摘要：知识库有 `options` 就逐条列「名称 + 中文说明」；
    /// 没有就**明说没有**（而不是显示空行或编造默认参数）。
    private var parameterText: String {
        let options = command.shellOptionSummaries(limit: 4)
        guard !options.isEmpty else {
            return "知识库未声明该命令的参数（不推断）"
        }
        let total = command.shellAttributes?.options.count ?? options.count
        let joined = options.joined(separator: " · ")
        return total > options.count ? joined + " …（共 \(total) 项）" : joined
    }

    // MARK: 小组件

    private func tag(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 8.5, weight: .medium))
            .foregroundStyle(TermFlowPalette.textTertiary)
            .padding(.horizontal, 4)
            .frame(height: 13)
            .background(TermFlowPalette.panelBackground)
            .overlay(RoundedRectangle(cornerRadius: 3).strokeBorder(TermFlowPalette.divider))
            .clipShape(RoundedRectangle(cornerRadius: 3))
    }

    private func smallTag(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.system(size: 8.5))
            .foregroundStyle(color)
            .padding(.horizontal, 4)
            .frame(height: 13)
            .background(color.opacity(0.08))
            .clipShape(Capsule())
    }
}
