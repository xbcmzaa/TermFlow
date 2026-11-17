import SwiftUI
import AppKit

// MARK: - SSH 终端底部快捷命令入口（v0.36.0）
// 横向 chips 已移除：底部只保留统一入口与管理按钮；
// 命令列表与交互由 QuickCommandPanel 承载，工具栏高度不随命令数量变化。
struct CommandQuickBar: View {
    @ObservedObject var appState: AppState
    @ObservedObject private var shortcuts = ShortcutStore.shared
    var onManage: () -> Void
    /// 打开全局快捷命令面板
    var onOpenPanel: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Button(action: onOpenPanel) {
                HStack(spacing: 5) {
                    Image(systemName: "bolt.fill")
                        .font(.system(size: 10, weight: .semibold))
                    Text("快捷命令")
                        .font(.system(size: 11, weight: .medium))
                    Text(ShortcutRegistry.display(.quickCommandPanel))
                        .font(.system(size: 9))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                }
                .foregroundStyle(TermFlowPalette.accent)
                .padding(.horizontal, 9)
                .frame(height: 24)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(TermFlowPalette.accent.opacity(0.10))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(TermFlowPalette.accent.opacity(0.28))
                )
            }
            .buttonStyle(.plain)
            .clickableCursor()
            .help(ShortcutRegistry.help(.quickCommandPanel))

            Button(action: onManage) {
                HStack(spacing: 3) {
                    Image(systemName: "plus")
                        .font(.system(size: 9, weight: .semibold))
                    Text("管理")
                        .font(.system(size: 10))
                }
                .foregroundStyle(TermFlowPalette.textSecondary)
                .padding(.horizontal, 7)
                .frame(height: 22)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(TermFlowPalette.panelBackground)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(TermFlowPalette.divider)
                )
            }
            .buttonStyle(.plain)
            .clickableCursor()
            .help("管理命令（新建 / 编辑 / 分类 / 预置启停）")

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .frame(height: 34)
        .background(TermFlowPalette.panelSubBackground)
        .overlay(alignment: .top) {
            Rectangle().fill(TermFlowPalette.divider).frame(height: 1)
        }
    }

    // 命令执行逻辑（插入/参数/复制为自定义）已迁移至 QuickCommandPanel（v0.36.0）
}

// MARK: - 预置详情弹窗包装（快捷栏 / 管理页共用）

struct PresetDetailSheet: View {
    @Environment(\.dismiss) private var dismiss
    let preset: PresetCommand
    var vendor: DeviceVendor?

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Spacer()
                TermFlowIconButton(systemImage: "xmark", help: "关闭") { dismiss() }
            }
            .padding(.horizontal, 12)
            .padding(.top, 10)
            PresetDetailView(preset: preset, vendor: vendor)
                .padding(.horizontal, 12)
                .padding(.bottom, 14)
        }
        .background(TermFlowPalette.windowBackground)
    }
}

// MARK: - 命令管理（v0.28.64 / v0.31.0：系统预置 + 我的命令双区）
struct CommandManagerView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var store: SnippetStore
    @ObservedObject private var presetStates = CommandPresetStateStore.shared

    private enum ManagerSection: String, CaseIterable, Identifiable {
        case presets = "系统预置"
        case mine = "我的命令"
        var id: String { rawValue }
    }

    @State private var section: ManagerSection = .presets

    @State private var query = ""
    @State private var category: String?
    @State private var editing: Snippet?
    @State private var detailPreset: PresetCommand?
    // 预置区过滤（协议 / 厂商 / 环境）
    @State private var filterProtocol: SessionProtocol?
    @State private var filterVendor: DeviceVendor?
    @State private var filterEnvironment: TargetEnvironment?

    private var filtered: [Snippet] {
        let keyword = query.trimmingCharacters(in: .whitespaces)
        return store.snippets.filter { snippet in
            let categoryOK = category == nil || snippet.category == category
            guard categoryOK else { return false }
            guard !keyword.isEmpty else { return true }
            return snippet.name.localizedStandardContains(keyword)
                || snippet.content.localizedStandardContains(keyword)
                || snippet.note.localizedStandardContains(keyword)
        }
    }

    /// 预置区过滤结果：协议 ∩ 厂商 ∩ 环境 ∩ 分类 ∩ 搜索
    private var filteredPresets: [PresetCommand] {
        var commands = PresetCommandLibrary.all
        if let filterProtocol { commands = commands.filter { $0.protocols.contains(filterProtocol) } }
        if let filterVendor { commands = commands.filter { $0.vendors.contains(filterVendor) } }
        if let filterEnvironment { commands = commands.filter { $0.environments.contains(filterEnvironment) } }
        if let category { commands = commands.filter { $0.category == category } }
        return PresetCommandLibrary.search(query, in: commands)
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Rectangle().fill(TermFlowPalette.divider).frame(height: 1)

            HStack(spacing: 0) {
                categoryColumn
                    .frame(width: 184)
                Rectangle().fill(TermFlowPalette.divider).frame(width: 1)
                contentColumn
            }

            Rectangle().fill(TermFlowPalette.divider).frame(height: 1)
            footer
        }
        .frame(width: 880, height: 620)
        .background(TermFlowPalette.windowBackground)
        .sheet(item: $editing) { snippet in
            CommandEditorView(store: store, snippet: snippet)
        }
        .sheet(item: $detailPreset) { preset in
            PresetDetailSheet(preset: preset, vendor: filterVendor)
        }
    }

    // MARK: 头部

    private var header: some View {
        HStack(spacing: 10) {
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(TermFlowPalette.accent.opacity(0.14))
                .frame(width: 34, height: 34)
                .overlay(
                    Image(systemName: "terminal.fill")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(TermFlowPalette.accent)
                )
            VStack(alignment: .leading, spacing: 2) {
                Text("命令管理")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(TermFlowPalette.textPrimary)
                Text("\(PresetCommandLibrary.all.count) 个系统预置 · \(store.snippets.count) 个自定义命令")
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textSecondary)
            }
            Spacer()
            Picker("区域", selection: $section) {
                ForEach(ManagerSection.allCases) { s in
                    Text(s.rawValue).tag(s)
                }
            }
            .pickerStyle(.segmented)
            .frame(width: 190)
            TermFlowIconButton(systemImage: "xmark", help: "关闭") { dismiss() }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 13)
        .onChange(of: section) { _, _ in
            // 预置分类与用户分类命名不同，切换区域时清理过滤，避免误过滤
            category = nil
            query = ""
        }
    }

    // MARK: 分类

    private var categoryColumn: some View {
        VStack(alignment: .leading, spacing: 2) {
            switch section {
            case .presets:
                presetCategoryColumn
            case .mine:
                mineCategoryColumn
            }
            Spacer()
        }
        .padding(10)
    }

    @ViewBuilder
    private var presetCategoryColumn: some View {
        let groups = presetCategoryGroups
        categoryRow(nil, title: "全部", icon: "square.grid.2x2", count: groups.total)
        ForEach(presetCategoryGroups.items, id: \.name) { item in
            categoryRow(item.name, title: item.name, icon: presetCategoryIcon(item.name),
                        count: item.count)
        }
    }

    private var presetCategoryGroups: (items: [(name: String, count: Int)], total: Int) {
        var base = PresetCommandLibrary.all
        if let filterProtocol { base = base.filter { $0.protocols.contains(filterProtocol) } }
        if let filterVendor { base = base.filter { $0.vendors.contains(filterVendor) } }
        if let filterEnvironment { base = base.filter { $0.environments.contains(filterEnvironment) } }
        let items = PresetCommandLibrary.categories.map { name in
            (name, base.filter { $0.category == name }.count)
        }
        return (items, base.count)
    }

    private func presetCategoryIcon(_ name: String) -> String {
        switch name {
        case "基础信息": return "info.circle"
        case "进程与资源": return "gauge"
        case "网络诊断": return "dot.radiowaves.left.and.right"
        case "服务与日志": return "doc.text"
        case "文件与磁盘": return "folder"
        case "设备信息": return "cpu"
        case "系统状态": return "waveform.path.ecg"
        case "接口与网络": return "network"
        default: return "folder"
        }
    }

    @ViewBuilder
    private var mineCategoryColumn: some View {
        categoryRow(nil, title: "全部", icon: "square.grid.2x2", count: store.snippets.count)
        ForEach(Snippet.categories, id: \.self) { name in
            categoryRow(name, title: name, icon: categoryIcon(name),
                        count: store.snippets.filter { $0.category == name }.count)
        }
    }

    private func categoryRow(_ value: String?, title: String, icon: String, count: Int) -> some View {
        let selected = category == value
        return Button {
            category = value
        } label: {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.system(size: 12, weight: .medium))
                    .frame(width: 16)
                Text(title)
                    .font(.system(size: 12, weight: selected ? .semibold : .regular))
                Spacer()
                Text("\(count)")
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundStyle(selected ? TermFlowPalette.accent : TermFlowPalette.textTertiary)
            }
            .foregroundStyle(selected ? TermFlowPalette.accent : TermFlowPalette.textSecondary)
            .padding(.horizontal, 9)
            .frame(height: 32)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(selected ? TermFlowPalette.accent.opacity(0.12) : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .clickableCursor()
    }

    private func categoryIcon(_ name: String) -> String {
        switch name {
        case "运维": return "wrench.and.screwdriver"
        case "部署": return "shippingbox"
        case "监控": return "waveform.path.ecg"
        case "网络": return "network"
        default: return "folder"
        }
    }

    // MARK: 列表

    private var contentColumn: some View {
        VStack(spacing: 12) {
            HStack(spacing: 10) {
                TermFlowSearchField("搜索命令、描述…", text: $query)

                if section == .presets {
                    presetFilterMenus
                } else {
                    Button {
                        editing = Snippet()
                    } label: {
                        Label("新建", systemImage: "plus")
                            .frame(width: 88)
                    }
                    .buttonStyle(TermFlowPageButtonStyle(kind: .primary))
                    .tint(TermFlowPalette.accent)
                    .clickableCursor()
                }
            }

            ScrollView {
                switch section {
                case .presets:
                    presetList
                case .mine:
                    mineList
                }
            }
        }
        .padding(16)
    }

    // MARK: 预置区

    /// 协议 / 厂商 / 环境三个过滤菜单（全不选 = 全部）
    private var presetFilterMenus: some View {
        HStack(spacing: 6) {
            filterMenu(title: "协议", selection: $filterProtocol,
                       options: [nil, .ssh, .telnet, .serial],
                       label: { $0 == nil ? "全部协议" : $0!.label })
            filterMenu(title: "厂商", selection: $filterVendor,
                       options: [nil, .linux, .cisco, .huawei, .h3c, .ruijie],
                       label: { $0 == nil ? "全部厂商" : $0!.label })
            filterMenu(title: "环境", selection: $filterEnvironment,
                       options: [nil, .linuxPosix, .ciscoIOS, .huaweiVRP, .h3cComware, .ruijieRGOS],
                       label: { $0 == nil ? "全部环境" : $0!.label })
            Spacer()
        }
    }

    private func filterMenu<T: Hashable>(title: String,
                                         selection: Binding<T?>,
                                         options: [T?],
                                         label: @escaping (T?) -> String) -> some View {
        Menu {
            ForEach(Array(options.enumerated()), id: \.offset) { _, option in
                Button {
                    selection.wrappedValue = option
                } label: {
                    if option == selection.wrappedValue {
                        Label(label(option), systemImage: "checkmark")
                    } else {
                        Text(label(option))
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Text(label(selection.wrappedValue))
                    .font(.system(size: 10, weight: .medium))
                Image(systemName: "chevron.down")
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(TermFlowPalette.textSecondary)
            }
            .foregroundStyle(TermFlowPalette.textSecondary)
            .padding(.horizontal, 8)
            .frame(height: 26)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(TermFlowPalette.panelBackground)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(TermFlowPalette.divider)
            )
        }
        .menuIndicator(.hidden)
        .buttonStyle(.plain)
        .clickableCursor()
        .help("按\(title)过滤预置命令")
    }

    @ViewBuilder
    private var presetList: some View {
        if filteredPresets.isEmpty {
            VStack(spacing: 8) {
                Image(systemName: "sparkles")
                    .font(.system(size: 26, weight: .light))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                Text("没有匹配的预置命令")
                    .font(.system(size: 12))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                Text("调整协议 / 厂商 / 环境过滤条件后重试")
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textTertiary)
            }
            .frame(maxWidth: .infinity)
            .padding(.top, 90)
        } else {
            LazyVStack(spacing: 10) {
                ForEach(filteredPresets) { preset in
                    PresetCommandCard(preset: preset,
                                      isEnabled: presetStates.isEnabled(preset.id)) {
                        presetStates.setEnabled(preset.id, !presetStates.isEnabled(preset.id))
                    } onDetail: {
                        detailPreset = preset
                    } onCopy: {
                        copyAsCustom(preset)
                    }
                }
            }
            .padding(.bottom, 8)
        }
    }

    /// 复制为自定义命令（写入 snippet 表，与预置库数据完全分离）
    private func copyAsCustom(_ preset: PresetCommand) {
        let snippet = Snippet(
            name: preset.name,
            content: preset.commandTemplate,
            note: preset.description,
            category: preset.category,
            showInQuickBar: true,
            protocolsRaw: preset.protocols.map(\.rawValue).sorted().joined(separator: ","),
            environmentsRaw: preset.environments.map(\.rawValue).sorted().joined(separator: ","),
            vendorsRaw: preset.vendors.map(\.rawValue).sorted().joined(separator: ","),
            riskRaw: preset.risk.rawValue,
            outputSensitivityRaw: preset.outputSensitivity.rawValue
        )
        _ = store.upsert(snippet)
    }

    // MARK: 自定义区

    @ViewBuilder
    private var mineList: some View {
        if filtered.isEmpty {
            VStack(spacing: 8) {
                Image(systemName: "terminal")
                    .font(.system(size: 26, weight: .light))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                Text(query.isEmpty && category == nil ? "还没有命令" : "没有匹配的命令")
                    .font(.system(size: 12))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                Text("点右上「新建」添加常用命令，或在预置区右键复制为自定义")
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textTertiary)
            }
            .frame(maxWidth: .infinity)
            .padding(.top, 90)
        } else {
            LazyVStack(spacing: 10) {
                ForEach(filtered) { snippet in
                    CommandCard(snippet: snippet) {
                        editing = snippet
                    } onDelete: {
                        store.delete(id: snippet.id)
                    }
                }
            }
            .padding(.bottom, 8)
        }
    }

    // MARK: 底栏

    private var footer: some View {
        HStack {
            Spacer()
            Button("关闭") { dismiss() }
                .buttonStyle(TermFlowPageButtonStyle(kind: .standard))
                .controlSize(.large)
                .clickableCursor()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }
}

// MARK: - 预置命令卡片

private struct PresetCommandCard: View {
    let preset: PresetCommand
    let isEnabled: Bool
    let onToggle: () -> Void
    let onDetail: () -> Void
    let onCopy: () -> Void
    @State private var hovering = false

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Image(systemName: "sparkles")
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.accent)
                Text(preset.name)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(TermFlowPalette.textPrimary)
                    .lineLimit(1)
                Text(preset.category)
                    .font(.system(size: 9, weight: .medium))
                    .foregroundStyle(TermFlowPalette.accent)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(TermFlowPalette.accent.opacity(0.12)))
                riskBadge
                if preset.outputSensitivity == .sensitive {
                    Text("敏感输出")
                        .font(.system(size: 9, weight: .medium))
                        .foregroundStyle(TermFlowPalette.statusWarn)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(TermFlowPalette.statusWarn.opacity(0.12)))
                }
                if !preset.verified {
                    Text("待验证")
                        .font(.system(size: 9, weight: .medium))
                        .foregroundStyle(TermFlowPalette.textSecondary)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(TermFlowPalette.panelSubBackground))
                }
                Spacer()
                Toggle("", isOn: Binding(get: { isEnabled }, set: { _ in onToggle() }))
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .tint(TermFlowPalette.accent)
                    .help(isEnabled ? "停用后快捷栏不再显示" : "启用后在快捷栏显示")
            }
            Text(preset.commandTemplate)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(TermFlowPalette.accent)
                .lineLimit(2)
            Text(preset.description)
                .font(.system(size: 11))
                .foregroundStyle(TermFlowPalette.textSecondary)
                .lineLimit(2)
            HStack(spacing: 6) {
                scopeChip("协议", preset.protocols.map(\.label).sorted().joined(separator: "、"))
                scopeChip("环境", preset.environments.map(\.label).sorted().joined(separator: "、"))
                if let mode = preset.requiredCLIMode {
                    scopeChip("模式", mode.label)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(TermFlowPalette.panelBackground)
                .opacity(isEnabled ? 1 : 0.55)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(TermFlowPalette.divider)
        )
        .onHover { hovering = $0 }
        .onTapGesture { onDetail() }
        .contextMenu {
            Button("查看详情…", action: onDetail)
            Button("复制为自定义命令", action: onCopy)
            Divider()
            if isEnabled {
                Button("停用", action: onToggle)
            } else {
                Button("启用", action: onToggle)
            }
        }
    }

    private var riskBadge: some View {
        Text(preset.risk.label)
            .font(.system(size: 9, weight: .medium))
            .foregroundStyle(riskColor)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(Capsule().fill(riskColor.opacity(0.12)))
    }

    private var riskColor: SwiftUI.Color {
        switch preset.risk {
        case .readOnly: return TermFlowPalette.statusOK
        case .low: return TermFlowPalette.accent
        case .medium: return TermFlowPalette.statusWarn
        case .high: return TermFlowPalette.statusError
        }
    }

    private func scopeChip(_ title: String, _ value: String) -> some View {
        Text("\(title)：\(value)")
            .font(.system(size: 9))
            .foregroundStyle(TermFlowPalette.textTertiary)
            .lineLimit(1)
    }
}

// MARK: - 命令卡片

private struct CommandCard: View {
    let snippet: Snippet
    let onEdit: () -> Void
    let onDelete: () -> Void
    @State private var hovering = false

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text(snippet.name)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(TermFlowPalette.textPrimary)
                    .lineLimit(1)
                Text(snippet.category)
                    .font(.system(size: 9, weight: .medium))
                    .foregroundStyle(TermFlowPalette.accent)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(TermFlowPalette.accent.opacity(0.12)))
                Spacer()
                if hovering {
                    TermFlowIconButton(systemImage: "pencil", size: .compact,
                                       help: "编辑命令", action: onEdit)
                    TermFlowIconButton(systemImage: "trash", size: .compact,
                                       role: .destructive, help: "删除命令", action: onDelete)
                }
            }
            if !snippet.note.isEmpty {
                Text(snippet.note)
                    .font(.system(size: 11))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                    .lineLimit(2)
            }
            Text("$ " + snippet.content)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(TermFlowPalette.accent)
                .lineLimit(2)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(TermFlowPalette.panelBackground)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(TermFlowPalette.divider)
        )
        .onHover { hovering = $0 }
        .contextMenu {
            Button("编辑…", action: onEdit)
            Divider()
            Button("删除", role: .destructive, action: onDelete)
        }
    }
}

// MARK: - 新建 / 编辑命令

struct CommandEditorView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var store: SnippetStore
    @State var snippet: Snippet
    @FocusState private var nameFocused: Bool

    // v0.31.0 适用范围（三列全空 = 旧命令，仅在 SSH 快捷栏显示）
    @State private var selectedProtocols: Set<SessionProtocol> = []
    @State private var selectedEnvironment: TargetEnvironment?
    @State private var selectedVendor: DeviceVendor?

    private var isNew: Bool { store.snippets.allSatisfy { $0.id != snippet.id } }

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Image(systemName: isNew ? "plus" : "pencil")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(TermFlowPalette.accent)
                    Text(isNew ? "新建命令" : "编辑命令")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(TermFlowPalette.textPrimary)
                }
                Text("填写名称、命令与分类")
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                    .padding(.leading, 23)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 20)
            .padding(.top, 16)
            .padding(.bottom, 13)

            Rectangle().fill(TermFlowPalette.divider).frame(height: 1)

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    field("名称", required: true) {
                        TextField("如：重启 nginx", text: $snippet.name)
                            .focused($nameFocused)
                    }
                    field("命令", required: true) {
                        TextField("如：sudo systemctl restart nginx",
                                  text: $snippet.content, axis: .vertical)
                            .font(.system(size: 12, design: .monospaced))
                            .lineLimit(2...5)
                    }
                    field("描述") {
                        TextField("选填，命令说明", text: $snippet.note, axis: .vertical)
                            .lineLimit(1...3)
                    }
                    field("分类") {
                        Menu {
                            ForEach(Snippet.categories, id: \.self) { name in
                                Button {
                                    snippet.category = name
                                } label: {
                                    if snippet.category == name {
                                        Label(name, systemImage: "checkmark")
                                    } else {
                                        Text(name)
                                    }
                                }
                            }
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: categoryIcon(snippet.category))
                                    .font(.system(size: 11, weight: .medium))
                                Text(snippet.category)
                                    .font(.system(size: 12))
                                Spacer()
                                Image(systemName: "chevron.down")
                                    .font(.system(size: 9, weight: .semibold))
                                    .foregroundStyle(TermFlowPalette.textSecondary)
                            }
                            .foregroundStyle(TermFlowPalette.textPrimary)
                        }
                        .menuStyle(.button)
                        .menuIndicator(.hidden)
                        .buttonStyle(.plain)
                        .clickableCursor()
                    }

                    Toggle(isOn: $snippet.showInQuickBar) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("显示在底部快捷栏")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(TermFlowPalette.textPrimary)
                            Text("关闭后此处仍可在管理窗口使用")
                                .font(.system(size: 10))
                                .foregroundStyle(TermFlowPalette.textTertiary)
                        }
                    }
                    .toggleStyle(.switch)
                    .tint(TermFlowPalette.accent)

                    scopeSection
                }
                .padding(20)
            }

            Rectangle().fill(TermFlowPalette.divider).frame(height: 1)

            HStack(spacing: 10) {
                Spacer()
                Button("取消") { dismiss() }
                    .buttonStyle(TermFlowPageButtonStyle(kind: .standard))
                    .controlSize(.large)
                    .clickableCursor()
                Button("确定") {
                    snippet.protocolsRaw = selectedProtocols.isEmpty
                        ? nil
                        : selectedProtocols.map(\.rawValue).sorted().joined(separator: ",")
                    snippet.environmentsRaw = selectedEnvironment?.rawValue
                    snippet.vendorsRaw = selectedVendor?.rawValue
                    _ = store.upsert(snippet)
                    dismiss()
                }
                .buttonStyle(TermFlowPageButtonStyle(kind: .primary))
                .tint(TermFlowPalette.accent)
                .controlSize(.large)
                .disabled(!snippet.isValid)
                .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 13)
        }
        .frame(width: 480, height: 700)
        .background(TermFlowPalette.windowBackground)
        .onAppear {
            nameFocused = true
            selectedProtocols = snippet.appliesToProtocols
            selectedEnvironment = snippet.appliesToEnvironments.first
            selectedVendor = snippet.appliesToVendors.first
        }
    }

    // MARK: 适用范围（v0.31.0）

    private var scopeSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 2) {
                Text("适用范围")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(TermFlowPalette.textSecondary)
            }
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 6) {
                    ForEach([SessionProtocol.ssh, .telnet, .serial], id: \.self) { proto in
                        protocolChip(proto)
                    }
                }
                HStack(spacing: 10) {
                    scopeMenu(title: "环境", selection: $selectedEnvironment,
                              options: environmentOptions)
                    scopeMenu(title: "厂商", selection: $selectedVendor,
                              options: vendorOptions)
                }
                Text("三项均不选 = 旧规则：仅在 SSH 终端快捷栏显示，点击即发送")
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textTertiary)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(TermFlowPalette.panelSubBackground)
            )
        }
    }

    private func protocolChip(_ proto: SessionProtocol) -> some View {
        let selected = selectedProtocols.contains(proto)
        return Button {
            if selected {
                selectedProtocols.remove(proto)
            } else {
                selectedProtocols.insert(proto)
            }
        } label: {
            Text(proto.label)
                .font(.system(size: 11, weight: selected ? .semibold : .regular))
                .foregroundStyle(selected ? TermFlowPalette.accent : TermFlowPalette.textSecondary)
                .padding(.horizontal, 9)
                .frame(height: 24)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(selected ? TermFlowPalette.accent.opacity(0.12) : TermFlowPalette.panelBackground)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(selected ? TermFlowPalette.accent.opacity(0.4) : TermFlowPalette.divider)
                )
        }
        .buttonStyle(.plain)
        .clickableCursor()
    }

    private var environmentOptions: [TargetEnvironment?] {
        [nil, .linuxPosix, .linuxBusybox, .ciscoIOS, .huaweiVRP, .h3cComware, .ruijieRGOS]
    }

    private var vendorOptions: [DeviceVendor?] {
        [nil, .linux, .cisco, .huawei, .h3c, .ruijie]
    }

    private func scopeMenu<T: Hashable & Sendable>(title: String,
                                                    selection: Binding<T?>,
                                                    options: [T?]) -> some View where T: RawRepresentable, T.RawValue == String {
        Menu {
            ForEach(Array(options.enumerated()), id: \.offset) { _, option in
                Button {
                    selection.wrappedValue = option
                } label: {
                    if option == nil {
                        Text("不限")
                    } else if let value = option {
                        if let env = value as? TargetEnvironment {
                            Text(env.label)
                        } else if let vendor = value as? DeviceVendor {
                            Text(vendor.label)
                        }
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Text("\(title)：\(menuLabel(selection.wrappedValue))")
                    .font(.system(size: 11))
                Image(systemName: "chevron.down")
                    .font(.system(size: 8, weight: .semibold))
            }
            .foregroundStyle(TermFlowPalette.textPrimary)
            .padding(.horizontal, 8)
            .frame(height: 26)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(TermFlowPalette.panelBackground)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(TermFlowPalette.divider)
            )
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .buttonStyle(.plain)
        .clickableCursor()
    }

    private func menuLabel(_ value: (any RawRepresentable & Sendable)?) -> String {
        guard let value else { return "不限" }
        if let env = value as? TargetEnvironment { return env.label }
        if let vendor = value as? DeviceVendor { return vendor.label }
        return "不限"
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

    private func categoryIcon(_ name: String) -> String {
        switch name {
        case "运维": return "wrench.and.screwdriver"
        case "部署": return "shippingbox"
        case "监控": return "waveform.path.ecg"
        case "网络": return "network"
        default: return "folder"
        }
    }
}
