import SwiftUI

// MARK: - 顶部全局工具条（v0.14.0 单行 unified；v0.20.1 液态玻璃；v0.22.0 精简）
// v0.22.0（用户反馈）：右上角明暗切换按钮移除——外观只在设置页调整；
// 搜索框加宽 200→260。
// v0.20.1：移除品牌右侧连接信息；搜索按钮 macOS 26+ 液态玻璃（.glass，15/25 回退）。
// v0.14.0 设计保留：红绿灯让位 84pt；文字 11–12pt 紧凑层级。

struct GlobalToolbar: View {
    var onOpenPalette: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            // 红绿灯让位区（系统按钮浮于其上，宽度容纳三键 + 边距）
            Color.clear.frame(width: 84)

            brand

            Spacer(minLength: 16)

            searchButton
                .frame(width: 260)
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

    // MARK: 品牌

    private var brand: some View {
        HStack(spacing: 7) {
            RoundedRectangle(cornerRadius: 5)
                .fill(TermFlowPalette.accent)
                .frame(width: 20, height: 20)
                .overlay(
                    Text("T")
                        .font(.system(size: 12, weight: .bold, design: .rounded))
                        .foregroundStyle(.white)
                )
            Text("TermFlow")
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(TermFlowPalette.textPrimary)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("TermFlow")
    }

    // MARK: 搜索 / 命令面板（macOS 26+ 液态玻璃按钮）

    @ViewBuilder
    private var searchButton: some View {
        if #available(macOS 26.0, *) {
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
}