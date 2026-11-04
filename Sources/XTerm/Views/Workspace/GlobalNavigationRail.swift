import SwiftUI

// MARK: - 全局导航栏（V2.0 §2.3：Workspace / 连接 / 文件 / 片段，底部外观与设置）
// 入口克制：只放一级导航，不给所有功能都放图标

struct GlobalNavigationRail: View {
    @Binding var selection: RailItem
    @ObservedObject var context: WorkspaceContextModel

    private let primaryItems: [RailItem] = [.workspace, .connections, .files, .snippets]

    var body: some View {
        VStack(spacing: 6) {
            ForEach(primaryItems) { item in
                railButton(item)
            }
            Spacer()
            railButton(.settings, atBottom: true)
        }
        .padding(.top, 6)
        .frame(width: TermFlowPalette.railWidth)
        .frame(maxHeight: .infinity)
        .background(TermFlowPalette.railBackground)
        .overlay(alignment: .trailing) {
            Rectangle().fill(TermFlowPalette.divider).frame(width: 1)
        }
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
                    .font(.system(size: 15, weight: .regular))
                Text(item.label)
                    .font(.system(size: 9))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .foregroundStyle(isActive ? TermFlowPalette.accent : TermFlowPalette.textSecondary)
            .frame(maxWidth: .infinity)
            .frame(height: 46)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(isActive ? TermFlowPalette.rowSelected : Color.clear)
                    .padding(.horizontal, 6)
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
