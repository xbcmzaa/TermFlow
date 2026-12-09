import SwiftUI

// MARK: - 运维工作台统一双栏版式（TF-OPS-01 UI 统一）
//
// 参照「会话」页的真实结构：
// - 左侧列表面板与右侧主工作区是两块独立面板（各自圆角卡片 + 中间 10pt 间隙），
//   而不是同一块背景里用一条 1px 线切开的两个列表；
// - 左侧支持批量选择（全选 / 清空 / 批量操作），与「会话」批量模式一致；
// - 右侧主工作区支持多视图（多标签打开、切换、关闭），与「会话」多标签一致。

// MARK: - 工作台侧栏可见性
//
// 工作台页（日志/笔记/钥匙串/代理/转发）没有自己的折叠按钮，统一跟随宿主
// 「左栏可见性」（导航栏点击当前项 / 视图菜单 / ⌘⌥L 均为同一状态），
// 与「会话」「文件」页的左面板收起/展开行为保持一致。

private struct WorkbenchSidebarVisibleKey: EnvironmentKey {
    static let defaultValue = true
}

extension EnvironmentValues {
    var workbenchSidebarVisible: Bool {
        get { self[WorkbenchSidebarVisibleKey.self] }
        set { self[WorkbenchSidebarVisibleKey.self] = newValue }
    }
}

struct WorkbenchSplitLayout<Sidebar: View, Detail: View>: View {
    /// 与「会话」左栏共用同一套宽度约束与持久化键：
    /// 所有工作台页（日志/笔记/钥匙串/代理/转发）共享一个侧栏宽度，拖动即记忆。
    static var minSidebarWidth: CGFloat { TermFlowPalette.leftPanelMin }
    static var maxSidebarWidth: CGFloat { TermFlowPalette.leftPanelMax }

    @Environment(\.workbenchSidebarVisible) private var sidebarVisible
    /// 默认取会话左栏理想宽度（272），避免日志页等出现明显更宽的侧栏。
    @AppStorage("termflow.workbench.sidebarWidth")
    private var storedWidth: Double = Double(TermFlowPalette.leftPanelIdeal)
    @ViewBuilder var sidebar: () -> Sidebar
    @ViewBuilder var detail: () -> Detail

    private var sidebarWidth: CGFloat {
        CGFloat(min(max(storedWidth,
                        Double(Self.minSidebarWidth)),
                    Double(Self.maxSidebarWidth)))
    }

    var body: some View {
        HStack(spacing: 0) {
            if sidebarVisible {
                sidebar()
                    .frame(width: sidebarWidth)
                    .frame(maxHeight: .infinity)
                    .background(TermFlowPalette.panelBackground)
                    .termFlowPanelCard()

                // 分隔条自身就是 10pt 面板间隙，悬停时浮出强调色细线，
                // 与会话页三栏布局完全同一交互与视觉。
                TermFlowResizeDivider { delta in
                    storedWidth = Double(min(max(sidebarWidth + delta,
                                                 Self.minSidebarWidth),
                                             Self.maxSidebarWidth))
                }
            }

            detail()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(TermFlowPalette.panelBackground)
                .termFlowPanelCard()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear {
            // 旧持久化值越界时收敛到合法区间，保证首次渲染宽度即可拖动。
            let clamped = Double(min(max(storedWidth,
                                         Double(Self.minSidebarWidth)),
                                     Double(Self.maxSidebarWidth)))
            if abs(clamped - storedWidth) > 0.5 { storedWidth = clamped }
        }
    }
}

// MARK: - 多标签状态操作

enum WorkbenchTabs {
    static func open<ID: Hashable>(_ id: ID, in openIDs: inout [ID], active: inout ID?) {
        if !openIDs.contains(id) { openIDs.append(id) }
        active = id
    }

    /// 关闭标签；若关闭的是当前标签，自动切到相邻标签。
    static func close<ID: Hashable>(_ id: ID, in openIDs: inout [ID], active: inout ID?) {
        guard let index = openIDs.firstIndex(of: id) else { return }
        openIDs.remove(at: index)
        if active == id {
            if openIDs.isEmpty {
                active = nil
            } else {
                active = openIDs[min(index, openIDs.count - 1)]
            }
        }
    }
}

// MARK: - 多标签栏（与「会话」一级标签一致的交互）

struct WorkbenchTabItem<ID: Hashable>: Identifiable {
    let id: ID
    let title: String
    var icon: String? = nil
    var isDirty: Bool = false
}

struct WorkbenchTabBar<ID: Hashable>: View {
    let tabs: [WorkbenchTabItem<ID>]
    @Binding var active: ID?
    var onClose: (ID) -> Void

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                ForEach(tabs) { tab in
                    tabButton(tab)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
        }
        .frame(height: 40)
        .background(TermFlowPalette.panelSubBackground.opacity(0.5))
        .overlay(alignment: .bottom) {
            Rectangle().fill(TermFlowPalette.divider).frame(height: 1)
        }
    }

    private func tabButton(_ tab: WorkbenchTabItem<ID>) -> some View {
        let selected = active == tab.id
        return HStack(spacing: 5) {
            if let icon = tab.icon {
                Image(systemName: icon).font(.system(size: 9))
            }
            Text(tab.title)
                .font(.system(size: 11, weight: selected ? .semibold : .regular))
                .lineLimit(1)
            if tab.isDirty {
                Circle().fill(TermFlowPalette.statusWarn)
                    .frame(width: 5, height: 5)
            }
            Button {
                onClose(tab.id)
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 8, weight: .semibold))
                    .frame(width: 14, height: 14)
                    .termFlowIconHover(tint: selected ? TermFlowPalette.accent : TermFlowPalette.textSecondary,
                                       cornerRadius: 3)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("关闭")
        }
        .foregroundStyle(selected ? TermFlowPalette.accent : TermFlowPalette.textSecondary)
        .padding(.horizontal, 9)
        .frame(height: 26)
        .background(RoundedRectangle(cornerRadius: 7)
            .fill(selected ? TermFlowPalette.accent.opacity(0.12) : Color.clear))
        .overlay(alignment: .bottom) {
            if selected {
                RoundedRectangle(cornerRadius: 1)
                    .fill(TermFlowPalette.accent)
                    .frame(height: 2)
                    .padding(.horizontal, 6)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            active = tab.id
        }
        .clickableCursor()
    }
}

// MARK: - 批量选择栏（与「会话」批量模式一致）

struct WorkbenchSelectionBar: View {
    let selectedCount: Int
    let allSelected: Bool
    var actionTitle: String = "批量删除"
    /// 可选次要动作（如日志页的「批量收藏」），为空时保持原有单动作布局。
    var secondaryActionTitle: String? = nil
    var secondaryActionSystemImage: String = "bookmark"
    var onSecondaryAction: (() -> Void)? = nil
    var onToggleAll: () -> Void
    var onClear: () -> Void
    var onAction: () -> Void

    var body: some View {
        HStack(spacing: 7) {
            Button(action: onToggleAll) {
                HStack(spacing: 6) {
                    Image(systemName: allSelected
                          ? "checkmark.square.fill"
                          : (selectedCount == 0 ? "square" : "minus.square.fill"))
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(selectedCount == 0
                                         ? TermFlowPalette.textTertiary : TermFlowPalette.accent)
                    Text(selectedCount == 0 ? "全选" : "已选 \(selectedCount)")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(TermFlowPalette.textPrimary)
                }
            }
            .buttonStyle(.plain)
            .clickableCursor()

            if selectedCount > 0 {
                Button("清空", action: onClear)
                    .font(.system(size: 10))
                    .buttonStyle(.plain)
                    .foregroundStyle(TermFlowPalette.textTertiary)
                    .clickableCursor()
            }

            Spacer()

            if let secondaryActionTitle, let onSecondaryAction, selectedCount > 0 {
                Button(action: onSecondaryAction) {
                    HStack(spacing: 4) {
                        Image(systemName: secondaryActionSystemImage)
                            .font(.system(size: 11, weight: .medium))
                        Text(secondaryActionTitle)
                            .font(.system(size: 11, weight: .medium))
                    }
                    .foregroundStyle(TermFlowPalette.accent)
                    .padding(.horizontal, 8)
                    .frame(height: 26)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(TermFlowPalette.accent.opacity(0.10))
                    )
                }
                .buttonStyle(.plain)
                .clickableCursor()
                .help(secondaryActionTitle)
            }

            Button(action: onAction) {
                HStack(spacing: 4) {
                    Image(systemName: "square.stack.3d.up")
                        .font(.system(size: 11, weight: .medium))
                    Text(selectedCount == 0 ? "批量操作" : "\(actionTitle) \(selectedCount)")
                        .font(.system(size: 11, weight: .medium))
                }
                .foregroundStyle(selectedCount == 0
                                 ? TermFlowPalette.textTertiary : TermFlowPalette.statusWarn)
                .padding(.horizontal, 8)
                .frame(height: 26)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(selectedCount == 0
                              ? Color.clear : TermFlowPalette.statusWarn.opacity(0.10))
                )
            }
            .buttonStyle(.plain)
            .disabled(selectedCount == 0)
            .clickableCursor()
            .help(selectedCount == 0 ? "先勾选条目" : actionTitle)
        }
        .padding(.horizontal, 10)
        .padding(.bottom, 6)
    }
}

// MARK: - 列表侧栏头部

struct WorkbenchSidebarHeader: View {
    let title: String
    let subtitle: String
    var addHelp: String = "新建"
    var onAdd: (() -> Void)? = nil
    var batchMode: Bool = false
    var batchHelp: String = "批量选择"
    var onToggleBatch: (() -> Void)? = nil

    var body: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(TermFlowPalette.textPrimary)
                Text(subtitle)
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                    .lineLimit(1)
            }
            Spacer(minLength: 6)
            if let onToggleBatch {
                TermFlowIconButton(systemImage: "square.stack.3d.up",
                                   size: .toolbar,
                                   isActive: batchMode,
                                   help: batchHelp,
                                   action: onToggleBatch)
            }
            if let onAdd {
                TermFlowIconButton(systemImage: "plus",
                                   size: .toolbar,
                                   help: addHelp,
                                   action: onAdd)
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 16)
        .padding(.bottom, 10)
    }
}

// MARK: - 搜索框

struct WorkbenchSearchField: View {
    @Binding var text: String
    var placeholder: String = "搜索"

    var body: some View {
        TermFlowSearchField(placeholder, text: $text)
    }
}

// MARK: - 列表行

struct WorkbenchListRow<Content: View>: View {
    var isSelected: Bool
    var action: () -> Void
    @ViewBuilder var content: () -> Content

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            content()
                .padding(.horizontal, 9)
                .padding(.vertical, 7)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 8)
                    .fill(isSelected
                          ? TermFlowPalette.accent.opacity(0.12)
                          : (hovering ? TermFlowPalette.rowHover
                                      : TermFlowPalette.cardBackground.opacity(0.6))))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .clickableCursor()
        .onHover { hovering = $0 }
    }
}

/// 批量模式复选框（与「会话」行内复选框同一视觉）
struct WorkbenchRowCheckbox: View {
    let isChecked: Bool

    var body: some View {
        Image(systemName: isChecked ? "checkmark.square.fill" : "square")
            .font(.system(size: 14, weight: .medium))
            .foregroundStyle(isChecked ? TermFlowPalette.accent : TermFlowPalette.textTertiary)
    }
}

// MARK: - 列表分组标题

struct WorkbenchListSectionLabel: View {
    let title: String
    let icon: String

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: icon).font(.system(size: 9))
            Text(title.uppercased())
                .font(.system(size: 9, weight: .semibold))
                .tracking(0.6)
            Rectangle().fill(TermFlowPalette.divider).frame(height: 1)
        }
        .foregroundStyle(TermFlowPalette.textTertiary)
        .padding(.top, 6)
        .padding(.bottom, 2)
    }
}

// MARK: - 详情占位

struct WorkbenchDetailPlaceholder: View {
    let icon: String
    let title: String
    let message: String

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 28, weight: .light))
                .foregroundStyle(TermFlowPalette.textTertiary)
            Text(title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(TermFlowPalette.textPrimary)
            Text(message)
                .font(.system(size: 10))
                .foregroundStyle(TermFlowPalette.textTertiary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 320)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - 详情页头

struct WorkbenchDetailHeader<Trailing: View>: View {
    let icon: String
    let title: String
    let subtitle: String
    @ViewBuilder var trailing: () -> Trailing

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 15))
                .foregroundStyle(TermFlowPalette.accent)
                .frame(width: 34, height: 34)
                .background(RoundedRectangle(cornerRadius: 9)
                    .fill(TermFlowPalette.accent.opacity(0.12)))
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(TermFlowPalette.textPrimary)
                    .lineLimit(1)
                Text(subtitle)
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            trailing()
        }
        .padding(.horizontal, 18)
        .padding(.top, 16)
        .padding(.bottom, 12)
    }
}

// MARK: - 详情信息行

struct WorkbenchDetailRow: View {
    let label: String
    let value: String
    var isMonospaced = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(label)
                .font(.system(size: 10))
                .foregroundStyle(TermFlowPalette.textTertiary)
                .frame(width: 92, alignment: .leading)
            Text(value)
                .font(.system(size: 11, design: isMonospaced ? .monospaced : .default))
                .foregroundStyle(TermFlowPalette.textPrimary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
