import SwiftUI
import AppKit

// MARK: - 终端 → 高亮规则（Phase 13 重构）
//
// 结构：规则库摘要 → 分类筛选 + 搜索 → 规则表 → 规则编辑器。
// 规则真实接入终端渲染（SemanticHighlightBridge）；浅色/深色样式各自独立。
// 预设规则可复制后修改；删除自定义规则不会影响内置规则。

struct HighlightRulesSettingsPane: View {
    @ObservedObject private var store = HighlightRulesStore.shared
    @ObservedObject private var settings = TerminalSettings.shared

    @State private var editingRule: HighlightRule?
    @State private var editingIsNew = false
    @State private var searchText = ""
    @State private var selectedCategory: HighlightRuleCategory?

    private var theme: TerminalTheme { settings.theme }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            summary
            toolbar
            rulesCard
            footer
            Text("规则优先作用于未被 ANSI 着色的普通文本；同一段文字由优先级更高的规则占位，修改会立即应用到已打开的终端。\n内建语义类别（IP、URL、文件路径、错误、警告、成功、时间戳、哈希）始终先于本页规则生效：关闭本页规则不会关闭对应类别，类别开关位于「终端增强 → 语义高亮」。")
                .font(.system(size: 11))
                .foregroundStyle(TermFlowPalette.textTertiary)
                .padding(.horizontal, 4)
        }
        .sheet(item: $editingRule) { rule in
            HighlightRuleEditor(rule: rule, isNew: editingIsNew) { saved in
                if store.rules.contains(where: { $0.id == saved.id }) {
                    store.update(saved)
                } else {
                    store.add(saved)
                }
            }
        }
    }

    // MARK: 顶部摘要

    private var summary: some View {
        SettingsGroup("规则库") {
            SettingsRow("当前规则", subtitle: "共 \(store.rules.count) 条，启用 \(store.enabledCount) 条") {
                Text("\(store.enabledCount) / \(store.rules.count)")
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(TermFlowPalette.textSecondary)
            }
            SettingsRow("分类", showsDivider: false) {
                VStack(alignment: .trailing, spacing: 6) {
                    HStack(spacing: 6) {
                        categoryChip(nil, title: "全部")
                        categoryChip(.basic, title: HighlightRuleCategory.basic.title)
                        categoryChip(.operations, title: HighlightRuleCategory.operations.title)
                    }
                    HStack(spacing: 6) {
                        categoryChip(.diagnostics, title: HighlightRuleCategory.diagnostics.title)
                        categoryChip(.minimal, title: HighlightRuleCategory.minimal.title)
                        categoryChip(.custom, title: HighlightRuleCategory.custom.title)
                    }
                }
            }
        }
    }

    private func categoryChip(_ category: HighlightRuleCategory?, title: String) -> some View {
        let selected = selectedCategory == category
        let count = category.map { cat in store.rules.filter { $0.category == cat }.count }
            ?? store.rules.count
        return Button {
            selectedCategory = category
        } label: {
            Text("\(title) \(count)")
                .font(.system(size: 11, weight: selected ? .semibold : .regular))
                .foregroundStyle(selected ? TermFlowPalette.textPrimary : TermFlowPalette.textSecondary)
                .padding(.horizontal, 9)
                .frame(height: 26)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(selected ? TermFlowPalette.segmentTrack : Color.clear)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(TermFlowPalette.divider)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .clickableCursor()
    }

    // MARK: 工具条

    private var toolbar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                TextField("搜索规则名称或表达式", text: $searchText)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
            }
            .padding(.horizontal, 10)
            .frame(width: 260, height: 30)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(TermFlowPalette.segmentTrack)
            )

            Spacer(minLength: 8)

            Button {
                duplicateSelectedCategoryRule()
            } label: {
                Label("复制为新规则", systemImage: "doc.on.doc")
            }
            .buttonStyle(TermFlowPageButtonStyle(kind: .standard))
            .controlSize(.regular)
            .clickableCursor()
            .disabled(filteredRules.first == nil)
            .help("复制当前列表第一条规则并作为自定义规则编辑")

            Button {
                let maxPriority = store.rules.map(\.priority).max() ?? 0
                editingRule = HighlightRule(name: "新规则",
                                            descriptionText: "",
                                            category: .custom,
                                            pattern: "",
                                            matchType: .text,
                                            priority: maxPriority + 1,
                                            darkStyle: HighlightStyle(foreground: "#82B4F0"),
                                            lightStyle: HighlightStyle(foreground: "#1D5DB8"))
                editingIsNew = true
            } label: {
                Label("新增规则", systemImage: "plus")
            }
            .buttonStyle(TermFlowPageButtonStyle(kind: .primary))
            .controlSize(.regular)
            .tint(TermFlowPalette.accent)
            .clickableCursor()
        }
    }

    // MARK: 规则表

    private var filteredRules: [HighlightRule] {
        var rules = store.rules
        if let selectedCategory {
            rules = rules.filter { $0.category == selectedCategory }
        }
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !query.isEmpty {
            rules = rules.filter {
                $0.name.localizedCaseInsensitiveContains(query)
                    || $0.pattern.localizedCaseInsensitiveContains(query)
                    || $0.descriptionText.localizedCaseInsensitiveContains(query)
            }
        }
        return rules
    }

    private var rulesCard: some View {
        VStack(spacing: 0) {
            tableHeader
            SettingsDivider()
            if filteredRules.isEmpty {
                HStack {
                    Text("没有符合条件的规则")
                        .font(.system(size: 11))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                    Spacer()
                }
                .padding(.horizontal, 16)
                .frame(height: 56)
            }
            ForEach(Array(filteredRules.enumerated()), id: \.element.id) { index, rule in
                ruleRow(rule, showsDivider: index != filteredRules.count - 1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(TermFlowPalette.panelBackground)
        )
    }

    private var tableHeader: some View {
        HStack(spacing: 10) {
            Text("开启").frame(width: 36, alignment: .leading)
            Text("规则").frame(maxWidth: .infinity, alignment: .leading)
            Text("匹配").frame(width: 66, alignment: .leading)
            Text("优先级").frame(width: 58, alignment: .leading)
            Text("深浅预览").frame(width: 92, alignment: .leading)
            Text("操作").frame(width: 74, alignment: .trailing)
        }
        .font(.system(size: 10, weight: .medium))
        .foregroundStyle(TermFlowPalette.textTertiary)
        .padding(.horizontal, 16)
        .frame(height: 30)
    }

    private func ruleRow(_ rule: HighlightRule, showsDivider: Bool) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Toggle("", isOn: Binding(
                    get: { rule.isEnabled },
                    set: { _ in store.toggle(id: rule.id) }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
                .tint(TermFlowPalette.accent)
                .frame(width: 36, alignment: .leading)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(rule.name)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(TermFlowPalette.textPrimary)
                        if rule.isBuiltIn {
                            Text("预设")
                                .font(.system(size: 9, weight: .medium))
                                .foregroundStyle(TermFlowPalette.textTertiary)
                                .padding(.horizontal, 4)
                                .frame(height: 14)
                                .background(RoundedRectangle(cornerRadius: 3)
                                    .fill(TermFlowPalette.panelSubBackground))
                        } else {
                            Text("自定义")
                                .font(.system(size: 9, weight: .medium))
                                .foregroundStyle(TermFlowPalette.accent)
                                .padding(.horizontal, 4)
                                .frame(height: 14)
                                .background(RoundedRectangle(cornerRadius: 3)
                                    .fill(TermFlowPalette.accent.opacity(0.12)))
                        }
                    }
                    Text(rule.pattern)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(rule.isValid ? TermFlowPalette.textSecondary : TermFlowPalette.statusError)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(rule.pattern)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Text(rule.matchType == .regex ? "正则" : "文本")
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                    .frame(width: 66, alignment: .leading)

                HStack(spacing: 3) {
                    Text("\(rule.priority)")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(TermFlowPalette.textSecondary)
                    Stepper("", onIncrement: { store.movePriority(id: rule.id, delta: -1) },
                            onDecrement: { store.movePriority(id: rule.id, delta: 1) })
                        .labelsHidden()
                        .controlSize(.mini)
                }
                .frame(width: 58, alignment: .leading)

                HStack(spacing: 4) {
                    styleChip(rule.darkStyle, appearance: .dark)
                    styleChip(rule.lightStyle, appearance: .light)
                }
                .frame(width: 92, alignment: .leading)

                HStack(spacing: 2) {
                    TermFlowIconButton(systemImage: "pencil",
                                       help: rule.isBuiltIn ? "编辑（将创建自定义副本）" : "编辑规则") {
                        // 预设规则不允许直接覆盖：编辑时创建独立副本
                        if rule.isBuiltIn {
                            editingRule = rule.duplicated()
                            editingIsNew = true
                        } else {
                            editingRule = rule
                            editingIsNew = false
                        }
                    }
                    TermFlowIconButton(systemImage: "doc.on.doc", help: "复制规则") {
                        store.duplicate(id: rule.id)
                    }
                    TermFlowIconButton(systemImage: "trash", help: "删除规则") {
                        store.remove(id: rule.id)
                    }
                    .disabled(rule.isBuiltIn)
                }
                .frame(width: 74, alignment: .trailing)
            }
            .padding(.horizontal, 16)
            .frame(minHeight: 46)

            if showsDivider { SettingsDivider() }
        }
    }

    /// 深/浅样式各显示一个色块 + 样式标记
    private func styleChip(_ style: HighlightStyle, appearance: TerminalTheme.Appearance) -> some View {
        let background = TerminalTheme.builtin(id: appearance == .light
                                               ? TerminalTheme.termFlowLight.id
                                               : TerminalTheme.termFlowDark.id)
        let fg = style.resolvedForeground(in: background) ?? background.foreground
        let bg = style.resolvedBackground(in: background)
        return Text(style.bold ? "B" : "Ag")
            .font(.system(size: 9, weight: style.bold ? .bold : .medium, design: .monospaced))
            .italic(style.italic)
            .underline(style.underline)
            .foregroundStyle(fg.color)
            .padding(.horizontal, 3)
            .frame(height: 18)
            .background(bg?.color ?? background.background.color)
            .clipShape(RoundedRectangle(cornerRadius: 4))
    }

    private var footer: some View {
        HStack(spacing: 8) {
            Text("内置规则不可直接删除；复制后修改会生成独立的自定义规则。")
                .font(.system(size: 11))
                .foregroundStyle(TermFlowPalette.textTertiary)
            Spacer()
            Button("恢复默认规则库") {
                store.restoreDefaults()
            }
            .buttonStyle(TermFlowPageButtonStyle(kind: .standard))
            .controlSize(.regular)
            .clickableCursor()
            .help("恢复内置规则库（自定义规则会被移除）")
        }
        .padding(.horizontal, 4)
    }

    private func duplicateSelectedCategoryRule() {
        guard let first = filteredRules.first else { return }
        guard let copy = store.duplicate(id: first.id) else { return }
        editingRule = copy
        editingIsNew = false
    }
}

// MARK: - 规则编辑器

private struct HighlightRuleEditor: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var settings = TerminalSettings.shared

    @State private var draft: HighlightRule
    @State private var sampleText = "ERROR 2026-11-15 12:00:01 connect https://api.example.com 10.0.0.12 failed"
    let isNew: Bool
    let onSave: (HighlightRule) -> Void

    init(rule: HighlightRule, isNew: Bool, onSave: @escaping (HighlightRule) -> Void) {
        _draft = State(initialValue: rule)
        self.isNew = isNew
        self.onSave = onSave
    }

    private var theme: TerminalTheme { settings.theme }

    var body: some View {
        VStack(spacing: 0) {
            header
            SettingsDivider()
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    basics
                    matching
                    styles
                    validation
                }
                .padding(20)
            }
            SettingsDivider()
            footer
        }
        .frame(width: 720, height: 760)
        .background(TermFlowPalette.panelBackground)
    }

    private var header: some View {
        HStack {
            Text(isNew ? "新增高亮规则" : "编辑高亮规则")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(TermFlowPalette.textPrimary)
            Spacer()
            if draft.isBuiltIn {
                Text("预设规则：保存后按当前 id 更新副本")
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textTertiary)
            }
        }
        .padding(.horizontal, 20)
        .frame(height: 52)
    }

    private var footer: some View {
        HStack {
            if let message = draft.validationMessage {
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(TermFlowPalette.statusError)
                    .lineLimit(1)
            } else {
                Label("表达式有效", systemImage: "checkmark.circle")
                    .font(.system(size: 11))
                    .foregroundStyle(TermFlowPalette.statusOK)
            }
            Spacer()
            Button("取消") { dismiss() }
                .keyboardShortcut(.cancelAction)
            Button(isNew ? "新增" : "保存") {
                draft.updatedAt = Date()
                onSave(draft)
                dismiss()
            }
            .keyboardShortcut(.defaultAction)
            .disabled(draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                      || draft.validationMessage != nil)
        }
        .padding(.horizontal, 20)
        .frame(height: 56)
    }

    // MARK: 基本信息

    private var basics: some View {
        SettingsGroup("基本信息") {
            SettingsRow("规则名称") {
                TextField("例如：ERROR", text: $draft.name)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 280)
            }
            SettingsRow("描述") {
                TextField("这条规则匹配什么", text: $draft.descriptionText)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 360)
            }
            SettingsRow("分类") {
                SettingsPopup(items: HighlightRuleCategory.allCases.map(\.rawValue),
                              selection: Binding(
                                get: { draft.category.rawValue },
                                set: { draft.category = HighlightRuleCategory(rawValue: $0) ?? .custom }
                              ), width: 140) { raw in
                    HighlightRuleCategory(rawValue: raw)?.title ?? raw
                }
            }
            SettingsRow("启用", showsDivider: false) {
                Toggle("", isOn: $draft.isEnabled)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .tint(TermFlowPalette.accent)
            }
        }
    }

    // MARK: 匹配

    private var matching: some View {
        SettingsGroup("匹配方式") {
            SettingsRow("匹配类型") {
                Picker("", selection: $draft.matchType) {
                    ForEach(HighlightMatchType.allCases, id: \.self) { type in
                        Text(type.title).tag(type)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 220)
            }
            SettingsRow("匹配内容", subtitle: draft.matchType == .text ? "按普通文本精确匹配" : "ICU 正则表达式") {
                TextField(draft.matchType == .text ? "例如：ERROR" : "例如：\\bERROR\\b",
                          text: $draft.pattern)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12, design: .monospaced))
                    .frame(width: 420)
            }
            SettingsRow("匹配范围") {
                Picker("", selection: $draft.targetScope) {
                    ForEach(HighlightTargetScope.allCases, id: \.self) { scope in
                        Text(scope.title).tag(scope)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 220)
            }
            SettingsRow("选项") {
                HStack(spacing: 18) {
                    Toggle("区分大小写", isOn: $draft.caseSensitive)
                        .toggleStyle(.checkbox)
                    Toggle("全词匹配", isOn: $draft.wholeWord)
                        .toggleStyle(.checkbox)
                    Spacer()
                }
            }
            SettingsRow("优先级", subtitle: "数值越小越优先占位", showsDivider: false) {
                HStack(spacing: 6) {
                    TextField("", value: $draft.priority, format: .number)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 72)
                    Text("1 – 999")
                        .font(.system(size: 10))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                }
            }
        }
    }

    // MARK: 样式

    private var styles: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("深浅主题样式")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(TermFlowPalette.textSecondary)
                .padding(.leading, 2)
            HStack(alignment: .top, spacing: 12) {
                HighlightStyleEditor(title: "深色终端", style: $draft.darkStyle,
                                     theme: TerminalTheme.builtin(id: TerminalTheme.termFlowDark.id))
                HighlightStyleEditor(title: "浅色终端", style: $draft.lightStyle,
                                     theme: TerminalTheme.builtin(id: TerminalTheme.termFlowLight.id))
            }
        }
    }

    // MARK: 校验与示例

    private var validation: some View {
        SettingsGroup("校验与匹配示例") {
            SettingsRow("示例文本") {
                TextField("输入一段终端输出", text: $sampleText)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12, design: .monospaced))
                    .frame(width: 420)
            }
            SettingsRow("匹配结果", showsDivider: false) {
                if draft.validationMessage != nil {
                    Text("—")
                        .font(.system(size: 11))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                } else if let regex = draft.compiledRegex {
                    let ns = sampleText as NSString
                    let count = regex.numberOfMatches(in: sampleText,
                                                      range: NSRange(location: 0, length: ns.length))
                    Text(count > 0 ? "匹配 \(count) 处" : "未匹配")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(count > 0 ? TermFlowPalette.statusOK : TermFlowPalette.textTertiary)
                }
            }
        }
    }
}

// MARK: - 单个外观的样式编辑

private struct HighlightStyleEditor: View {
    let title: String
    @Binding var style: HighlightStyle
    let theme: TerminalTheme

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(TermFlowPalette.textSecondary)

            HStack(spacing: 8) {
                ColorPicker("", selection: colorBinding(\.foreground, isBackground: false), supportsOpacity: false)
                    .labelsHidden()
                Text(style.foreground ?? "跟随终端前景")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                    .lineLimit(1)
                Spacer()
                Button("清除") { style.foreground = nil }
                    .buttonStyle(.plain)
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                    .disabled(style.foreground == nil)
            }

            HStack(spacing: 8) {
                ColorPicker("", selection: colorBinding(\.background, isBackground: true), supportsOpacity: false)
                    .labelsHidden()
                Text(style.background ?? "无背景色")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                    .lineLimit(1)
                Spacer()
                Button("清除") { style.background = nil }
                    .buttonStyle(.plain)
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                    .disabled(style.background == nil)
            }

            HStack(spacing: 14) {
                Toggle("粗体", isOn: $style.bold).toggleStyle(.checkbox)
                Toggle("斜体", isOn: $style.italic).toggleStyle(.checkbox)
                Toggle("下划线", isOn: $style.underline).toggleStyle(.checkbox)
            }
            .font(.system(size: 11))

            preview
            contrastHint
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(TermFlowPalette.panelBackground)
        )
    }

    private var preview: some View {
        let fg = style.resolvedForeground(in: theme) ?? theme.foreground
        let bg = style.resolvedBackground(in: theme)
        return Text("Aa 错误 ERROR 10.0.0.1")
            .font(.system(size: 11, weight: style.bold ? .bold : .regular, design: .monospaced))
            .italic(style.italic)
            .underline(style.underline)
            .foregroundStyle(fg.color)
            .padding(.horizontal, 5)
            .padding(.vertical, 3)
            .background(bg?.color ?? theme.background.color)
            .clipShape(RoundedRectangle(cornerRadius: 5))
    }

    /// 规则样式的对比度提示（只警告，不修改用户选择）
    @ViewBuilder
    private var contrastHint: some View {
        let foreground = style.resolvedForeground(in: theme) ?? theme.foreground
        let background = style.resolvedBackground(in: theme) ?? theme.background
        let ratio = TerminalTheme.RGB.contrast(foreground, background)
        if ratio < 4.5 {
            HStack(spacing: 5) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 9))
                Text(String(format: "文字/背景 %.1f:1，建议 ≥ 4.5:1", ratio))
                    .font(.system(size: 10))
                Spacer()
            }
            .foregroundStyle(TermFlowPalette.statusWarn)
        }
    }

    private func colorBinding(_ keyPath: WritableKeyPath<HighlightStyle, String?>,
                              isBackground: Bool) -> Binding<Color> {
        let fallback: TerminalTheme.RGB = isBackground ? theme.background : theme.foreground
        let current = HighlightStyle.resolve(style[keyPath: keyPath], in: theme) ?? fallback
        return Binding(
            get: { current.color },
            set: { style[keyPath: keyPath] = TerminalTheme.RGB(nsColor: NSColor($0)).hex }
        )
    }
}
