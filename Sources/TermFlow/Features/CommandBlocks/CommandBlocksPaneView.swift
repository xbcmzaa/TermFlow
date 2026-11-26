import SwiftUI
import AppKit

// MARK: - 命令块视图（TF-SSH-COMMAND-BLOCKS 功能 B/C）
//
// 同一 SSH 面板内的另一种呈现方式：终端仍是底层权威，随时可切回。
// 折叠状态属于视图（CommandBlockFoldController），命令与输出属于 Shell。

struct CommandBlocksPaneView: View {

    @ObservedObject var engine: CommandBlockEngine
    @ObservedObject var fold: CommandBlockFoldController
    let theme: TerminalTheme
    var onShowTerminal: () -> Void

    @State private var searchText = ""

    private var visibleBlocks: [(index: Int, block: CommandBlock)] {
        let all = Array(engine.blocks.enumerated()).map { (index: $0.offset, block: $0.element) }
        guard !searchText.trimmingCharacters(in: .whitespaces).isEmpty else { return all }
        let needle = searchText.lowercased()
        return all.filter {
            $0.block.command.lowercased().contains(needle)
                || $0.block.output.lowercased().contains(needle)
                || ($0.block.workingDirectory?.lowercased().contains(needle) ?? false)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Rectangle().fill(TermFlowPalette.divider).frame(height: 1)

            if !engine.integrationActive {
                emptyState(
                    icon: "terminal",
                    title: "未检测到 Shell Integration",
                    detail: "命令块依赖远端 Shell 的 OSC 133 标记。终端仍可正常使用；接入 Shell Integration 后本视图会自动出现命令块。"
                )
            } else if engine.blocks.isEmpty {
                emptyState(icon: "square.stack.3d.up",
                           title: "尚无命令块",
                           detail: "在终端中执行命令后，命令、输出与退出状态会出现在这里。")
            } else if visibleBlocks.isEmpty {
                emptyState(icon: "magnifyingglass",
                           title: "没有匹配的命令",
                           detail: "清空搜索条件以查看全部命令块。")
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(visibleBlocks, id: \.block.id) { entry in
                            CommandBlockRow(
                                block: entry.block,
                                index: entry.index,
                                totalCount: engine.blocks.count,
                                fold: fold,
                                theme: theme,
                                onShowTerminal: onShowTerminal
                            )
                            Rectangle().fill(TermFlowPalette.divider.opacity(0.6)).frame(height: 1)
                        }
                    }
                }
            }
        }
        .background(Color(nsColor: theme.nsBackgroundColor))
    }

    private var header: some View {
        HStack(spacing: 8) {
            Text("命令块")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(TermFlowPalette.textPrimary)
            Text("\(engine.blocks.count) 条")
                .font(.system(size: 9.5))
                .foregroundStyle(TermFlowPalette.textTertiary)
            Spacer(minLength: 8)
            HStack(spacing: 4) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 9))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                TextField("搜索命令/输出", text: $searchText)
                    .textFieldStyle(.plain)
                    .font(.system(size: 9.5))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                    .frame(width: 150)
            }
            Button("终端", action: onShowTerminal)
                .buttonStyle(.borderless)
                .font(.system(size: 9.5))
                .foregroundStyle(TermFlowPalette.accent)
                .clickableCursor()
        }
        .padding(.horizontal, 10)
        .frame(height: 28)
    }

    private func emptyState(icon: String, title: String, detail: String) -> some View {
        VStack(spacing: 8) {
            Spacer(minLength: 0)
            Image(systemName: icon)
                .font(.system(size: 18))
                .foregroundStyle(TermFlowPalette.textTertiary)
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(TermFlowPalette.textSecondary)
            Text(detail)
                .font(.system(size: 9.5))
                .foregroundStyle(TermFlowPalette.textTertiary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 380)
            Spacer(minLength: 0)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - 单条命令块

private struct CommandBlockRow: View {

    let block: CommandBlock
    let index: Int
    let totalCount: Int
    @ObservedObject var fold: CommandBlockFoldController
    let theme: TerminalTheme
    let onShowTerminal: () -> Void

    @State private var didCopy = false

    private var isExpanded: Bool {
        fold.blockIsExpanded(block, index: index, totalCount: totalCount)
    }

    private var outputExpanded: Bool {
        fold.outputIsExpanded(block)
    }

    private var stateColor: Color {
        switch block.executionState {
        case .running: return TermFlowPalette.statusWarn
        case .succeeded: return TermFlowPalette.statusOK
        case .failed: return TermFlowPalette.statusError
        case .interrupted, .unknown: return TermFlowPalette.textTertiary
        }
    }

    /// 单块渲染上限：数据仍完整保存在引擎中，终端也可查看全部；仅限制一次性排版量
    private var renderedOutput: String {
        let limit = 200_000
        guard block.output.count > limit else { return block.output }
        return String(block.output.suffix(limit))
    }

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            Button {
                fold.toggleBlock(block, index: index, totalCount: totalCount)
            } label: {
                Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                    .frame(width: 18, height: 20)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .clickableCursor()
            .help(isExpanded ? "折叠命令块" : "展开命令块")

            VStack(alignment: .leading, spacing: 5) {
                titleRow
                if isExpanded {
                    commandText
                    outputSection
                }
            }
            .padding(.vertical, 6)
            .padding(.trailing, 12)
        }
        .padding(.leading, 6)
        .background(rowBackground)
    }

    private var titleRow: some View {
        HStack(spacing: 6) {
            Image(systemName: block.executionState.symbolName)
                .font(.system(size: 9))
                .foregroundStyle(stateColor)
            Text(block.workingDirectory ?? block.workingDirectoryPathHint)
                .font(.system(size: 9.5, design: .monospaced))
                .foregroundStyle(TermFlowPalette.textTertiary)
                .lineLimit(1)
                .truncationMode(.middle)
            if let code = block.exitCode, code != 0 {
                Text("exit \(code)")
                    .font(.system(size: 9, weight: .medium, design: .monospaced))
                    .foregroundStyle(TermFlowPalette.statusError)
            }
            if let duration = block.duration, block.executionState != .running {
                Text(formatted(duration))
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundStyle(TermFlowPalette.textTertiary)
            }
            if block.commandSource == .unavailable {
                Text("命令内容未捕获")
                    .font(.system(size: 8.5))
                    .foregroundStyle(TermFlowPalette.statusWarn)
            }
            Spacer(minLength: 4)
            if !isExpanded {
                Text(block.commandSummary)
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
    }

    private var commandText: some View {
        Text(block.command.isEmpty ? "（未捕获命令内容）" : block.command)
            .font(.system(size: 11.5, design: .monospaced))
            .foregroundStyle(block.command.isEmpty ? TermFlowPalette.textTertiary : TermFlowPalette.textPrimary)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contextMenu {
                Button("复制命令") { copy(block.command) }
                Button("在终端中查看") { onShowTerminal() }
            }
    }

    @ViewBuilder
    private var outputSection: some View {
        if block.output.isEmpty {
            Text(block.executionState == .running ? "等待输出…" : "无输出")
                .font(.system(size: 9.5, design: .monospaced))
                .foregroundStyle(TermFlowPalette.textTertiary)
        } else {
            HStack(spacing: 5) {
                Button {
                    fold.toggleOutput(block)
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: outputExpanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 8, weight: .semibold))
                        Text("输出 · \(block.outputLineCount) 行")
                            .font(.system(size: 9))
                    }
                    .foregroundStyle(TermFlowPalette.textTertiary)
                }
                .buttonStyle(.plain)
                .clickableCursor()
                if block.outputTruncated {
                    Text("超出块缓存上限（终端保留完整输出）")
                        .font(.system(size: 8.5))
                        .foregroundStyle(TermFlowPalette.statusWarn)
                }
                Spacer(minLength: 0)
                Button("复制输出") { copy(block.output) }
                    .buttonStyle(.borderless)
                    .font(.system(size: 8.5))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                    .clickableCursor()
            }

            ScrollView(.vertical) {
                Text(renderedOutput)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(6)
            }
            .frame(maxHeight: outputExpanded ? 360 : fold.policy.previewMaxHeight)
            .background(Color(nsColor: theme.nsBackgroundColor).opacity(0.6))
            .overlay(
                RoundedRectangle(cornerRadius: 4)
                    .stroke(TermFlowPalette.divider, lineWidth: 1)
            )
            .clipShape(RoundedRectangle(cornerRadius: 4))
        }
    }

    private var rowBackground: Color {
        if block.executionState == .running {
            return TermFlowPalette.statusWarn.opacity(0.06)
        }
        return Color.clear
    }

    private func copy(_ value: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
        didCopy = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { didCopy = false }
    }

    private func formatted(_ duration: TimeInterval) -> String {
        if duration < 1 { return String(format: "%.0f ms", duration * 1000) }
        if duration < 60 { return String(format: "%.1f s", duration) }
        return String(format: "%.1f min", duration / 60)
    }
}

private extension CommandBlock {
    /// 没有目录信息时不猜测远端路径
    var workingDirectoryPathHint: String { "远端目录未知" }
}
