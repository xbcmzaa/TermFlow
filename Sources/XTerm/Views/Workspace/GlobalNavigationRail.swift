import SwiftUI

// MARK: - 全局导航栏（V2.0 §2.3：Workspace / 连接 / 文件 / 片段，底部设置）
// 入口克制：只放一级导航，不给所有功能都放图标
// v0.11.2：底部设置改开独立设置窗口（不再切换左栏内容，无选中态）
// v0.28.9：底部增设「传输」按钮（打开传输中心浮层，非导航项；带进行中任务角标）
//          ——原底部全局状态条移除，传输入口移到这里（用户截图指定）

struct GlobalNavigationRail: View {
    @Binding var selection: RailItem
    @ObservedObject var context: WorkspaceContextModel
    @Environment(\.openSettings) private var openSettings
    /// v0.28.9：打开传输中心浮层（非导航项——不切换左栏内容）
    var onOpenTransfers: () -> Void = {}
    /// v0.28.9：进行中的传输任务数（角标；>0 时显示）
    var activeTransferCount: Int = 0
    private let primaryItems: [RailItem] = [.connections, .files, .snippets]

    var body: some View {
        VStack(spacing: 4) {
            ForEach(primaryItems) { item in
                railButton(item)
            }
            Spacer()
            transfersButton
            settingsButton
        }
        .padding(.top, 4)
        .frame(width: TermFlowPalette.railWidth)
        .frame(maxHeight: .infinity)
        .background(TermFlowPalette.railBackground)
        .overlay(alignment: .trailing) {
            Rectangle().fill(TermFlowPalette.divider).frame(width: 1)
        }
    }

    /// 左下角传输：打开传输中心浮层（非导航项，永不选中）
    private var transfersButton: some View {
        Button(action: onOpenTransfers) {
            VStack(spacing: 3) {
                Image(systemName: "arrow.up.arrow.down")
                    .font(.system(size: 15, weight: .regular))
                Text("传输")
                    .font(.system(size: 9))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .foregroundStyle(TermFlowPalette.textSecondary)
            .frame(maxWidth: .infinity)
            .frame(height: 44)
            .contentShape(Rectangle())
            .overlay(alignment: .topTrailing) {
                if activeTransferCount > 0 {
                    Text("\(min(activeTransferCount, 99))")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 4)
                        .frame(minWidth: 14, minHeight: 14)
                        .background(Capsule().fill(TermFlowPalette.accent))
                        .offset(x: -8, y: 5)
                }
            }
        }
        .buttonStyle(.plain)
        .help("传输中心（SFTP 上传/下载任务与实时进度）")
    }

    /// 左下角设置：打开独立设置窗口（非导航项，永不选中）
    private var settingsButton: some View {
        Button(action: { openSettings() }) {
            VStack(spacing: 3) {
                Image(systemName: "gearshape")
                    .font(.system(size: 16, weight: .regular))
                Text("设置")
                    .font(.system(size: 9))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .foregroundStyle(TermFlowPalette.textSecondary)
            .frame(maxWidth: .infinity)
            .frame(height: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("设置（⌘,）")
    }

    private func railButton(_ item: RailItem, atBottom: Bool = false) -> some View {
        let isActive = selection == item
        // v0.9.0 修正：去掉 withAnimation——实测本工程 @State 绑定在 withAnimation 闭包内
        // 赋值时按钮动作不生效（macOS 27.2 SDK；同模式曾致 v0.8.1 分屏开关失灵）；
        // 需要动效时改用 .animation(_, value:) 观察式修饰
        return Button {
            selection = item
        } label: {
            VStack(spacing: 3) {
                Image(systemName: item.icon)
                    .font(.system(size: 16, weight: .regular))
                Text(item.label)
                    .font(.system(size: 9))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .foregroundStyle(isActive ? TermFlowPalette.accent : TermFlowPalette.textSecondary)
            .frame(maxWidth: .infinity)
            .frame(height: 44)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(isActive ? TermFlowPalette.accent.opacity(0.12) : Color.clear)
                    .padding(.horizontal, 5)
            )
            .overlay(alignment: .leading) {
                // 激活指示条
                RoundedRectangle(cornerRadius: 1)
                    .fill(isActive ? TermFlowPalette.accent : Color.clear)
                    .frame(width: 3)
                    .frame(maxHeight: 24)
                    .padding(.leading, 4)
            }
        }
        .buttonStyle(.plain)
        .help(item.label)
    }
}
