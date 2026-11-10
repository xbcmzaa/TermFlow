import SwiftUI

// MARK: - 顶部全局工具条（v0.23.0：去 logo + 视图切换）
// v0.23.0（用户反馈）：
//  - 移除品牌 logo 徽章与文字（顶部不再显示应用标识）；
//  - 最右侧新增视图切换按钮：左文件面板 / 右监控面板 折叠展开（带激活态）；
//  - 搜索框 260pt 保留；macOS 26+ 液态玻璃（.glass，15/25 回退）。
// v0.14.0 设计保留：红绿灯让位 84pt；文字 11–12pt 紧凑层级。

struct GlobalToolbar: View {
    var onOpenPalette: () -> Void
    /// 视图切换（v0.23.0）：左文件面板 / 右监控面板
    var leftPanelVisible: Bool = true
    var rightPanelVisible: Bool = true
    /// v0.28.4：右栏展开权限（无连接时禁用展开；面板已展开时保持可用以便收起）
    var rightPanelEnabled: Bool = true
    var onToggleLeft: () -> Void = {}
    var onToggleRight: () -> Void = {}

    var body: some View {
        HStack(spacing: 8) {
            // 红绿灯让位区（系统按钮浮于其上，宽度容纳三键 + 边距；logo 已移除）
            Color.clear.frame(width: 84)

            Spacer(minLength: 16)

            searchButton
                .frame(width: 260)

            // 视图切换（最右侧）：左文件面板 / 右监控面板
            viewToggle(system: "sidebar.left",
                       active: leftPanelVisible,
                       help: leftPanelVisible ? "折叠左侧文件面板" : "展开左侧文件面板") { onToggleLeft() }
            viewToggle(system: "sidebar.right",
                       active: rightPanelVisible,
                       enabled: rightPanelEnabled,
                       help: !rightPanelEnabled
                            ? "连接服务器后可查看实时监控"
                            : (rightPanelVisible ? "折叠右侧监控面板" : "展开右侧监控面板")) { onToggleRight() }
        }
        .padding(.trailing, 12)
        .frame(height: TermFlowPalette.toolbarHeight)
        .background(alignment: .top) {
            TermFlowPalette.toolbarBackground
                .overlay(alignment: .bottom) {
                    Rectangle().fill(TermFlowPalette.divider).frame(height: 1)
                }
        }
    }

    // MARK: 搜索 / 命令面板（macOS 26+ 液态玻璃按钮）

    @ViewBuilder
    private var searchButton: some View {
        // 图层冲突专项诊断（TERMFLOW_RDP_HIDEGLASS=2）：玻璃样式降级为普通样式，
        // 隔离「玻璃渲染采样效应」与「按钮/容器遮挡」两种假设（默认 0 走原分支）
        if #available(macOS 26.0, *), RDPViewHierarchyDiagnostics.hideGlassMode == 0 {
            Button(action: onOpenPalette) {
                searchLabel
            }
            .buttonStyle(.glass)
            .help("命令面板（⌘K）")
        } else {
            Button(action: onOpenPalette) {
                searchLabel
                    .background(
                        RoundedRectangle(cornerRadius: 6)
                            .fill(TermFlowPalette.panelSubBackground)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 6)
                            .strokeBorder(TermFlowPalette.divider.opacity(0.9))
                    )
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("命令面板（⌘K）")
        }
    }

    private var searchLabel: some View {
        HStack(spacing: 5) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 11, weight: .medium))
            Text("搜索")
                .font(.system(size: 11))
            Text("⌘K")
                .font(.system(size: 9, weight: .semibold))
                .padding(.horizontal, 4)
                .padding(.vertical, 1)
                .background(
                    RoundedRectangle(cornerRadius: 3)
                        .fill(TermFlowPalette.windowBackground.opacity(0.7))
                )
                .foregroundStyle(TermFlowPalette.textTertiary)
        }
        .foregroundStyle(TermFlowPalette.textSecondary)
        .padding(.horizontal, 9)
        .frame(height: 24)
        .contentShape(Rectangle())
    }

    // MARK: 视图切换按钮（26+ 液态玻璃，15/25 手绘）

    @ViewBuilder
    private func viewToggle(system: String, active: Bool, enabled: Bool = true, help: String, action: @escaping () -> Void) -> some View {
        // 图层冲突专项诊断（TERMFLOW_RDP_HIDEGLASS=2）：同 searchButton 降级分支
        if #available(macOS 26.0, *), RDPViewHierarchyDiagnostics.hideGlassMode == 0 {
            Button(action: action) {
                toggleLabel(system: system, active: active)
            }
            .buttonStyle(.glass)
            .disabled(!enabled)
            .help(help)
        } else {
            Button(action: action) {
                toggleLabel(system: system, active: active)
                    .background(
                        RoundedRectangle(cornerRadius: 6)
                            .fill(active ? TermFlowPalette.rowSelected : Color.clear)
                    )
                    .opacity(enabled ? 1 : 0.4)
            }
            .buttonStyle(.plain)
            .disabled(!enabled)
            .help(help)
        }
    }

    private func toggleLabel(system: String, active: Bool) -> some View {
        Image(systemName: system)
            .font(.system(size: 12))
            .foregroundStyle(active ? TermFlowPalette.accent : TermFlowPalette.textSecondary)
            .frame(width: 28, height: 28)
            .contentShape(Rectangle())
    }
}