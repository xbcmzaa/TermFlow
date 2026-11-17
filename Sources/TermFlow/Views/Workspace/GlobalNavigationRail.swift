import SwiftUI
import AppKit

// MARK: - 全局导航栏（V2.0 §2.3：Workspace / 连接 / 文件 / 片段，底部设置）
// 入口克制：只放一级导航，不给所有功能都放图标
// v0.11.2：底部设置改开独立设置窗口（不再切换左栏内容，无选中态）
// v0.28.9：底部增设「传输」按钮（打开传输中心浮层，非导航项；带进行中任务角标）
//          ——原底部全局状态条移除，传输入口移到这里（用户截图指定）

struct GlobalNavigationRail: View {
    @Binding var selection: RailItem
    @ObservedObject var context: WorkspaceContextModel
    /// v0.28.93：顶部工具条已撤，面板折叠改由导航项点击切换（再次点击收起）
    var leftPanelVisible: Bool = true
    var onToggleLeftPanel: () -> Void = {}
    @Environment(\.openWindow) private var openWindow
    /// v0.28.132：传输中心改用系统 Popover（与功能菜单完全同一机制）：
    /// 由工作台持有展示状态，内容经闭包注入（内容需要 appState）
    @Binding var showsTransfers: Bool
    var transfersContent: () -> AnyView = { AnyView(EmptyView()) }
    /// v0.28.9：进行中的传输任务数（角标；>0 时显示）
    var activeTransferCount: Int = 0
    /// 文件页仅面向 SSH 会话：RDP 等远程桌面标签下点击给出提示，而不是直接禁用
    var filesEnabled: Bool = true
    /// 左下角功能菜单：广播输入开关与明暗主题切换
    var broadcastEnabled: Bool = false
    var onToggleBroadcast: () -> Void = {}
    var isDarkAppearance: Bool = false
    var onToggleAppearance: () -> Void = {}
    /// 广播文件向导入口
    var onOpenFileBroadcast: () -> Void = {}
    /// B4：打开命令中心（**不是**导航项 —— 不切换左栏内容，无选中态）
    var onOpenCommandCenter: () -> Void = {}
    private let primaryItems: [RailItem] = [.connections, .files]
    @State private var showsFilesUnavailable = false
    @State private var showsFunctionMenu = false

    var body: some View {
        VStack(spacing: 4) {
            // v0.28.111：应用 Logo 常驻在「会话」等导航项上方
            appLogo
            ForEach(primaryItems) { item in
                railButton(item)
            }
            commandCenterButton
            Spacer()
            transfersButton
            functionMenuButton
            settingsButton
        }
        // 顶部让出红绿灯（v0.28.93：工具条撤掉后只需让出系统按钮区域）
        .padding(.top, 32)
        // v0.28.96：底部三个按钮（传输/功能菜单/设置）上移，不再贴着窗口下沿
        .padding(.bottom, 12)
        // v0.28.141：会话面板自身有内边距，图标再向右让 4pt，视觉上更居中
        .padding(.leading, 8)
        .frame(width: TermFlowPalette.railWidth)
        .frame(maxHeight: .infinity)
        // 取消导航栏灰色底：与窗口/会话面板同底，只保留图标与选中胶囊
        .background(Color.clear)
        .alert("文件页仅支持 SSH 会话", isPresented: $showsFilesUnavailable) {
            Button("知道了", role: .cancel) {}
        } message: {
            Text("当前为 RDP 远程桌面会话，文件页仅对 SSH 会话可用。")
        }
    }

    /// 顶部常驻应用 Logo（会话按钮上方）
    private var appLogo: some View {
        Group {
            if let icon = NSApp.applicationIconImage {
                Image(nsImage: icon)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: TermFlowPalette.railSelectionSize,
                           height: TermFlowPalette.railSelectionSize)
            } else {
                Image(systemName: "terminal")
                    .font(.system(size: 22))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                    .frame(width: TermFlowPalette.railSelectionSize,
                           height: TermFlowPalette.railSelectionSize)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.bottom, 10)
        .help("TermFlow")
        .accessibilityLabel("TermFlow")
    }

    /// B4：命令中心入口（打开独立窗口；不是导航项，永不选中）
    ///
    /// 与「设置」按钮同一形态（底部/顶部的窗口入口），但位置放在**主导航项之后** ——
    /// 它是「命令」的一级入口，不是一个左栏视图。
    private var commandCenterButton: some View {
        Button(action: onOpenCommandCenter) {
            VStack(spacing: 3) {
                Image(systemName: "terminal")
                    .font(.system(size: 16, weight: .regular))
                Text("命令")
                    .font(.system(size: 9))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .foregroundStyle(TermFlowPalette.textSecondary)
            .frame(width: TermFlowPalette.railSelectionSize,
                   height: TermFlowPalette.railSelectionSize)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).clickableCursor()
        .help("命令中心（快捷命令与命令补全）")
    }

    /// 左下角传输：打开传输中心 Popover（非导航项，永不选中）
    private var transfersButton: some View {
        Button { showsTransfers.toggle() } label: {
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
        .buttonStyle(.plain).clickableCursor()
        .help("传输中心（SFTP 上传/下载任务与实时进度）")
        // 与功能菜单同一套系统 Popover：向右弹出、带指向按钮的小箭头与系统展开动画
        .popover(isPresented: $showsTransfers, arrowEdge: .trailing) {
            transfersContent()
        }
    }

    /// 左下角功能菜单：明暗主题 + 广播输入（按示意放在导航栏底部）
    private var functionMenuButton: some View {
        Button { showsFunctionMenu.toggle() } label: {
            Image(systemName: "line.3.horizontal")
                .font(.system(size: 16, weight: .regular))
                .foregroundStyle(TermFlowPalette.textSecondary)
                .frame(maxWidth: .infinity)
                .frame(height: 40)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain).clickableCursor()
        .help("功能菜单")
        .popover(isPresented: $showsFunctionMenu, arrowEdge: .trailing) {
            VStack(alignment: .leading, spacing: 1) {
                Text("功能菜单")
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                    .padding(.horizontal, 12)
                    .padding(.top, 8)
                    .padding(.bottom, 4)
                functionRow(icon: isDarkAppearance ? "sun.max" : "moon",
                            title: "切换明暗主题") {
                    onToggleAppearance()
                    showsFunctionMenu = false
                }
                functionRow(icon: "keyboard", title: "广播输入",
                            isOn: broadcastEnabled) {
                    onToggleBroadcast()
                    showsFunctionMenu = false
                }
                functionRow(icon: "paperplane", title: "广播文件") {
                    onOpenFileBroadcast()
                    showsFunctionMenu = false
                }
            }
            .padding(.vertical, 6)
            .frame(width: 200, alignment: .leading)
            // 与传输中心等其他 Popover 统一底色：系统 popover 默认是 vibrancy 材质（浅色下 ≈ #EBEDEE，
            // 比页面底 #F3F4F6 更暗），不铺底会与全站面板色（#FFFFFF）不一致。
            // 边框/圆角/阴影仍由系统 popover 提供，这里只铺内容底色，不自绘描边（避免双线）。
            .background(TermFlowPalette.panelBackground)
        }
    }

    private func functionRow(icon: String, title: String, isOn: Bool = false,
                             action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.system(size: 12))
                    .frame(width: 18)
                Text(title)
                    .font(.system(size: 12))
                Spacer(minLength: 0)
                if isOn {
                    Image(systemName: "checkmark")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(TermFlowPalette.accent)
                }
            }
            .foregroundStyle(TermFlowPalette.textPrimary)
            .padding(.horizontal, 12)
            .frame(height: 30)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).clickableCursor()
    }

    /// 左下角设置：打开独立设置窗口（非导航项，永不选中）
    private var settingsButton: some View {
        Button(action: { openWindow(id: TermFlowAppDelegate.settingsWindowID) }) {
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
        .buttonStyle(.plain).clickableCursor()
        .help("设置（⌘,）")
    }

    private func railButton(_ item: RailItem, atBottom: Bool = false) -> some View {
        // v0.28.93：左面板收起时导航项不再显示选中态（与 Xcode 导航栏开关一致）
        let isActive = selection == item && leftPanelVisible
        let needsHint = item == .files && !filesEnabled
        // v0.9.0 修正：去掉 withAnimation——实测本工程 @State 绑定在 withAnimation 闭包内
        // 赋值时按钮动作不生效（macOS 27.2 SDK；同模式曾致 v0.8.1 分屏开关失灵）；
        // 需要动效时改用 .animation(_, value:) 观察式修饰
        return Button {
            // RDP 会话下文件页不可用：不做禁用，点击给出说明提示
            if needsHint {
                showsFilesUnavailable = true
                return
            }
            // v0.28.93：点当前项 = 收起面板；点其他项 = 切换内容并确保展开
            if selection == item {
                onToggleLeftPanel()
            } else {
                selection = item
                if !leftPanelVisible { onToggleLeftPanel() }
            }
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
            .frame(width: TermFlowPalette.railSelectionSize,
                   height: TermFlowPalette.railSelectionSize)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(isActive ? TermFlowPalette.accent.opacity(0.12) : Color.clear)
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
        .buttonStyle(.plain).clickableCursor()
        .help(needsHint ? "文件（仅 SSH 会话可用）" : item.label)
    }
}
