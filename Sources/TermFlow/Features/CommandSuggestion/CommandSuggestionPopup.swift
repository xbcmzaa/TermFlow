import SwiftUI

// MARK: - 命令候选弹窗（P2 原生 UI）
//
// 形态：SwiftUI overlay 子层（挂在 RealTerminalPane 的 ZStack）——不抢 first responder，
// 分屏/窗口缩放/全屏自然跟随；终端保持焦点，键盘由 TermFlowTerminalView.keyDown 分流。
// 样式：TermFlowPalette 动态色（暗/浅色自动适配）、圆角 10、轻量阴影、半透明面板。
// 布局：上行高 26（图标 + 名称[匹配高亮] + 中文说明 + 类别徽标），底部快捷键提示。

struct CommandSuggestionPopup: View {
    @ObservedObject var controller: SuggestionController
    @ObservedObject private var settings = TerminalSettings.shared

    private let rowHeight: CGFloat = 26
    private let footerHeight: CGFloat = 22
    /// 知识详情条高度（B3-B；与 `CommandKnowledgeHintStrip` 内容高度一致，用于翻转定位）
    private let hintStripHeight: CGFloat = 52
    private let width: CGFloat = 360

    var body: some View {
        VStack(spacing: 0) {
            rows
            // B3-B：选中项的知识详情（只展示、不接管任何按键；没有知识条目时不占高度）
            if let hint = selectedHint {
                CommandKnowledgeHintStrip(command: hint)
            }
            footer
        }
        .frame(width: width, alignment: .leading)
        .background(TermFlowPalette.panelBackground.opacity(0.97))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(TermFlowPalette.divider))
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .shadow(color: .black.opacity(0.22), radius: 12, x: 0, y: 5)
        // 定位：锚点是光标行左下角（左上原点坐标系）
        .offset(x: max(controller.anchor.x - 2, 0),
                y: controller.flippedUp
                   ? controller.anchor.y - popupHeight - 4
                   : controller.anchor.y + 3)
        .allowsHitTesting(true)
    }

    private var popupHeight: CGFloat {
        CGFloat(controller.candidates.count) * rowHeight
            + footerHeight
            + (selectedHint == nil ? 0 : hintStripHeight)
    }

    // MARK: - 选中项的知识详情（B3-B）

    /// 当前选中候选（越界返回 nil，不崩）
    private var selectedCandidate: SuggestionCandidate? {
        guard controller.candidates.indices.contains(controller.selectedIndex) else { return nil }
        return controller.candidates[controller.selectedIndex]
    }

    /// 选中候选对应的 Shell 知识条目。
    ///
    /// **只对「命令位置的 Shell 知识库候选」取**：
    /// - 子命令 / 参数候选：详情其实是父命令的一部分，现有行内说明已足够；
    /// - 远程候选（路径 / 进程 / 主机）：不在知识库里；
    /// - 网络候选：有自己的厂商知识库与「未验证」徽标，详情在面板里看；
    ///   这里重复展示会造成两套事实源。
    ///
    /// 取数走 `ShellKnowledgeHintProvider`（统一查询层），**不是**第二套知识库；
    /// 命中缓存后为字典读取，不影响上下移动候选的响应。
    private var selectedHint: UnifiedCommand? {
        guard settings.suggestionShowsKnowledgeDetail else { return nil }
        guard let candidate = selectedCandidate,
              candidate.subcommand == nil,
              candidate.option == nil,
              candidate.remote == nil,
              candidate.network == nil,
              candidate.argumentValue == nil,
              candidate.source != .native else { return nil }
        return ShellKnowledgeHintProvider.shared.hint(named: candidate.spec.name)
    }

    // MARK: - 候选行

    private var rows: some View {
        VStack(spacing: 0) {
            ForEach(Array(controller.candidates.enumerated()), id: \.element.id) { index, candidate in
                row(candidate, index: index)
            }
        }
    }

    private func row(_ candidate: SuggestionCandidate, index: Int) -> some View {
        let selected = index == controller.selectedIndex
        return HStack(spacing: 7) {
            if settings.suggestionShowIcons {
                Image(systemName: candidate.displayIcon)
                    .font(.system(size: 11, weight: .light))
                    .foregroundStyle(TermFlowPalette.accent.opacity(selected ? 1 : 0.7))
                    .frame(width: 14)
            }
            highlightedName(candidate)
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(TermFlowPalette.textPrimary)
                .lineLimit(1)
                .frame(width: 150, alignment: .leading)
            Text(summary(for: candidate))
                .font(.system(size: 11))
                .foregroundStyle(TermFlowPalette.textSecondary)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 0)
            if let alias = candidate.matchedAlias {
                Text(alias)
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                    .padding(.horizontal, 4)
                    .background(TermFlowPalette.panelSubBackground)
                    .clipShape(Capsule())
            }
            // v0.32.0：来源徽标（§2.5）——网络未验证候选如实标注「知识库·未验证」，
            // 历史候选标「历史」；未验证徽标用警示色调（不冒充已验证）
            if let badge = candidate.sourceBadgeLabel {
                Text(badge)
                    .font(.system(size: 9))
                    .foregroundStyle(candidate.network?.verified == false
                                     ? TermFlowPalette.statusWarn
                                     : TermFlowPalette.textTertiary)
                    .padding(.horizontal, 4)
                    .background(TermFlowPalette.panelSubBackground)
                    .clipShape(Capsule())
            }
            Text(candidate.displayCategoryLabel)
                .font(.system(size: 9))
                .foregroundStyle(TermFlowPalette.textTertiary)
        }
        .padding(.horizontal, 10)
        .frame(height: rowHeight)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(selected ? TermFlowPalette.accent.opacity(0.14) : Color.clear)
        .contentShape(Rectangle())
        .onHover { hovering in
            if hovering { controller.hoverSelect(index: index) }
        }
        .onTapGesture(count: 1) { controller.clickSelect(index: index) }
        .onTapGesture(count: 2) { controller.acceptClicked(index: index) }
        .clickableCursor()
    }

    /// 名称 + 匹配高亮（命中区间用强调色加粗；子命令/参数时基准是其自身名称）
    private func highlightedName(_ candidate: SuggestionCandidate) -> Text {
        let name = candidate.displayName
        let units = Array(name.utf16)
        guard !candidate.highlightRanges.isEmpty else {
            return Text(name)
        }
        var pieces: [Text] = []
        var cursor = 0
        for range in candidate.highlightRanges {
            let lower = max(range.lowerBound, cursor)
            guard lower <= range.upperBound, range.upperBound <= units.count else { continue }
            if lower > cursor {
                let plain = String(decoding: units[cursor..<lower], as: UTF16.self)
                pieces.append(Text(plain).foregroundStyle(TermFlowPalette.textPrimary))
            }
            let hit = String(decoding: units[lower..<range.upperBound], as: UTF16.self)
            pieces.append(Text(hit).fontWeight(.semibold).foregroundStyle(TermFlowPalette.accent))
            cursor = range.upperBound
        }
        if cursor < units.count {
            let plain = String(decoding: units[cursor...], as: UTF16.self)
            pieces.append(Text(plain).foregroundStyle(TermFlowPalette.textPrimary))
        }
        return pieces.reduce(Text("")) { $0 + $1 }
    }

    private func summary(for candidate: SuggestionCandidate) -> String {
        // 子命令/参数只有中文说明数据：英文模式下显示父命令英文名，说明保持中文
        if !settings.suggestionChineseDescriptions,
           candidate.subcommand == nil, candidate.option == nil,
           candidate.remote == nil, candidate.argumentValue == nil,
           candidate.network == nil {
            return candidate.spec.summaryEN
        }
        return candidate.displaySummary
    }

    // MARK: - 底部快捷键提示（任务书 §8.1）

    private var footer: some View {
        HStack(spacing: 0) {
            if controller.isNetworkMode {
                // 网络模式：Tab 与 ? 已恒直通设备（非本地补全），提示如实省略
                footerKey("↑↓", "选择")
                footerKey("Enter", "填入")
                footerKey("Esc", "关闭")
            } else {
                footerKey("↑↓", "选择")
                footerKey("Enter", "填入")
                footerKey("Tab", "补全")
                footerKey("Esc", "关闭")
            }
            Spacer(minLength: 0)
            Text("TermFlow 补全")
                .font(.system(size: 9))
                .foregroundStyle(TermFlowPalette.textTertiary.opacity(0.7))
        }
        .padding(.horizontal, 10)
        .frame(height: footerHeight)
        .background(TermFlowPalette.panelSubBackground.opacity(0.8))
        .overlay(alignment: .top) {
            Rectangle().fill(TermFlowPalette.divider.opacity(0.6)).frame(height: 1)
        }
    }

    private func footerKey(_ key: String, _ action: String) -> some View {
        HStack(spacing: 3) {
            Text(key)
                .font(.system(size: 9, weight: .medium))
                .foregroundStyle(TermFlowPalette.textSecondary)
                .padding(.horizontal, 4)
                .padding(.vertical, 1)
                .background(TermFlowPalette.panelBackground)
                .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(TermFlowPalette.divider))
            Text(action)
                .font(.system(size: 9))
                .foregroundStyle(TermFlowPalette.textTertiary)
        }
        .padding(.trailing, 8)
    }
}