import SwiftUI
import AppKit

// MARK: - 设置 › AI 助手 › 技能管理
//
// 参考产品截图：搜索 + 导入/新建 + 全部/已启用/已停用筛选 + 计数 + 空状态。
// 技能保存在本机，仅启用的技能会注入 AI 系统提示词；不授予任何执行权限。

struct AISkillsSettingsPane: View {
    @ObservedObject private var store = AISkillStore.shared

    @State private var search = ""
    @State private var tab: AISkillFilterTab = .all
    @State private var showNewSkill = false
    @State private var importError: String?

    @State private var newName = ""
    @State private var newSummary = ""
    @State private var newContent = ""
    @State private var newCommand = ""
    @State private var newTriggers = ""
    @State private var newSkillTab: NewSkillTab = .info

    private var visibleSkills: [AISkill] {
        store.filtered(search: search, tab: tab)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {                TermFlowSearchField("搜索名称、描述或调用词…", text: $search, height: 32)

                TermFlowSecondaryButton("导入技能",
                                        systemImage: "square.and.arrow.down") {
                    importSkill()
                }

                TermFlowPrimaryButton("新建技能", systemImage: "plus") {
                    resetDraft()
                    showNewSkill = true
                }
            }

            HStack(spacing: 8) {
                skillTabs
                Spacer()
                Text("\(store.skills.count) 个技能 · \(store.enabledCount) 个已启用")
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textTertiary)
            }

            if visibleSkills.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 24, weight: .light))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                    Text(search.isEmpty ? "还没有技能，创建或导入一个开始使用。" : "没有匹配的技能")
                        .font(.system(size: 12))
                        .foregroundStyle(TermFlowPalette.textSecondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 46)
                .background(
                    RoundedRectangle(cornerRadius: 12)
                        .fill(TermFlowPalette.panelBackground)
                        .overlay(
                            RoundedRectangle(cornerRadius: 12)
                                .strokeBorder(TermFlowPalette.divider)
                        )
                )
            } else {
                VStack(spacing: 0) {
                    ForEach(visibleSkills) { skill in
                        skillRow(skill)
                        if skill.id != visibleSkills.last?.id {
                            SettingsDivider()
                        }
                    }
                }
                .background(
                    RoundedRectangle(cornerRadius: 12)
                        .fill(TermFlowPalette.panelBackground)
                )
            }

            if let importError {
                Text(importError)
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.statusError)
            }

            Text("支持导入 SKILL.md 或已导出的 .md 文件，确认内容并保存后加入技能列表。技能保存在本地，仅启用的技能可供 AI 调用。")
                .font(.system(size: 10))
                .foregroundStyle(TermFlowPalette.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .sheet(isPresented: $showNewSkill) {
            newSkillSheet
        }
#if DEBUG
        // 截图核对通道：TERMFLOW_VERIFY_NEW_SKILL=1 时自动展开新建面板
        .onAppear {
            if ProcessInfo.processInfo.environment["TERMFLOW_VERIFY_NEW_SKILL"] == "1" {
                resetDraft()
                showNewSkill = true
                if ProcessInfo.processInfo.environment["TERMFLOW_VERIFY_NEW_SKILL_TAB"] == "preview" {
                    newSkillTab = .preview
                    print("NEW_SKILL_TAB preview")
                }
            }
        }
#endif
    }

    private var skillTabs: some View {
        HStack(spacing: 0) {
            ForEach(AISkillFilterTab.allCases) { item in
                Button {
                    tab = item
                } label: {
                    Text(item.rawValue)
                        .font(.system(size: 11, weight: tab == item ? .semibold : .regular))
                        .foregroundStyle(tab == item
                                         ? TermFlowPalette.textPrimary
                                         : TermFlowPalette.textSecondary)
                        .padding(.horizontal, 14)
                        .frame(height: 28)
                        .background(
                            RoundedRectangle(cornerRadius: 7)
                                .fill(tab == item
                                      ? TermFlowPalette.segmentSelected
                                      : Color.clear)
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .clickableCursor()
            }
        }
        .padding(3)
        .background(
            RoundedRectangle(cornerRadius: 9)
                .fill(TermFlowPalette.segmentTrack)
        )
        .fixedSize()
    }

    private func skillRow(_ skill: AISkill) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "sparkles.rectangle.stack")
                .font(.system(size: 15))
                .foregroundStyle(skill.enabled
                                 ? TermFlowPalette.accent
                                 : TermFlowPalette.textTertiary)
                .frame(width: 22)
                .padding(.top, 1)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(skill.name)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(TermFlowPalette.textPrimary)
                    Text(skill.source)
                        .font(.system(size: 8.5))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(TermFlowPalette.segmentTrack))
                }
                if !skill.summary.isEmpty {
                    Text(skill.summary)
                        .font(.system(size: 10.5))
                        .foregroundStyle(TermFlowPalette.textSecondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Text("\(skill.content.count) 字符 · 创建于 \(skill.createdAt.formatted(date: .numeric, time: .omitted))")
                    .font(.system(size: 9))
                    .foregroundStyle(TermFlowPalette.textTertiary)
            }

            Spacer(minLength: 8)

            Toggle("", isOn: Binding(
                get: { skill.enabled },
                set: { store.setEnabled($0, id: skill.id) }
            ))
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.mini)
            .help(skill.enabled ? "已启用：会注入 AI 提示词" : "已停用")

            TermFlowIconButton(systemImage: "trash",
                               size: .compact,
                               role: .destructive,
                               help: "删除技能") {
                store.remove(id: skill.id)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    // MARK: 导入 / 新建

    private func importSkill() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.plainText]
        panel.message = "选择 SKILL.md 或导出的 .md 文件"
        panel.prompt = "导入"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let text = try String(contentsOf: url, encoding: .utf8)
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                importError = "文件内容为空，未导入"
                return
            }
            store.add(store.makeSkill(fromMarkdown: text, fileName: url.lastPathComponent))
            importError = nil
        } catch {
            importError = "读取失败：\(error.localizedDescription)"
        }
    }

    private func resetDraft() {
        newName = ""
        newSummary = ""
        newContent = ""
        newCommand = ""
        newTriggers = ""
        newSkillTab = .info
#if DEBUG
        // 截图核对通道：TERMFLOW_VERIFY_NEW_SKILL_TAB=preview 直接打开预览页签
        if ProcessInfo.processInfo.environment["TERMFLOW_VERIFY_NEW_SKILL_TAB"] == "preview" {
            newSkillTab = .preview
        }
#endif
    }

    // MARK: 新建技能（设计稿：技能信息 / SKILL.md 预览 双页签 + 浅薄荷输入框）

    private enum NewSkillTab: String, CaseIterable, Identifiable {
        case info = "技能信息"
        case preview = "SKILL.md 预览"

        var id: String { rawValue }
        var icon: String? { self == .preview ? "doc.text" : nil }
    }

    /// 输入框外观：与 App 其他表单一致（白底 + 细分隔线描边）
    private var sheetFieldBackground: some View {
        RoundedRectangle(cornerRadius: 8)
            .fill(TermFlowPalette.cardBackground)
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(TermFlowPalette.divider)
            )
    }

    private var triggersList: [String] {
        newTriggers
            .split(whereSeparator: { $0 == "," || $0 == "，" || $0 == "、" || $0 == "\n" })
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    /// SKILL.md 预览：frontmatter + 技能指令正文
    private var skillMarkdown: String {
        let triggers = triggersList.map { "\"\($0)\"" }.joined(separator: ", ")
        return """
        ---
        name: "\(newName.trimmingCharacters(in: .whitespaces))"
        description: "\(newSummary.trimmingCharacters(in: .whitespaces))"
        command: "\(newCommand.trimmingCharacters(in: .whitespaces))"
        triggers: [\(triggers)]
        ---

        \(newContent)
        """
    }

    private var canSaveSkill: Bool {
        !newName.trimmingCharacters(in: .whitespaces).isEmpty
            && !newContent.trimmingCharacters(in: .whitespaces).isEmpty
    }

    private var newSkillSheet: some View {
        VStack(spacing: 0) {
            HStack {
                Text("新建技能")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(TermFlowPalette.textPrimary)
                Spacer()
                TermFlowIconButton(systemImage: "xmark", size: .regular, help: "关闭") {
                    showNewSkill = false
                }
            }
            .padding(.horizontal, 20)
            .frame(height: 54)

            sheetDivider
            tabBar
            sheetDivider

            Group {
                if newSkillTab == .info {
                    infoForm
                } else {
                    markdownPreview
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            sheetDivider

            HStack(spacing: 10) {
                Text("保存到本地技能目录")
                    .font(.system(size: 11))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                Spacer()
                TermFlowSecondaryButton("关闭") { showNewSkill = false }
                    .keyboardShortcut(.cancelAction)
                TermFlowPrimaryButton("保存") { saveNewSkill() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canSaveSkill)
                    .opacity(canSaveSkill ? 1 : 0.45)
            }
            .padding(.horizontal, 20)
            .frame(height: 56)
        }
        .frame(width: 660, height: 620)
        .background(TermFlowPalette.panelBackground)
    }

    private var sheetDivider: some View {
        Rectangle()
            .fill(TermFlowPalette.divider)
            .frame(height: 1)
    }

    private var tabBar: some View {
        HStack(spacing: 22) {
            ForEach(NewSkillTab.allCases) { item in
                Button {
                    newSkillTab = item
                } label: {
                    HStack(spacing: 6) {
                        if let icon = item.icon {
                            Image(systemName: icon)
                                .font(.system(size: 12, weight: .medium))
                        }
                        Text(item.rawValue)
                            .font(.system(size: 12.5,
                                          weight: newSkillTab == item ? .semibold : .regular))
                    }
                    .foregroundStyle(newSkillTab == item
                                     ? TermFlowPalette.textPrimary
                                     : TermFlowPalette.textSecondary)
                    .frame(height: 42, alignment: .bottom)
                    .padding(.bottom, 11)
                    // 下划线宽度随文字（不随可用宽度拉伸）
                    .overlay(alignment: .bottom) {
                        Rectangle()
                            .fill(newSkillTab == item ? TermFlowPalette.accent : Color.clear)
                            .frame(height: 2)
                    }
                    .fixedSize(horizontal: true, vertical: false)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .clickableCursor()
            }
            Spacer()
        }
        .padding(.horizontal, 20)
        .frame(height: 44)
    }

    private var infoForm: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack(alignment: .top, spacing: 16) {
                    VStack(alignment: .leading, spacing: 7) {
                        fieldLabel("技能名称")
                        sheetTextField("例如：服务器巡检", text: $newName)
                    }
                    VStack(alignment: .leading, spacing: 7) {
                        fieldLabel("调用命令")
                        sheetTextField("/my-skill", text: $newCommand)
                    }
                }
                VStack(alignment: .leading, spacing: 7) {
                    fieldLabel("描述")
                    sheetTextArea("一句话说明这个技能解决什么问题", text: $newSummary, height: 78)
                }
                VStack(alignment: .leading, spacing: 7) {
                    fieldLabel("触发词")
                    sheetTextField("用逗号分隔，例如：巡检，健康检查", text: $newTriggers)
                }
                VStack(alignment: .leading, spacing: 7) {
                    fieldLabel("技能指令")
                    sheetTextArea("描述 AI 应遵循的步骤、检查项和输出格式…", text: $newContent, height: 168)
                }
            }
            .padding(20)
        }
    }

    private var markdownPreview: some View {
        ScrollView {
            Text(skillMarkdown)
                .font(.system(size: 11.5, design: .monospaced))
                .foregroundStyle(TermFlowPalette.textSecondary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, minHeight: 250, alignment: .topLeading)
                .padding(12)
                .background(
                    RoundedRectangle(cornerRadius: 10)
                        .fill(TermFlowPalette.cardBackground)
                        .overlay(
                            RoundedRectangle(cornerRadius: 10)
                                .strokeBorder(TermFlowPalette.divider)
                        )
                )
                .padding(20)
        }
    }

    private func fieldLabel(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11.5))
            .foregroundStyle(TermFlowPalette.textSecondary)
    }

    private func sheetTextField(_ placeholder: String, text: Binding<String>) -> some View {
        TextField(placeholder, text: text)
            .textFieldStyle(.plain)
            .font(.system(size: 12))
            .foregroundStyle(TermFlowPalette.textPrimary)
            .padding(.horizontal, 10)
            .frame(height: 34)
            .background(sheetFieldBackground)
    }

    private func sheetTextArea(_ placeholder: String,
                               text: Binding<String>,
                               height: CGFloat) -> some View {
        ZStack(alignment: .topLeading) {
            if text.wrappedValue.isEmpty {
                Text(placeholder)
                    .font(.system(size: 12))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .allowsHitTesting(false)
            }
            TextEditor(text: text)
                .font(.system(size: 12))
                .foregroundStyle(TermFlowPalette.textPrimary)
                .scrollContentBackground(.hidden)
                .padding(.horizontal, 5)
                .padding(.vertical, 4)
        }
        .frame(height: height)
        .background(sheetFieldBackground)
    }

    private func saveNewSkill() {
        store.add(AISkill(name: newName.trimmingCharacters(in: .whitespaces),
                          summary: newSummary.trimmingCharacters(in: .whitespaces),
                          content: newContent,
                          command: newCommand.trimmingCharacters(in: .whitespaces),
                          triggers: triggersList))
        showNewSkill = false
    }
}
