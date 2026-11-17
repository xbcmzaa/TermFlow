import SwiftUI
import AppKit

// MARK: - 命令中心 · 快捷命令区（B4）
//
// 产品定位：**主动查找、管理、使用命令**的地方。
//
// 与「命令补全」的关系：**共享命令体系，不共享交互**。
//   - 这里是**目录 + 管理**：搜索、筛选、收藏、查看详情、编辑、启停、插入终端；
//   - 命令补全是**输入时的实时辅助**：候选匹配、键盘接受、终端内行为。
// 这里的搜索结果**不会**变成终端补全候选（补全仍走既有引擎）。
//
// 数据来源：统一查询服务的**目录视图**（四类来源，不做会话上下文过滤）——
// 与快捷命令面板共用同一套 Adapter、同一套字段映射、同一套收藏 / 最近使用状态。

struct QuickCommandCenterPane: View {
    @ObservedObject var model: CommandCenterCatalogModel
    @ObservedObject private var snippetStore = SnippetStore.shared

    /// 当前会话的命令上下文（nil = 没有活动会话）
    var context: CommandCenterContext?
    /// 填入目标（nil = 没有可输入的终端）
    var fillTarget: CommandCenterFillTarget?

    @State private var editing: Snippet?
    @State private var parameterPreset: PresetCommand?
    @State private var pendingDelete: Snippet?
    @State private var copiedCommandID: String?

    private var selected: UnifiedCommand? {
        guard let id = model.selectionID else { return nil }
        return model.commands.first { $0.id == id }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            filterBar
            Rectangle().fill(TermFlowPalette.divider).frame(height: 1)
            HStack(spacing: 0) {
                listColumn
                Rectangle().fill(TermFlowPalette.divider).frame(width: 1)
                detailColumn
            }
        }
        .background(TermFlowPalette.windowBackground)
        .sheet(item: $editing) { snippet in
            CommandEditorView(store: snippetStore, snippet: snippet)
        }
        .sheet(item: $parameterPreset) { preset in
            CommandParameterSheet(preset: preset) { command in
                _ = insertText(command)
            }
        }
        .alert("删除命令", isPresented: Binding(
            get: { pendingDelete != nil },
            set: { if !$0 { pendingDelete = nil } })) {
            Button("删除", role: .destructive) {
                if let pendingDelete {
                    snippetStore.delete(id: pendingDelete.id)
                }
                pendingDelete = nil
            }
            Button("取消", role: .cancel) { pendingDelete = nil }
        } message: {
            Text(pendingDelete.map { "确定删除「\($0.name)」？该操作不可撤销。" } ?? "")
        }
    }

    // MARK: 头部

    private var header: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("快捷命令")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(TermFlowPalette.textPrimary)
                Text("主动查找、管理和使用命令 · 与命令补全共享同一套命令体系")
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textSecondary)
            }
            Spacer()
            Button {
                editing = Snippet()
            } label: {
                Label("新建命令", systemImage: "plus")
            }
            .buttonStyle(TermFlowPageButtonStyle(kind: .primary))
            .tint(TermFlowPalette.accent)
            .controlSize(.regular)
            .clickableCursor()
            .help("创建一条自己的快捷命令")
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 13)
    }

    // MARK: 来源筛选

    private var filterBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(CommandCenterSourceFilter.allCases) { filter in
                    filterChip(filter)
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 8)
        }
        .background(TermFlowPalette.panelSubBackground)
    }

    private func filterChip(_ filter: CommandCenterSourceFilter) -> some View {
        let selected = model.sourceFilter == filter
        return Button {
            model.sourceFilter = filter
        } label: {
            HStack(spacing: 5) {
                Image(systemName: filter.icon)
                    .font(.system(size: 10, weight: .medium))
                Text(filter.rawValue)
                    .font(.system(size: 11, weight: selected ? .semibold : .regular))
                Text("\(count(for: filter))")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(selected ? TermFlowPalette.accent : TermFlowPalette.textTertiary)
            }
            .foregroundStyle(selected ? TermFlowPalette.accent : TermFlowPalette.textSecondary)
            .padding(.horizontal, 9)
            .frame(height: 26)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(selected ? TermFlowPalette.accent.opacity(0.14) : TermFlowPalette.panelBackground)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(selected ? TermFlowPalette.accent.opacity(0.45) : TermFlowPalette.divider)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .clickableCursor()
        .help(filterHelp(filter))
    }

    private func filterHelp(_ filter: CommandCenterSourceFilter) -> String {
        switch filter {
        case .all: return "全部四类来源"
        case .mine: return "我创建的命令"
        case .favorites: return "已收藏的命令"
        case .recent: return "最近使用过的命令"
        case .presets: return "TermFlow 内置的系统命令"
        case .shell: return "Shell 命令知识库"
        case .network: return "Cisco / Huawei / H3C / Ruijie 网络设备命令知识库"
        }
    }

    private func count(for filter: CommandCenterSourceFilter) -> Int {
        model.filterCount(for: filter)
    }

    // MARK: 列表

    private var listColumn: some View {
        VStack(spacing: 0) {
            TermFlowSearchField("搜索命令、描述、参数…", text: $model.keyword)
                .padding(.horizontal, 12)
                .padding(.top, 10)
                .padding(.bottom, 8)

            if model.commands.isEmpty {
                emptyState
            } else {
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(model.commands, id: \.id) { command in
                            row(command)
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.bottom, 10)
                }
            }
        }
        .frame(width: 336)
        .background(TermFlowPalette.panelBackground)
    }

    private var emptyState: some View {
        VStack(spacing: 7) {
            Spacer()
            Image(systemName: model.keyword.isEmpty ? "terminal" : "magnifyingglass")
                .font(.system(size: 22, weight: .light))
                .foregroundStyle(TermFlowPalette.textTertiary)
            Text(model.keyword.isEmpty ? "这里还没有命令" : "没有匹配的命令")
                .font(.system(size: 11))
                .foregroundStyle(TermFlowPalette.textSecondary)
            Text(model.keyword.isEmpty
                 ? "切换上方的来源筛选，或点右上「新建命令」"
                 : "换个关键词，或切换来源筛选再试")
                .font(.system(size: 10))
                .foregroundStyle(TermFlowPalette.textTertiary)
                .multilineTextAlignment(.center)
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }

    private func row(_ command: UnifiedCommand) -> some View {
        let isSelected = model.selectionID == command.id
        let disabled = command.source == .systemPreset && !model.isPresetEnabled(command)
        return Button {
            model.selectionID = command.id
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    Text(command.title)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(TermFlowPalette.textPrimary)
                        .lineLimit(1)
                    if model.isFavorite(command) {
                        Image(systemName: "star.fill")
                            .font(.system(size: 9))
                            .foregroundStyle(TermFlowPalette.statusWarn)
                    }
                    Spacer(minLength: 0)
                    if let rank = model.recentRank(command) {
                        Text("最近 #\(rank + 1)")
                            .font(.system(size: 9))
                            .foregroundStyle(TermFlowPalette.textTertiary)
                    }
                }
                HStack(spacing: 4) {
                    sourceBadge(command)
                    riskBadge(command)
                    if disabled {
                        Text("已停用")
                            .font(.system(size: 9, weight: .medium))
                            .foregroundStyle(TermFlowPalette.textTertiary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(TermFlowPalette.panelSubBackground))
                    }
                    if model.canInsert(command, context: context) {
                        Text("当前会话可用")
                            .font(.system(size: 9, weight: .medium))
                            .foregroundStyle(TermFlowPalette.statusOK)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(TermFlowPalette.statusOK.opacity(0.12)))
                    }
                    Spacer(minLength: 0)
                }
                Text(command.command)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(TermFlowPalette.accent)
                    .lineLimit(1)
                if let summary = command.summary, !summary.isEmpty {
                    Text(summary)
                        .font(.system(size: 10))
                        .foregroundStyle(TermFlowPalette.textSecondary)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(isSelected ? TermFlowPalette.accent.opacity(0.12) : Color.clear)
            )
            .contentShape(Rectangle())
            .opacity(disabled ? 0.55 : 1)
        }
        .buttonStyle(.plain)
        .clickableCursor()
        .contextMenu { contextMenu(for: command) }
    }

    private func contextMenu(for command: UnifiedCommand) -> some View {
        Group {
            Button("复制命令") { copy(command) }
            if model.canInsert(command, context: context) {
                Button("插入当前终端") { insert(command) }
            }
            if command.source == .userSnippet {
                Button("编辑…") { editing = snippet(for: command) }
                Divider()
                Button("删除", role: .destructive) { pendingDelete = snippet(for: command) }
            }
            if command.source == .systemPreset {
                Button("复制为自定义命令") { copyAsCustom(command) }
                Divider()
                Button(model.isPresetEnabled(command) ? "停用" : "启用") {
                    model.setPresetEnabled(command, !model.isPresetEnabled(command))
                }
            }
            Divider()
            Button(model.isFavorite(command) ? "取消收藏" : "收藏") {
                model.toggleFavorite(command)
            }
        }
    }

    // MARK: 徽标

    private func sourceBadge(_ command: UnifiedCommand) -> some View {
        Text(sourceLabel(command))
            .font(.system(size: 9, weight: .medium))
            .foregroundStyle(TermFlowPalette.accent)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(Capsule().fill(TermFlowPalette.accent.opacity(0.12)))
    }

    private func sourceLabel(_ command: UnifiedCommand) -> String {
        switch command.source {
        case .userSnippet: return "自定义"
        case .systemPreset: return "系统预置"
        case .shellKnowledge: return "Shell 知识库"
        case .vendorKnowledge:
            if let vendor = command.vendorScope?.declaredVendors.min(by: { $0.rawValue < $1.rawValue }) {
                return "\(vendor.label) 知识库"
            }
            return "设备知识库"
        }
    }

    /// 风险徽标：读**展示字段** `rawRisk`（来源是否真的标注过），
    /// 不读 `safety.risk`（那是执行侧的保守兜底值）
    @ViewBuilder
    private func riskBadge(_ command: UnifiedCommand) -> some View {
        if let risk = command.rawRisk {
            Text(risk.label)
                .font(.system(size: 9, weight: .medium))
                .foregroundStyle(riskColor(risk))
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background(Capsule().fill(riskColor(risk).opacity(0.12)))
        }
    }

    private func riskColor(_ risk: CommandRisk) -> Color {
        switch risk {
        case .readOnly: return TermFlowPalette.statusOK
        case .low: return TermFlowPalette.accent
        case .medium: return TermFlowPalette.statusWarn
        case .high: return TermFlowPalette.statusError
        }
    }

    // MARK: 详情区

    @ViewBuilder
    private var detailColumn: some View {
        if let command = selected {
            VStack(spacing: 0) {
                actionBar(command)
                Rectangle().fill(TermFlowPalette.divider).frame(height: 1)
                ScrollView {
                    CommandKnowledgeDetailView(command: command,
                                               vendor: command.vendorScope?.declaredVendors.min(by: { $0.rawValue < $1.rawValue }))
                        .padding(14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        } else {
            VStack(spacing: 8) {
                Spacer()
                Image(systemName: "sidebar.right")
                    .font(.system(size: 24, weight: .light))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                Text("选择左侧的一条命令查看详情")
                    .font(.system(size: 11))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                Text("详情包含命令说明、参数、适用环境、来源与风险")
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                Spacer()
            }
            .frame(maxWidth: .infinity)
        }
    }

    private func actionBar(_ command: UnifiedCommand) -> some View {
        // 窄窗口下（900pt）详情列只剩 ~350pt，六个平铺按钮会把标签挤成两行；
        // 用 ViewThatFits 收纳次要操作为「更多」菜单，主操作始终完整可见。
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                primaryActions(command)
                Spacer(minLength: 8)
                secondaryActions(command)
            }
            HStack(spacing: 8) {
                primaryActions(command)
                Spacer(minLength: 8)
                secondaryMenu(command)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(TermFlowPalette.panelSubBackground)
    }

    /// 主操作：复制 / 插入终端 / 执行
    @ViewBuilder
    private func primaryActions(_ command: UnifiedCommand) -> some View {
        Button {
            copy(command)
        } label: {
            Label("复制", systemImage: "doc.on.doc")
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        }
        .buttonStyle(TermFlowPageButtonStyle(kind: .standard))
        .controlSize(.small)
        .clickableCursor()
        .help("复制命令文本到剪贴板")

        Button {
            insert(command)
        } label: {
            Label("插入终端", systemImage: "text.cursor")
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        }
        .buttonStyle(TermFlowPageButtonStyle(kind: .standard))
        .controlSize(.small)
        .clickableCursor()
        .disabled(!model.canInsert(command, context: context))
        .help(insertHelp(command))

        if model.canExecuteDirectly(command, context: context) {
            Button {
                executeDirectly(command)
            } label: {
                Label("执行", systemImage: "play.fill")
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .buttonStyle(TermFlowPageButtonStyle(kind: .primary))
            .tint(TermFlowPalette.accent)
            .controlSize(.small)
            .clickableCursor()
            .help("直接执行（高风险命令仍会弹出确认）")
        }
    }

    /// 次要操作：启停 / 编辑 / 收藏（宽窗口时平铺）
    @ViewBuilder
    private func secondaryActions(_ command: UnifiedCommand) -> some View {
        if command.source == .systemPreset {
            Button {
                model.setPresetEnabled(command, !model.isPresetEnabled(command))
            } label: {
                Label(model.isPresetEnabled(command) ? "停用" : "启用",
                      systemImage: model.isPresetEnabled(command) ? "pause.circle" : "play.circle")
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .buttonStyle(TermFlowPageButtonStyle(kind: .standard))
            .controlSize(.small)
            .clickableCursor()
            .help("停用后不在快捷命令栏与面板中展示")
        }

        if command.source == .userSnippet {
            Button {
                editing = snippet(for: command)
            } label: {
                Label("编辑", systemImage: "pencil")
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .buttonStyle(TermFlowPageButtonStyle(kind: .standard))
            .controlSize(.small)
            .clickableCursor()
        }

        Button {
            model.toggleFavorite(command)
        } label: {
            Label(model.isFavorite(command) ? "已收藏" : "收藏",
                  systemImage: model.isFavorite(command) ? "star.fill" : "star")
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        }
        .buttonStyle(TermFlowPageButtonStyle(kind: .standard))
        .controlSize(.small)
        .clickableCursor()
    }

    /// 次要操作的收纳菜单（窄窗口时使用）
    private func secondaryMenu(_ command: UnifiedCommand) -> some View {
        Menu {
            if command.source == .systemPreset {
                Button {
                    model.setPresetEnabled(command, !model.isPresetEnabled(command))
                } label: {
                    Label(model.isPresetEnabled(command) ? "停用" : "启用",
                          systemImage: model.isPresetEnabled(command) ? "pause.circle" : "play.circle")
                }
            }
            if command.source == .userSnippet {
                Button {
                    editing = snippet(for: command)
                } label: {
                    Label("编辑", systemImage: "pencil")
                }
            }
            Button {
                model.toggleFavorite(command)
            } label: {
                Label(model.isFavorite(command) ? "取消收藏" : "收藏",
                      systemImage: model.isFavorite(command) ? "star.slash" : "star")
            }
        } label: {
            Label("更多", systemImage: "ellipsis.circle")
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        }
        .menuStyle(.borderlessButton)
        .controlSize(.small)
        .fixedSize()
        .help("更多操作")
    }

    private func insertHelp(_ command: UnifiedCommand) -> String {
        guard fillTarget != nil else { return "当前没有可输入的终端会话" }
        guard model.canInsert(command, context: context) else {
            return "该命令不适用于当前会话（协议 / 环境 / 厂商不匹配）"
        }
        return "把命令填入当前终端输入行（不自动回车）"
    }

    // MARK: 动作

    private func snippet(for command: UnifiedCommand) -> Snippet? {
        let id = CommandID.localID(of: command.id)
        guard let uuid = UUID(uuidString: id) else { return nil }
        return snippetStore.snippets.first { $0.id == uuid }
    }

    private func copy(_ command: UnifiedCommand) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(command.command, forType: .string)
        copiedCommandID = command.id
    }

    private func copyAsCustom(_ command: UnifiedCommand) {
        guard let preset = model.preset(for: command) else { return }
        _ = snippetStore.upsert(preset.makeCustomSnippet())
    }

    /// 插入当前终端（只发字节，不追加换行 —— 回车才执行）
    private func insert(_ command: UnifiedCommand) {
        // 带参数的预置命令先走参数面板（占位符必须替换完，不允许半成品）
        if let preset = model.preset(for: command), preset.requiresParameters {
            parameterPreset = preset
            return
        }
        _ = insertText(command.command)
    }

    @discardableResult
    private func insertText(_ text: String) -> Bool {
        guard let fillTarget else { return false }
        guard CommandSanitizer.isSafeToSend(text) else { return false }
        fillTarget.send(text)
        if let selected { model.recordUse(selected) }
        return true
    }

    /// 直接执行（**必须过执行门控**；高风险弹确认；用户取消则远端零字节）
    private func executeDirectly(_ command: UnifiedCommand) {
        guard let fillTarget else { return }
        let text = command.command
        guard CommandSanitizer.isSafeToSend(text) else { return }
        // 风险取 `safety.risk`（执行侧的保守值：未标注 → 只读，非法标注 → 高风险），
        // **不是**展示用的 `rawRisk`（那个为 nil 时会让非法标注绕过确认）
        CommandExecutionGate.perform(risk: command.safety.risk, command: text) { content in
            fillTarget.send(content + "\n")
        }
        model.recordUse(command)
    }
}
