import SwiftUI
import AppKit

// MARK: - AI 消息内容视图（Phase 12-A）
//
// 目标：把「一整屏连续长文字」变成可扫描的分层内容。
// - 章节标题 + 分段正文 + 独立代码块 + 表格/列表/引用；
// - 核心章节（结论 / 异常 / 风险 / 验证）默认展开，次要章节默认折叠；
// - 折叠只影响展示，原文与代码块始终完整保留；
// - 消息底部提供复制回复 / 复制代码 / 复制命令 / 章节定位，代码块自带复制按钮。

/// 统一的剪贴板写入：只写纯文本，避免混入 Markdown 装饰字符
enum AIClipboard {
    static func copy(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }
}

struct AIMessageContentView: View {
    let message: AIConversationMessage
    /// 流式生成中不做折叠，避免内容反复跳动
    var isStreaming: Bool = false
    /// 当前对话存在真实执行记录时，提供「执行证据」入口（数据来源追溯）
    var hasExecutionEvidence: Bool = false
    var onShowEvidence: (() -> Void)?

    /// 用户显式折叠/展开选择（未设置时按章节默认值）
    @State private var expansion: [Int: Bool] = [:]
    @State private var expandedCodeBlocks: Set<String> = []
    @State private var copiedToken: String?
    @State private var copyReset: Task<Void, Never>?
    @State private var hovered = false

    private var document: AIMessageDocument {
        AIMessageMarkup.parse(message.content)
    }

    var body: some View {
        let document = self.document
        let report = isStreaming ? nil : AIDiagnosisReport.detect(from: document)
        VStack(alignment: .leading, spacing: 9) {
            if let report {
                reportBar(report)
            }
            ForEach(document.sections) { section in
                sectionView(section, document: document)
            }
            footer(document)
        }
        .onHover { hovered = $0 }
        .onDisappear { copyReset?.cancel() }
    }

    // MARK: 报告摘要（总体状态 + 关键指标）

    /// 只展示模型已写出的状态与指标；数据来源始终指向真实执行记录
    private func reportBar(_ report: AIDiagnosisReport) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                if let status = report.status {
                    HStack(spacing: 4) {
                        Circle()
                            .fill(statusColor(status))
                            .frame(width: 5, height: 5)
                        Text(status.label)
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(statusColor(status))
                    }
                    .padding(.horizontal, 6)
                    .frame(height: 18)
                    .background(Capsule().fill(statusColor(status).opacity(0.12)))
                }
                if report.findingCount > 0 {
                    Text("异常 \(report.findingCount) 项")
                        .font(.system(size: 9))
                        .foregroundStyle(TermFlowPalette.textSecondary)
                }
                if report.suggestionCount > 0 {
                    Text("建议 \(report.suggestionCount) 项")
                        .font(.system(size: 9))
                        .foregroundStyle(TermFlowPalette.textSecondary)
                }
                Spacer(minLength: 4)
                if hasExecutionEvidence, let onShowEvidence {
                    Button(action: onShowEvidence) {
                        Text("执行证据")
                            .font(.system(size: 8.5))
                            .foregroundStyle(TermFlowPalette.textTertiary)
                            .padding(.horizontal, 5)
                            .frame(height: 16)
                            .background(
                                RoundedRectangle(cornerRadius: 4)
                                    .fill(TermFlowPalette.panelSubBackground)
                            )
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .clickableCursor()
                    .help("打开本对话的任务面板：查看工具调用、目标服务器、采集时间与退出码")
                }
            }
            if !report.metrics.isEmpty {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 92), spacing: 6)],
                          alignment: .leading,
                          spacing: 6) {
                    ForEach(report.metrics) { metric in
                        VStack(alignment: .leading, spacing: 1) {
                            Text(metric.name)
                                .font(.system(size: 8.5))
                                .foregroundStyle(TermFlowPalette.textTertiary)
                                .lineLimit(1)
                            Text(metric.value)
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(TermFlowPalette.textPrimary)
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 7)
                        .padding(.vertical, 5)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(TermFlowPalette.panelSubBackground)
                        )
                    }
                }
            }
        }
        .padding(8)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(TermFlowPalette.cardBackground)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(TermFlowPalette.divider)
        )
    }

    private func statusColor(_ status: AIOverallStatus) -> Color {
        switch status {
        case .normal: return TermFlowPalette.statusOK
        case .atRisk: return TermFlowPalette.statusWarn
        case .abnormal: return TermFlowPalette.statusError
        case .insufficientData: return TermFlowPalette.textTertiary
        }
    }

    // MARK: 章节

    @ViewBuilder
    private func sectionView(_ section: AIMessageSection,
                             document: AIMessageDocument) -> some View {
        let expanded = isExpanded(section)
        if let heading = section.heading {
            VStack(alignment: .leading, spacing: 5) {
                Button {
                    expansion[section.id] = !expanded
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: expanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 7.5, weight: .semibold))
                            .foregroundStyle(TermFlowPalette.textTertiary)
                            .frame(width: 9)
                        Text(attributed(heading))
                            .font(headingFont(level(for: section, in: document)))
                            .foregroundStyle(section.isCore
                                             ? TermFlowPalette.textPrimary
                                             : TermFlowPalette.textSecondary)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .clickableCursor()
                .help(expanded ? "收起该章节" : "展开该章节")

                if expanded {
                    blocksView(bodyBlocks(section), sectionID: section.id)
                } else {
                    collapsedHint(section)
                }
            }
            .padding(.top, section.id == 0 ? 0 : 2)
        } else {
            blocksView(bodyBlocks(section), sectionID: section.id)
        }
    }

    /// 折叠态只显示长度提示，不截断内容本身
    private func collapsedHint(_ section: AIMessageSection) -> some View {
        HStack(spacing: 4) {
            Text("已折叠 · \(section.plainText.count) 字")
                .font(.system(size: 9))
                .foregroundStyle(TermFlowPalette.textTertiary)
            Text("点击标题展开")
                .font(.system(size: 9))
                .foregroundStyle(TermFlowPalette.textTertiary.opacity(0.8))
            Spacer(minLength: 0)
        }
        .padding(.leading, 13)
    }

    private func bodyBlocks(_ section: AIMessageSection) -> [AIMessageBlock] {
        var blocks = section.blocks
        if section.heading != nil, case .heading = blocks.first {
            blocks.removeFirst()
        }
        return blocks
    }

    private func level(for section: AIMessageSection, in document: AIMessageDocument) -> Int {
        for block in section.blocks {
            if case .heading(let level, _) = block { return level }
        }
        return 2
    }

    private func headingFont(_ level: Int) -> Font {
        switch level {
        case 1: return .system(size: 13, weight: .semibold)
        case 2: return .system(size: 12, weight: .semibold)
        default: return .system(size: 11.5, weight: .semibold)
        }
    }

    private func isExpanded(_ section: AIMessageSection) -> Bool {
        if isStreaming { return true }
        return expansion[section.id] ?? section.isCore
    }

    // MARK: 内容块

    @ViewBuilder
    private func blocksView(_ blocks: [AIMessageBlock], sectionID: Int) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { offset, block in
                blockView(block, token: "\(sectionID)-\(offset)")
            }
        }
        .padding(.leading, 13)
    }

    @ViewBuilder
    private func blockView(_ block: AIMessageBlock, token: String) -> some View {
        switch block {
        case .heading(let level, let text):
            Text(attributed(text))
                .font(headingFont(level))
                .foregroundStyle(TermFlowPalette.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 2)

        case .paragraph(let text):
            Text(attributed(text))
                .font(.system(size: 11.5))
                .foregroundStyle(TermFlowPalette.textPrimary)
                .lineSpacing(2.5)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)

        case .bulletList(let items):
            VStack(alignment: .leading, spacing: 3) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    HStack(alignment: .firstTextBaseline, spacing: 5) {
                        Text("•")
                            .font(.system(size: 11))
                            .foregroundStyle(TermFlowPalette.textTertiary)
                        Text(attributed(item))
                            .font(.system(size: 11.5))
                            .foregroundStyle(TermFlowPalette.textPrimary)
                            .lineSpacing(2)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }

        case .orderedList(let items):
            VStack(alignment: .leading, spacing: 3) {
                ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                    HStack(alignment: .firstTextBaseline, spacing: 5) {
                        Text("\(index + 1).")
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(TermFlowPalette.textTertiary)
                            .frame(minWidth: 14, alignment: .trailing)
                        Text(attributed(item))
                            .font(.system(size: 11.5))
                            .foregroundStyle(TermFlowPalette.textPrimary)
                            .lineSpacing(2)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }

        case .code(let language, let code):
            codeBlockView(language: language, code: code, token: token)

        case .quote(let text):
            HStack(alignment: .top, spacing: 7) {
                RoundedRectangle(cornerRadius: 1)
                    .fill(TermFlowPalette.divider)
                    .frame(width: 2)
                Text(attributed(text))
                    .font(.system(size: 11))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                    .lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .fixedSize(horizontal: false, vertical: true)

        case .table(let headers, let rows):
            tableView(headers: headers, rows: rows)

        case .divider:
            Rectangle()
                .fill(TermFlowPalette.divider)
                .frame(height: 1)
                .padding(.vertical, 1)
        }
    }

    /// 代码块：独立复制按钮 + 行数提示 + 默认限高（展开可看全部）
    private func codeBlockView(language: String, code: String, token: String) -> some View {
        let lineCount = max(1, code.components(separatedBy: "\n").count)
        let expanded = expandedCodeBlocks.contains(token)
        let collapsedHeight: CGFloat = 108
        return VStack(spacing: 0) {
            HStack(spacing: 5) {
                Text(language.isEmpty ? "代码" : language.uppercased())
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                Text("\(lineCount) 行")
                    .font(.system(size: 8.5, design: .monospaced))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                Spacer(minLength: 4)
                if lineCount > 8 {
                    Button {
                        if expanded {
                            expandedCodeBlocks.remove(token)
                        } else {
                            expandedCodeBlocks.insert(token)
                        }
                    } label: {
                        Text(expanded ? "收起" : "展开")
                            .font(.system(size: 8.5))
                            .foregroundStyle(TermFlowPalette.textSecondary)
                    }
                    .buttonStyle(.plain)
                    .clickableCursor()
                }
                codeCopyButton(code: code, token: token)
            }
            .padding(.horizontal, 7)
            .frame(height: 21)

            Divider().overlay(TermFlowPalette.divider)

            ScrollView(.vertical) {
                Text(code)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(TermFlowPalette.textPrimary)
                    .lineSpacing(2)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 6)
            }
            .frame(maxHeight: expanded ? 340 : collapsedHeight)
            .termFlowOverlayScrollers()
        }
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(TermFlowPalette.panelSubBackground)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(TermFlowPalette.divider)
        )
    }

    private func tableView(headers: [String], rows: [[String]]) -> some View {
        let columns = max(headers.count, 1)
        return Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 0) {
            GridRow {
                ForEach(Array(headers.enumerated()), id: \.offset) { _, header in
                    Text(attributed(header))
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(TermFlowPalette.textSecondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 4)
                }
            }
            Divider().overlay(TermFlowPalette.divider).gridCellColumns(columns)
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                GridRow {
                    ForEach(0..<columns, id: \.self) { column in
                        Text(attributed(column < row.count ? row[column] : ""))
                            .font(.system(size: 10.5))
                            .foregroundStyle(TermFlowPalette.textPrimary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, 3)
                    }
                }
                Divider().overlay(TermFlowPalette.divider.opacity(0.6))
                    .gridCellColumns(columns)
            }
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 2)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(TermFlowPalette.cardBackground)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(TermFlowPalette.divider)
        )
    }

    // MARK: 底部操作

    private func footer(_ document: AIMessageDocument) -> some View {
        HStack(spacing: 3) {
            Text(message.createdAt.formatted(date: .omitted, time: .shortened))
                .font(.system(size: 8.5, design: .monospaced))
                .foregroundStyle(TermFlowPalette.textTertiary)
            Spacer(minLength: 4)
            actionButton("复制回复", systemImage: "doc.on.doc", token: "full") {
                copy(message.content, token: "full")
            }
            moreMenu(document)
        }
        .opacity(hovered ? 1 : 0.85)
    }

    /// 窄面板下把次要操作收进「更多」，主操作（复制回复）始终可见
    private func moreMenu(_ document: AIMessageDocument) -> some View {
        Menu {
            if !document.codeBlocks.isEmpty {
                ForEach(document.codeBlocks) { block in
                    Button("复制代码 \(block.id + 1)（\(block.language.isEmpty ? "代码" : block.language)）") {
                        copy(block.code, token: "code-\(block.id)")
                    }
                }
                Divider()
            }
            if let command = document.commandBlocks.last {
                Button("复制命令") { copy(command.code, token: "command") }
                Divider()
            }
            if document.isStructured {
                Button("展开全部") { expandAllSections(document, expanded: true) }
                Button("只看结论") { expandAllSections(document, expanded: false) }
            }
            if document.headings.count >= 3 {
                Divider()
                ForEach(document.sections.filter { $0.heading != nil }) { section in
                    Button("展开：\(section.heading ?? "")") { expansion[section.id] = true }
                }
            }
        } label: {
            Image(systemName: copiedToken == nil ? "ellipsis.circle" : "checkmark.circle")
                .font(.system(size: 10))
                .foregroundStyle(copiedToken == nil
                                 ? TermFlowPalette.textTertiary
                                 : TermFlowPalette.statusOK)
                .frame(width: 18, height: 18)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("更多操作：复制代码 / 复制命令 / 章节定位 / 折叠控制")
    }

    private func expandAllSections(_ document: AIMessageDocument, expanded: Bool) {
        for section in document.sections {
            expansion[section.id] = expanded ? true : section.isCore
        }
    }

    private func codeCopyButton(code: String, token: String) -> some View {
        let copied = copiedToken == token
        return Button {
            copy(code, token: token)
        } label: {
            HStack(spacing: 3) {
                Image(systemName: copied ? "checkmark" : "doc.on.doc")
                    .font(.system(size: 8, weight: .medium))
                Text(copied ? "已复制" : "复制")
                    .font(.system(size: 8.5))
            }
            .foregroundStyle(copied ? TermFlowPalette.statusOK : TermFlowPalette.textSecondary)
            .padding(.horizontal, 5)
            .frame(height: 16)
            .background(
                RoundedRectangle(cornerRadius: 4)
                    .fill(copied ? TermFlowPalette.statusOK.opacity(0.12) : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .clickableCursor()
        .help("复制该代码块（不含 Markdown 装饰字符）")
    }

    private func actionButton(_ title: String,
                              systemImage: String,
                              token: String,
                              action: @escaping () -> Void) -> some View {
        Button(action: action) {
            actionLabel(title, systemImage: systemImage, token: token)
        }
        .buttonStyle(.plain)
        .clickableCursor()
        .help(title)
    }

    private func actionLabel(_ title: String, systemImage: String, token: String) -> some View {
        let copied = copiedToken == token
        return HStack(spacing: 3) {
            Image(systemName: copied ? "checkmark" : systemImage)
                .font(.system(size: 8.5, weight: .medium))
            Text(copied ? "已复制" : title)
                .font(.system(size: 8.5))
                .lineLimit(1)
        }
        .foregroundStyle(copied ? TermFlowPalette.statusOK : TermFlowPalette.textTertiary)
        .padding(.horizontal, 5)
        .frame(height: 18)
        .background(
            RoundedRectangle(cornerRadius: 4)
                .fill(copied ? TermFlowPalette.statusOK.opacity(0.12) : Color.clear)
        )
        .contentShape(Rectangle())
    }

    private func copy(_ text: String, token: String) {
        AIClipboard.copy(text)
        copiedToken = token
        copyReset?.cancel()
        copyReset = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(1_200))
            guard !Task.isCancelled else { return }
            if copiedToken == token { copiedToken = nil }
        }
    }

    // MARK: 行内 Markdown

    /// 行内格式（粗体 / 行内代码 / 链接）交给系统解析；失败时回退为原文
    private func attributed(_ text: String) -> AttributedString {
        var options = AttributedString.MarkdownParsingOptions()
        options.interpretedSyntax = .inlineOnlyPreservingWhitespace
        options.failurePolicy = .returnPartiallyParsedIfPossible
        return (try? AttributedString(markdown: text, options: options))
            ?? AttributedString(text)
    }
}
