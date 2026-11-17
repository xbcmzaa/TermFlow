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
