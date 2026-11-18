import SwiftUI
import AppKit

// MARK: - 设置 › 终端与命令 › 快捷命令
//
// 职责：**管理**快捷命令内容（查看 / 搜索 / 新建 / 编辑 / 删除 / 分类 / 参数 / 描述 / 收藏 / 启停）。
// 数据层完全复用统一命令体系：
//   - CommandCenterCatalogModel（目录查询 + 收藏 / 最近 + 预置启停，与终端面板同一份状态）；
//   - SnippetStore.shared / SQLite（不新建数据层、不改数据模型）；
//   - CommandEditorView / CommandParameterSheet / CommandKnowledgeDetailView（原样复用）。
//
// 本页**不提供**「插入终端 / 执行」——那是终端工作区的使用能力（CommandQuickBar），
// 设置只负责管理方式，终端负责完成工作。共享知识体系不代表两个功能合并。

struct QuickCommandsSettingsPane: View {
    @StateObject private var model = CommandCenterCatalogModel(snippetStore: .shared)
    @ObservedObject private var snippetStore = SnippetStore.shared

    @State private var editing: Snippet?
    @State private var pendingDelete: Snippet?
    @State private var copiedCommandID: String?
    @State private var expandedID: String?

    private var selected: UnifiedCommand? {
        guard let id = expandedID else { return nil }
        return model.commands.first { $0.id == id }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("保存和管理常用命令，在终端中快速使用。这里管理命令内容；终端工作区里的快捷命令栏负责实际使用。")
                .font(.system(size: 12))
                .foregroundStyle(TermFlowPalette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 10) {
                TermFlowSearchField("搜索名称、描述、命令内容、分类或标签…",
                                    text: $model.keyword, height: 30)
                TermFlowPrimaryButton("新建命令", systemImage: "plus") {
                    editing = Snippet()
                }
            }

            filterBar

            if model.commands.isEmpty {
                emptyState
            } else {
                SettingsGroup("命令 · \(model.commands.count) 条") {
                    ForEach(Array(model.commands.enumerated()), id: \.element.id) { index, command in
                        commandRow(command)
                        if index != model.commands.count - 1 {
                            SettingsDivider()
                        }
                    }
                }
            }

            if let command = selected {
                SettingsGroup("详情 · \(command.title)") {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack(spacing: 8) {
                            TermFlowSecondaryButton("复制命令", systemImage: "doc.on.doc") {
                                copy(command)
                            }
                            if command.source == .userSnippet {
                                TermFlowSecondaryButton("编辑", systemImage: "pencil") {
                                    editing = snippet(for: command)
                                }
                                TermFlowSecondaryButton("删除", systemImage: "trash") {
                                    pendingDelete = snippet(for: command)
                                }
                            }
                            if command.source == .systemPreset {
                                TermFlowSecondaryButton(
                                    model.isPresetEnabled(command) ? "停用" : "启用",
                                    systemImage: model.isPresetEnabled(command) ? "pause.circle" : "play.circle") {
                                    model.setPresetEnabled(command, !model.isPresetEnabled(command))
                                }
                            }
                            TermFlowSecondaryButton(
                                model.isFavorite(command) ? "取消收藏" : "收藏",
                                systemImage: model.isFavorite(command) ? "star.fill" : "star") {
                                model.toggleFavorite(command)
                            }
                        }
                        CommandKnowledgeDetailView(
                            command: command,
                            vendor: command.vendorScope?.declaredVendors.min(by: { $0.rawValue < $1.rawValue }))
                    }
                    .padding(16)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }

            Text("命令知识库（系统预置 / Shell / 网络设备）为只读；可复制为自定义命令后再编辑。所有改动立即保存到本机，终端工作区与「命令补全」共享同一份命令体系。")
                .font(.system(size: 10))
                .foregroundStyle(TermFlowPalette.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .sheet(item: $editing) { snippet in
            CommandEditorView(store: snippetStore, snippet: snippet)
        }
        .alert("删除命令", isPresented: Binding(
            get: { pendingDelete != nil },
            set: { if !$0 { pendingDelete = nil } })) {
            Button("删除", role: .destructive) {
                if let pendingDelete { snippetStore.delete(id: pendingDelete.id) }
                self.pendingDelete = nil
            }
            Button("取消", role: .cancel) { pendingDelete = nil }
        } message: {
            Text(pendingDelete.map { "确定删除「\($0.name)」？该操作不可撤销。" } ?? "")
        }
    }

    // MARK: 来源筛选

    private var filterBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(CommandCenterSourceFilter.allCases) { filter in
                    filterChip(filter)
                }
            }
        }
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
                Text("\(model.filterCount(for: filter))")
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
    }

    // MARK: 命令行

    private func commandRow(_ command: UnifiedCommand) -> some View {
        let isExpanded = expandedID == command.id
        let disabled = command.source == .systemPreset && !model.isPresetEnabled(command)
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(command.title)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(TermFlowPalette.textPrimary)
                sourceBadge(command)
                if let risk = command.rawRisk {
                    Text(risk.label)
                        .font(.system(size: 9, weight: .medium))
                        .foregroundStyle(riskColor(risk))
                }
                if disabled {
                    Text("已停用")
                        .font(.system(size: 9, weight: .medium))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                }
                if model.isFavorite(command) {
                    Image(systemName: "star.fill")
                        .font(.system(size: 9))
                        .foregroundStyle(TermFlowPalette.statusWarn)
                }
                Spacer(minLength: 0)
                Image(systemName: isExpanded ? "chevron.up" : "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(TermFlowPalette.textTertiary)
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
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
        .contentShape(Rectangle())
        .opacity(disabled ? 0.6 : 1)
        .onTapGesture { expandedID = isExpanded ? nil : command.id }
        .contextMenu { contextMenu(for: command) }
    }

    private func contextMenu(for command: UnifiedCommand) -> some View {
        Group {
            Button("复制命令") { copy(command) }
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

    // MARK: 辅助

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

    private func riskColor(_ risk: CommandRisk) -> Color {
        switch risk {
        case .readOnly: return TermFlowPalette.statusOK
        case .low: return TermFlowPalette.accent
        case .medium: return TermFlowPalette.statusWarn
        case .high: return TermFlowPalette.statusError
        }
    }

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

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: model.keyword.isEmpty ? "terminal" : "magnifyingglass")
                .font(.system(size: 24, weight: .light))
                .foregroundStyle(TermFlowPalette.textTertiary)
            Text(model.keyword.isEmpty ? "还没有命令，点「新建命令」开始。" : "没有匹配的命令")
                .font(.system(size: 12))
                .foregroundStyle(TermFlowPalette.textSecondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 46)
        .background(
            RoundedRectangle(cornerRadius: 12)
                .fill(TermFlowPalette.panelBackground)
                .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(TermFlowPalette.divider))
        )
    }
}
