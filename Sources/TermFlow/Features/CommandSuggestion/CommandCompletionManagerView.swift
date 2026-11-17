import SwiftUI
import AppKit

// MARK: - 命令管理（命令补全，v0.28.67）
//
// 参考截图结构：
//  - 顶部：标题「命令管理」+ 副标题「命令 N 条 · 自定义 M 条」；
//  - 两个页签「命令提示」「自定义命令」，右侧搜索；
//  - 提示行：历史命令与内置命令统一按使用频次排序（置顶/加锁/删除即时生效）+ 清空全部记录；
//  - 列表：命令（等宽）+ 中文说明 + 使用次数 + 频次加成 + 行尾操作（置顶/加锁/删除）；
//  - 底部：置顶永远排第一；+ 加成临时提升频次排序。
//
// 全部操作写入 CommandCompletionStore（UserDefaults），补全候选即时变化。

struct CommandCompletionManagerView: View {

    static let windowID = "suggestion-command-manager"

    @ObservedObject private var store: CommandCompletionStore
    @ObservedObject private var settings = TerminalSettings.shared
    @Environment(\.dismissWindow) private var dismissWindow

    init(store: CommandCompletionStore = .shared) {
        _store = ObservedObject(wrappedValue: store)
    }

    private enum Tab: String, CaseIterable, Identifiable {
        case prompt
        case custom
        var id: String { rawValue }
    }

    @State private var tab: Tab = .prompt
    @State private var query = ""
    @State private var editingCustom: CustomCompletionCommand?
    @State private var confirmClear = false
    @State private var pendingDeleteCustom: CustomCompletionCommand?
    @State private var hoveredRow: String?

    var body: some View {
        VStack(spacing: 0) {
            header
            divider
            content
            divider
            footer
        }
        .frame(minWidth: 720, minHeight: 520)
        .background(TermFlowPalette.windowBackground)
        .preferredColorScheme(settings.colorScheme)
        .ignoresSafeArea()
        .sheet(item: $editingCustom) { item in
            CustomCompletionEditor(store: store, item: item)
        }
        .alert("清空全部记录？", isPresented: $confirmClear) {
            Button("清空", role: .destructive) { store.clearRecords() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("使用次数与频次加成将归零；已加锁的命令不受影响。")
        }
        .alert("删除自定义命令？",
               isPresented: Binding(get: { pendingDeleteCustom != nil },
                                    set: { if !$0 { pendingDeleteCustom = nil } }),
               presenting: pendingDeleteCustom) { item in
            Button("删除", role: .destructive) {
                store.deleteCustom(id: item.id)
                pendingDeleteCustom = nil
            }
            Button("取消", role: .cancel) { pendingDeleteCustom = nil }
        } message: { item in
            Text("「\(item.command)」将从终端补全中移除。")
        }
    }

    // MARK: - 头部

    private var header: some View {
        HStack(spacing: 10) {
            // 红绿灯让位区（隐藏标题栏窗口：系统按钮浮于内容左上角）
            Color.clear.frame(width: 84)
            VStack(alignment: .leading, spacing: 2) {
                Text("命令补全管理")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(TermFlowPalette.textPrimary)
                Text("补全提示 \(store.visiblePromptCount) 条 · 自定义 \(store.customCommands.count) 条")
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textSecondary)
            }
            Spacer()
            TermFlowIconButton(systemImage: "xmark", size: .regular, help: "关闭") {
                dismissWindow(id: Self.windowID)
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 52)
        .background(TermFlowPalette.panelSubBackground)
    }

    private var divider: some View {
        Rectangle().fill(TermFlowPalette.divider).frame(height: 1)
    }

    // MARK: - 主体

    private var content: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                tabButton(.prompt,
                          title: "命令提示",
                          count: store.visiblePromptCount,
                          icon: "terminal")
                tabButton(.custom,
                          title: "自定义命令",
                          count: store.customCommands.count,
                          icon: "plus")
                Spacer(minLength: 12)
                searchField
                if tab == .custom {
                    Button {
                        editingCustom = CustomCompletionCommand(command: "", note: "")
                    } label: {
                        Label("新增", systemImage: "plus")
                    }
                    .buttonStyle(TermFlowPageButtonStyle(kind: .primary))
                    .tint(TermFlowPalette.accent)
                    .controlSize(.regular)
                    .clickableCursor()
                }
            }

            if tab == .prompt {
                HStack(spacing: 8) {
                    Text("历史命令与内置命令统一按使用频次排序（置顶/加锁/删除即时生效）")
                        .font(.system(size: 10))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                    Spacer()
                    Button {
                        confirmClear = true
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "trash")
                                .font(.system(size: 9, weight: .semibold))
                            Text("清空全部记录")
                                .font(.system(size: 10, weight: .medium))
                        }
                        .foregroundStyle(store.hasClearableRecords
                                         ? TermFlowPalette.statusError
                                         : TermFlowPalette.textTertiary)
                    }
                    .buttonStyle(.plain)
                    .disabled(!store.hasClearableRecords)
                    .clickableCursor()
                }
            }

            listCard
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func tabButton(_ target: Tab, title: String, count: Int, icon: String) -> some View {
        let selected = tab == target
        return Button {
            tab = target
            query = ""
        } label: {
            VStack(spacing: 0) {
                HStack(spacing: 5) {
                    Image(systemName: selected && target == .custom ? "plus.square" : icon)
                        .font(.system(size: 11, weight: .medium))
                    Text("\(title) (\(count))")
                        .font(.system(size: 12, weight: selected ? .semibold : .regular))
                }
                .foregroundStyle(selected ? TermFlowPalette.accent : TermFlowPalette.textSecondary)
                .padding(.horizontal, 10)
                .frame(height: 32)
                Rectangle()
                    .fill(selected ? TermFlowPalette.accent : Color.clear)
                    .frame(height: 2)
                    .clipShape(Capsule())
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .clickableCursor()
    }

    private var searchField: some View {
        TermFlowSearchField("搜索命令或注释", text: $query, width: 210)
    }

    // MARK: - 列表

    private var promptRows: [CommandCompletionStore.PromptItem] {
        store.promptItems(matching: query)
    }

    private var customRows: [CustomCompletionCommand] {
        let keyword = query.trimmingCharacters(in: .whitespaces)
        let rows = store.customRows
        guard !keyword.isEmpty else { return rows }
        return rows.filter {
            $0.command.localizedStandardContains(keyword)
                || $0.note.localizedStandardContains(keyword)
        }
    }

    private var listCard: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                if tab == .prompt {
                    promptListContent
                } else {
                    customListContent
                }
            }
            .padding(.vertical, 2)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(TermFlowPalette.panelBackground)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(TermFlowPalette.divider)
        )
    }

    @ViewBuilder
    private var promptListContent: some View {
        let rows = promptRows
        if rows.isEmpty {
            emptyState(icon: "magnifyingglass",
                       title: "没有匹配的命令",
                       subtitle: "换个关键词试试")
        } else {
            ForEach(rows) { item in
                promptRow(item)
                if item.id != rows.last?.id {
                    Rectangle()
                        .fill(TermFlowPalette.divider)
                        .frame(height: 1)
                        .padding(.leading, 16)
                }
            }
        }
    }

    @ViewBuilder
    private var customListContent: some View {
        let rows = customRows
        if rows.isEmpty {
            emptyState(icon: "plus.square.dashed",
                       title: query.isEmpty ? "还没有自定义命令" : "没有匹配的自定义命令",
                       subtitle: query.isEmpty ? "点右上「新增」添加常用命令" : "换个关键词试试")
        } else {
            ForEach(rows) { item in
                customRow(item)
                if item.id != rows.last?.id {
                    Rectangle()
                        .fill(TermFlowPalette.divider)
                        .frame(height: 1)
                        .padding(.leading, 16)
                }
            }
        }
    }

    private func emptyState(icon: String, title: String, subtitle: String) -> some View {
        VStack(spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 26, weight: .light))
                .foregroundStyle(TermFlowPalette.textTertiary)
            Text(title)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(TermFlowPalette.textSecondary)
            Text(subtitle)
                .font(.system(size: 10))
                .foregroundStyle(TermFlowPalette.textTertiary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 80)
    }

    // MARK: 命令提示行

    private func promptRow(_ item: CommandCompletionStore.PromptItem) -> some View {
        let record = store.entry(for: item.name)
        let hovering = hoveredRow == item.name
        return HStack(spacing: 12) {
            HStack(spacing: 3) {
                Text(item.name)
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundStyle(record.hidden ? TermFlowPalette.textTertiary : TermFlowPalette.textPrimary)
                    .strikethrough(record.hidden)
                    .lineLimit(1)
                if record.pinned {
                    Image(systemName: "pin.fill")
                        .font(.system(size: 8))
                        .foregroundStyle(TermFlowPalette.accent)
                }
                if record.locked {
                    Image(systemName: "lock.fill")
                        .font(.system(size: 8))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                }
            }
            .frame(width: 148, alignment: .leading)
            .help(item.name)

            Text(record.hidden ? "已从补全中删除" : item.summary)
                .font(.system(size: 11))
                .foregroundStyle(TermFlowPalette.textSecondary)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)

            Text("\(record.usage) 次")
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(TermFlowPalette.textTertiary)
                .frame(width: 46, alignment: .trailing)

            if record.hidden {
                Color.clear.frame(width: 96)
            } else {
                boostControl(item.name, value: record.boost)
                    .frame(width: 96, alignment: .leading)
            }

            HStack(spacing: 2) {
                if record.hidden {
                    TermFlowIconButton(systemImage: "arrow.uturn.backward",
                                       size: .compact, help: "恢复此命令") {
                        store.restore(item.name)
                    }
                } else if hovering {
                    TermFlowIconButton(systemImage: record.pinned ? "pin.fill" : "pin",
                                       size: .compact, isActive: record.pinned,
                                       help: record.pinned ? "取消置顶" : "置顶（永远排第一）") {
                        store.togglePinned(item.name)
                    }
                    TermFlowIconButton(systemImage: record.locked ? "lock.fill" : "lock",
                                       size: .compact, isActive: record.locked,
                                       help: record.locked ? "取消加锁" : "加锁（保护记录、禁止删除）") {
                        store.toggleLocked(item.name)
                    }
                    TermFlowIconButton(systemImage: "trash", size: .compact,
                                       role: .destructive,
                                       help: record.locked ? "已加锁，先解锁再删除" : "从补全中删除") {
                        store.hide(item.name)
                    }
                    .disabled(record.locked)
                }
            }
            .frame(width: 76, alignment: .trailing)
        }
        .padding(.horizontal, 16)
        .frame(height: 38)
        .background(hovering ? TermFlowPalette.rowHover : Color.clear)
        .contentShape(Rectangle())
        .onHover { hoveredRow = $0 ? item.name : (hoveredRow == item.name ? nil : hoveredRow) }
    }

    // MARK: 自定义命令行

    private func customRow(_ item: CustomCompletionCommand) -> some View {
        let record = store.entry(for: item.command)
        let hovering = hoveredRow == item.command
        return HStack(spacing: 12) {
            HStack(spacing: 3) {
                Text(item.command)
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundStyle(TermFlowPalette.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if record.pinned {
                    Image(systemName: "pin.fill")
                        .font(.system(size: 8))
                        .foregroundStyle(TermFlowPalette.accent)
                }
            }
            .frame(width: 200, alignment: .leading)
            .help(item.command)

            Text(item.note.isEmpty ? "自定义命令" : item.note)
                .font(.system(size: 11))
                .foregroundStyle(TermFlowPalette.textSecondary)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)

            Text("\(record.usage) 次")
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(TermFlowPalette.textTertiary)
                .frame(width: 46, alignment: .trailing)

            boostControl(item.command, value: record.boost)
                .frame(width: 96, alignment: .leading)

            HStack(spacing: 2) {
                if hovering {
                    TermFlowIconButton(systemImage: record.pinned ? "pin.fill" : "pin",
                                       size: .compact, isActive: record.pinned,
                                       help: record.pinned ? "取消置顶" : "置顶（永远排第一）") {
                        store.togglePinned(item.command)
                    }
                    TermFlowIconButton(systemImage: "pencil", size: .compact, help: "编辑命令") {
                        editingCustom = item
                    }
                    TermFlowIconButton(systemImage: "trash", size: .compact,
                                       role: .destructive, help: "删除命令") {
                        pendingDeleteCustom = item
                    }
                }
            }
            .frame(width: 76, alignment: .trailing)
        }
        .padding(.horizontal, 16)
        .frame(height: 44)
        .background(hovering ? TermFlowPalette.rowHover : Color.clear)
        .contentShape(Rectangle())
        .onHover { hoveredRow = $0 ? item.command : (hoveredRow == item.command ? nil : hoveredRow) }
    }

    // MARK: 频次加成

    private func boostControl(_ name: String, value: Int) -> some View {
        HStack(spacing: 4) {
            Text("+")
                .font(.system(size: 9, weight: .medium))
                .foregroundStyle(TermFlowPalette.textTertiary)
            HStack(spacing: 0) {
                Text("\(value)")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(value > 0 ? TermFlowPalette.accent : TermFlowPalette.textSecondary)
                    .frame(width: 24)
                Stepper("", value: binding(for: name), in: 0...99)
                    .labelsHidden()
                    .controlSize(.mini)
            }
            .padding(.leading, 6)
            .padding(.trailing, 3)
            .frame(height: 22)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(TermFlowPalette.panelSubBackground)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(TermFlowPalette.divider)
            )
            .help("频次加成：临时提升排序，不改真实使用记录")
        }
    }

    private func binding(for name: String) -> Binding<Int> {
        Binding(get: { store.entry(for: name).boost },
                set: { store.setBoost(name, to: $0) })
    }

    // MARK: - 底部

    private var footer: some View {
        HStack(spacing: 6) {
            Image(systemName: "lightbulb")
                .font(.system(size: 9))
                .foregroundStyle(TermFlowPalette.statusWarn)
            Text("置顶永远排第一；+ 加成临时提升频次排序")
                .font(.system(size: 10))
                .foregroundStyle(TermFlowPalette.textTertiary)
            Spacer()
            Text(tab == .prompt ? "共 \(promptRows.count) 条" : "共 \(customRows.count) 条")
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(TermFlowPalette.textTertiary)
        }
        .padding(.horizontal, 16)
        .frame(height: 32)
        .background(TermFlowPalette.panelSubBackground)
    }
}

// MARK: - 新增 / 编辑自定义命令

private struct CustomCompletionEditor: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var store: CommandCompletionStore

    @State private var item: CustomCompletionCommand
    @State private var error: String?
    @FocusState private var commandFocused: Bool

    private var isNew: Bool { !store.customCommands.contains { $0.id == item.id } }

    init(store: CommandCompletionStore, item: CustomCompletionCommand) {
        self.store = store
        _item = State(initialValue: item)
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Image(systemName: isNew ? "plus" : "pencil")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(TermFlowPalette.accent)
                    Text(isNew ? "新增自定义命令" : "编辑自定义命令")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(TermFlowPalette.textPrimary)
                }
                Text("命令会参与终端补全，支持带参数（如 git status）")
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                    .padding(.leading, 23)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 20)
            .padding(.top, 16)
            .padding(.bottom, 13)

            Rectangle().fill(TermFlowPalette.divider).frame(height: 1)

            VStack(alignment: .leading, spacing: 14) {
                field("命令", required: true) {
                    TextField("如：systemctl restart nginx", text: $item.command)
                        .font(.system(size: 12, design: .monospaced))
                        .focused($commandFocused)
                }
                field("说明") {
                    TextField("选填，候选中展示的中文说明", text: $item.note)
                }
                if let error {
                    HStack(spacing: 5) {
                        Image(systemName: "exclamationmark.circle.fill")
                            .font(.system(size: 10))
                        Text(error)
                            .font(.system(size: 10))
                    }
                    .foregroundStyle(TermFlowPalette.statusError)
                }
            }
            .padding(20)

            Spacer(minLength: 0)

            Rectangle().fill(TermFlowPalette.divider).frame(height: 1)

            HStack(spacing: 10) {
                Spacer()
                Button("取消") { dismiss() }
                    .buttonStyle(TermFlowPageButtonStyle(kind: .standard))
                    .controlSize(.large)
                    .clickableCursor()
                Button("保存") { save() }
                    .buttonStyle(TermFlowPageButtonStyle(kind: .primary))
                    .tint(TermFlowPalette.accent)
                    .controlSize(.large)
                    .disabled(item.command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 13)
        }
        .frame(width: 480, height: 300)
        .background(TermFlowPalette.windowBackground)
        .onAppear { commandFocused = true }
    }

    private func save() {
        do {
            try store.upsertCustom(item)
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }

    @ViewBuilder
    private func field<Content: View>(_ label: String, required: Bool = false,
                                      @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 2) {
                Text(label)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                if required {
                    Text("*")
                        .font(.system(size: 11))
                        .foregroundStyle(TermFlowPalette.statusError)
                }
            }
            content()
                .textFieldStyle(.plain)
                .font(.system(size: 12))
                .padding(.horizontal, 9)
                .frame(minHeight: 32)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(TermFlowPalette.panelBackground)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(TermFlowPalette.divider)
                )
        }
    }
}
