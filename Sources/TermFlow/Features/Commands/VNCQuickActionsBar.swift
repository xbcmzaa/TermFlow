import SwiftUI

// MARK: - VNC 工作区工具栏（TF-VNC-UI-01）
//
// 视觉与 RDP 会话工具栏同源（见 Views/Workspace/RemoteDesktopChrome.swift）：
//   左：连接状态 + 目标系统 + 主机端口 + 远端分辨率
//   中：桌面环境与桌面快捷操作（按桌面环境过滤）
//   右：刷新 / 截图 / 文件传输 / 显示设置 / 性能 / 独立窗口 / 全屏 / 重连 / 断开
// 宽度分档见 VNCToolbarLayout：宽屏平铺、紧凑收起文字型入口、窄屏只留核心 + 「更多」。
//
// 行为不变：按键动作仍经 VNCActionExecutor 成对 keyDown/keyUp 发送；
// 全屏为客户端窗口行为（走窗口 API，不发远端按键）；被收起的入口全部保留在「更多」中。

struct VNCQuickActionsBar: View {
    @ObservedObject var model: VNCWindowModel
    var isDetached: Bool = false
    var onToggleDetached: (() -> Void)? = nil
    /// 直接绑定全屏控制器，避免独立窗口下依赖可选 handler 的时序
    var onToggleFullScreen: (() -> Void)? = nil
    /// 打开关联 SSH/SFTP 配置的文件工作区（VNC 无原生文件通道时的备用入口）
    var onOpenFallback: ((UUID) -> Void)? = nil
    /// 仅测试 / 离屏渲染使用：覆盖模型派生的展示状态（真实运行传 nil）
    var presentationOverride: VNCToolbarPresentation? = nil

    /// 工具栏实测宽度：初值取宽屏，避免首帧闪成窄屏布局
    @State private var barWidth: CGFloat = 1200
    @State private var showsDisplayPanel = false
    @State private var showsFilePanel = false
    @State private var showsDisconnectConfirm = false

    // MARK: 派生状态

    private var presentation: VNCToolbarPresentation {
        presentationOverride ?? VNCToolbarPresentation(model: model)
    }

    private var density: RemoteDesktopToolbarDensity {
        VNCToolbarLayout.density(for: barWidth)
    }

    private func shows(_ entry: VNCToolbarEntry) -> Bool {
        VNCToolbarLayout.inlineEntries(for: density).contains(entry)
    }

    /// 桌面环境：会话内选择（未识别时可在本栏直接切换，选择结果回写会话配置）
    private var environment: TargetEnvironment { model.desktopEnvironment }

    private var actions: [VNCDesktopAction] {
        VNCDesktopActionLibrary.visible(in: environment)
    }

    /// Linux 的 F1–F7 虚拟终端动作收进二级菜单
    private var virtualTerminalActions: [VNCDesktopAction] {
        actions.filter { $0.id.hasPrefix("vnc.ctrl-alt-f") }
    }

    /// 系统组合键（Super/Win、Alt+F4、PrintScreen）收进二级菜单
    private var systemKeyActions: [VNCDesktopAction] {
        let ids: Set<String> = ["vnc.super", "vnc.alt-f4", "vnc.print-screen"]
        return actions.filter { ids.contains($0.id) }
    }

    /// 平铺动作：排除全屏（右侧有独立入口）与已收进子菜单的动作
    private var inlineActions: [VNCDesktopAction] {
        let grouped = Set(virtualTerminalActions.map(\.id)).union(systemKeyActions.map(\.id))
        return actions.filter { $0.kind != .toggleFullScreen && !grouped.contains($0.id) }
    }

    // MARK: 主体

    var body: some View {
        HStack(spacing: RemoteDesktopToolbarMetrics.groupSpacing) {
            identity

            if presentation.isConnected, shows(.environment) {
                RemoteDesktopToolbarDivider()
                environmentMenu
                if !systemKeyActions.isEmpty, shows(.systemKeys) {
                    actionMenu(icon: "keyboard", title: "系统键",
                               help: "常用系统组合键：Super/Win、Alt+F4、PrintScreen",
                               items: systemKeyActions)
                }
                if !virtualTerminalActions.isEmpty, shows(.virtualTerminal) {
                    actionMenu(icon: "terminal", title: "虚拟终端",
                               help: "Linux 虚拟终端切换（Ctrl+Alt+F1–F7）",
                               items: virtualTerminalActions)
                }
            }

            Spacer(minLength: 6)

            // 中间：桌面快捷操作（普通动作用图标按钮，键盘动作仍走真实按键序列）
            if presentation.isConnected, shows(.desktopActions) {
                ForEach(inlineActions) { action in
                    actionButton(action)
                }
            }

            // 右侧：会话功能入口（与 RDP 同一套紧凑图标按钮）
            if presentation.isConnected {
                if shows(.refresh) { refreshButton }
                if shows(.screenshot) { screenshotMenu }
                if shows(.fileTransfer) { fileTransferButton }
                if shows(.displaySettings) { displaySettingsButton }
                if shows(.performance) { performanceButton }
                if shows(.detachWindow), let onToggleDetached {
                    detachButton(onToggleDetached)
                }
            }

            if VNCToolbarLayout.showsOverflowButton(for: density) {
                overflowMenu
            }

            if shows(.fullscreen) {
                if presentation.isConnected { RemoteDesktopToolbarDivider() }
                fullscreenButton
            }

            if VNCToolbarLayout.showsSessionAction(.disconnect, density: density,
                                                   status: presentation.status) {
                if presentation.isConnecting { cancelButton } else { disconnectButton }
            }
            if VNCToolbarLayout.showsSessionAction(.reconnect, density: density,
                                                   status: presentation.status) {
                reconnectButton
            }
        }
        .padding(.horizontal, RemoteDesktopToolbarMetrics.horizontalPadding)
        // 关键：把行宽约束到可用宽度，否则溢出时 onGeometryChange 读到的是内容理想宽度，
        // 密度分档永远停在「宽屏」。
        .frame(maxWidth: .infinity)
        .frame(height: RemoteDesktopToolbarMetrics.height)
        .background(TermFlowPalette.panelBackground)
        .overlay(alignment: .bottom) {
            Rectangle().fill(TermFlowPalette.divider).frame(height: 1)
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { barWidth = $0 }
        .alert("断开 VNC 连接？", isPresented: $showsDisconnectConfirm) {
            Button("断开", role: .destructive) { disconnect() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("断开后标签保留，可随时重新连接。")
        }
    }

    // MARK: - 左：会话身份与连接状态

    private var identity: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(statusColor)
                .frame(width: 7, height: 7)
                .help(presentation.statusText)

            Image(systemName: presentation.platformSymbol)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(TermFlowPalette.accent)
                .help(presentation.platformHelp)

            if presentation.isConnected {
                // 会话名称只在标签页展示一次，工具栏不重复
                Text(presentation.endpoint)
                    .font(.system(size: RemoteDesktopToolbarMetrics.metricsFont, design: .monospaced))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .layoutPriority(0)
                    .help("当前连接：\(presentation.endpoint)")
                Text(presentation.resolutionText)
                    .font(.system(size: RemoteDesktopToolbarMetrics.metricsFont, design: .monospaced))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                    .lineLimit(1)
                    .fixedSize()
                    .layoutPriority(1)
                    .help("远端画面分辨率（服务端实际生效值）")
            } else {
                Text(presentation.statusText)
                    .font(.system(size: RemoteDesktopToolbarMetrics.metricsFont))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                    .lineLimit(1)
            }

            if let notice = presentation.autoReconnectNotice {
                Text("· \(notice)")
                    .font(.system(size: RemoteDesktopToolbarMetrics.auxiliaryFont))
                    .foregroundStyle(TermFlowPalette.statusWarn)
                    .lineLimit(1)
                Button("取消") { model.stopAutoReconnect() }
                    .buttonStyle(.borderless)
                    .font(.system(size: RemoteDesktopToolbarMetrics.auxiliaryFont))
                    .foregroundStyle(TermFlowPalette.accent)
                    .clickableCursor()
                    .help("停止自动重连，保持当前已断开状态")
            } else if let notice = presentation.actionNotice {
                Text("· \(notice)")
                    .font(.system(size: RemoteDesktopToolbarMetrics.auxiliaryFont))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                    .lineLimit(1)
                    .help(notice)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .help(identityHelp)
    }

    private var identityHelp: String {
        if let detail = presentation.failureDetail {
            return "连接失败：\(detail)"
        }
        return presentation.endpoint
            + " · \(presentation.resolutionText)"
            + " · \(model.displayModeLabel)"
            + " · \(model.qualityLabel)"
    }

    private var statusColor: Color {
        switch presentation.status {
        case .connected: return TermFlowPalette.statusOK
        case .connecting: return TermFlowPalette.statusWarn
        case .failed: return TermFlowPalette.statusError
        case .disconnected: return TermFlowPalette.textTertiary
        }
    }

    // MARK: - 中：桌面快捷操作

    private var environmentMenu: some View {
        Menu {
            environmentOptionsContent
        } label: {
            HStack(spacing: 3) {
                Text(presentation.environmentTitle)
                    .font(.system(size: 11))
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.system(size: 7, weight: .bold))
            }
            .padding(.horizontal, 5)
            .frame(height: 22)
            .termFlowIconHover(cornerRadius: 6)
            .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .buttonStyle(.plain)
        .clickableCursor()
        .fixedSize()
        .help(presentation.environmentHelp)
    }

    @ViewBuilder
    private var environmentOptionsContent: some View {
        ForEach(Self.environmentOptions, id: \.self) { option in
            Button {
                model.setDesktopEnvironment(option)
            } label: {
                if option == environment {
                    Label(environmentTitle(option), systemImage: "checkmark")
                } else {
                    Text(environmentTitle(option))
                }
            }
        }
    }

    private func actionButton(_ action: VNCDesktopAction) -> some View {
        Button {
            perform(action)
        } label: {
            RemoteDesktopToolbarIcon(systemName: action.symbol)
        }
        .buttonStyle(RemoteDesktopToolbarButtonStyle())
        .clickableCursor()
        .disabled(!isActionAvailable(action))
        .help("\(action.title)：\(action.detail)")
        .accessibilityLabel(action.title)
    }

    /// 动作子菜单（系统键 / 虚拟终端）：只在已连接时可发送
    private func actionMenu(icon: String, title: String, help: String,
                            items: [VNCDesktopAction]) -> some View {
        Menu {
            ForEach(items) { action in
                Button(action.title) { perform(action) }
                    .disabled(!presentation.isConnected)
            }
        } label: {
            HStack(spacing: 3) {
                Image(systemName: icon)
                    .font(.system(size: 11))
                Text(title)
                    .font(.system(size: 11))
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.system(size: 7, weight: .bold))
            }
            .padding(.horizontal, 5)
            .frame(height: 22)
            .termFlowIconHover(cornerRadius: 6)
            .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .buttonStyle(.plain)
        .clickableCursor()
        .fixedSize()
        .help(help)
    }

    /// 全屏任何状态可用（客户端窗口行为）；按键动作需已连接
    private func isActionAvailable(_ action: VNCDesktopAction) -> Bool {
        switch action.kind {
        case .toggleFullScreen:
            return true
        case .keyChord:
            return presentation.isConnected
        }
    }

    private func perform(_ action: VNCDesktopAction) {
        switch action.kind {
        case .toggleFullScreen:
            performFullScreen()
        case .keyChord:
            guard model.phase == .connected else { return }
            VNCActionExecutor.perform(action, sender: model) {
                performFullScreen()
            }
        }
    }

    private func performFullScreen() {
        (onToggleFullScreen ?? model.toggleFullScreenHandler)?()
    }

    // MARK: - 右：会话功能入口

    private var refreshButton: some View {
        iconButton(systemName: "arrow.clockwise",
                   help: "重新绘制当前远端画面（不重连、不改变远端状态）") {
            model.refreshScreen()
        }
    }

    private var screenshotMenu: some View {
        Menu {
            Button("复制到剪贴板") { model.copyScreenshotToPasteboard() }
            Button("保存 PNG…") { model.saveScreenshotWithPanel() }
        } label: {
            menuIcon(systemName: "camera")
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .disabled(!presentation.canTakeScreenshot)
        .help("截取远端画面：复制到剪贴板或另存为图片")
        .accessibilityLabel("截图")
    }

    private var fileTransferButton: some View {
        Button {
            showsFilePanel = true
        } label: {
            RemoteDesktopToolbarIcon(
                systemName: "folder.badge.gearshape",
                color: presentation.fileLink == .broken ? TermFlowPalette.statusWarn : nil)
        }
        .buttonStyle(RemoteDesktopToolbarButtonStyle(isActive: showsFilePanel))
        .clickableCursor()
        .help(presentation.fileLinkHelp)
        .accessibilityLabel(presentation.fileLinkTitle)
        .popover(isPresented: $showsFilePanel, arrowEdge: .bottom) {
            VNCFileTransferPanel(model: model, onOpenFallback: onOpenFallback)
        }
    }

    private var displaySettingsButton: some View {
        Button {
            showsDisplayPanel = true
        } label: {
            RemoteDesktopToolbarIcon(systemName: "display")
        }
        .buttonStyle(RemoteDesktopToolbarButtonStyle(isActive: showsDisplayPanel))
        .clickableCursor()
        .help("显示与画质：远端分辨率、显示器布局、本地缩放、画质")
        .accessibilityLabel("显示与画质")
        .popover(isPresented: $showsDisplayPanel, arrowEdge: .bottom) {
            VNCDisplaySettingsPanel(model: model)
        }
    }

    private var performanceButton: some View {
        Button {
            model.isPerformancePanelVisible.toggle()
        } label: {
            RemoteDesktopToolbarIcon(systemName: "speedometer")
        }
        .buttonStyle(RemoteDesktopToolbarButtonStyle(
            isActive: presentation.isPerformancePanelVisible))
        .clickableCursor()
        .help(presentation.isPerformancePanelVisible ? "隐藏性能信息面板" : "显示性能信息面板")
        .accessibilityLabel("性能信息")
    }

    private func detachButton(_ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            RemoteDesktopToolbarIcon(systemName: isDetached
                                     ? "macwindow" : "macwindow.on.rectangle")
        }
        .buttonStyle(RemoteDesktopToolbarButtonStyle())
        .clickableCursor()
        .help(isDetached
              ? "把远程桌面移回 TermFlow 主工作区标签（连接不中断）"
              : "将远程桌面移到独立窗口（原标签页移除，连接不中断）")
        .accessibilityLabel(isDetached ? "返回工作区" : "独立窗口")
    }

    private var fullscreenButton: some View {
        Button {
            performFullScreen()
        } label: {
            RemoteDesktopToolbarIcon(systemName: "arrow.up.left.and.arrow.down.right")
        }
        .buttonStyle(RemoteDesktopToolbarButtonStyle())
        .clickableCursor()
        .help("全屏：仅保留远端画面（⌃⌘F 或 Esc 退出沉浸全屏）")
        .accessibilityLabel("全屏")
    }

    private var reconnectButton: some View {
        Button {
            model.retry()
        } label: {
            RemoteDesktopToolbarIcon(systemName: "arrow.triangle.2.circlepath")
        }
        .buttonStyle(RemoteDesktopToolbarButtonStyle())
        .clickableCursor()
        .help("重新连接（沿用当前画质与分辨率策略）")
        .accessibilityLabel("重新连接")
    }

    private var disconnectButton: some View {
        Button {
            showsDisconnectConfirm = true
        } label: {
            RemoteDesktopToolbarIcon(systemName: "power")
        }
        .buttonStyle(RemoteDesktopToolbarButtonStyle())
        .clickableCursor()
        .help("断开 VNC 连接（标签保留，可重新连接）")
        .accessibilityLabel("断开连接")
    }

    private var cancelButton: some View {
        Button {
            model.cancelConnection()
        } label: {
            RemoteDesktopToolbarIcon(systemName: "xmark")
        }
        .buttonStyle(RemoteDesktopToolbarButtonStyle())
        .clickableCursor()
        .help("取消正在进行的连接")
        .accessibilityLabel("取消连接")
    }

    private func disconnect() {
        model.cancelConnection()
    }

    // MARK: - 通用按钮构造

    private func iconButton(systemName: String, help: String,
                            isActive: Bool = false,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            RemoteDesktopToolbarIcon(systemName: systemName)
        }
        .buttonStyle(RemoteDesktopToolbarButtonStyle(isActive: isActive))
        .clickableCursor()
        .help(help)
        .accessibilityLabel(help)
    }

    private func menuIcon(systemName: String) -> some View {
        RemoteDesktopToolbarIcon(systemName: systemName)
            .frame(minWidth: RemoteDesktopToolbarMetrics.iconHitSize,
                   minHeight: RemoteDesktopToolbarMetrics.iconHitSize)
            .termFlowIconHover(cornerRadius: 6)
            .contentShape(Rectangle())
    }

    // MARK: - 更多（紧凑 / 窄屏收纳，全部入口可达）

    private var overflowMenu: some View {
        Menu {
            if presentation.isConnected {
                // 只收纳当前密度下没有平铺的入口，避免同一个操作出现两次
                if !shows(.environment) || !shows(.systemKeys)
                    || !shows(.virtualTerminal) || !shows(.desktopActions) {
                    Section("桌面") {
                        if !shows(.environment) {
                            Menu("桌面环境") { environmentOptionsContent }
                        }
                        if !shows(.systemKeys), !systemKeyActions.isEmpty {
                            Menu("系统键") {
                                ForEach(systemKeyActions) { action in
                                    Button(action.title) { perform(action) }
                                }
                            }
                        }
                        if !shows(.virtualTerminal), !virtualTerminalActions.isEmpty {
                            Menu("虚拟终端") {
                                ForEach(virtualTerminalActions) { action in
                                    Button(action.title) { perform(action) }
                                }
                            }
                        }
                        if !shows(.desktopActions), !inlineActions.isEmpty {
                            Divider()
                            ForEach(inlineActions) { action in
                                Button(action.title) { perform(action) }
                            }
                        }
                    }
                }

                if !shows(.refresh) || !shows(.screenshot) || !shows(.performance) {
                    Section("画面") {
                        if !shows(.refresh) {
                            Button("刷新画面") { model.refreshScreen() }
                        }
                        if !shows(.screenshot) {
                            Button("复制截图到剪贴板") { model.copyScreenshotToPasteboard() }
                                .disabled(!presentation.canTakeScreenshot)
                            Button("保存截图为 PNG…") { model.saveScreenshotWithPanel() }
                                .disabled(!presentation.canTakeScreenshot)
                        }
                        if !shows(.performance) {
                            Button(presentation.isPerformancePanelVisible
                                   ? "隐藏性能信息" : "显示性能信息") {
                                model.isPerformancePanelVisible.toggle()
                            }
                        }
                    }
                }

                if !shows(.fileTransfer) {
                    Section("文件传输") {
                        if let session = model.fileFallbackResolution.session {
                            Button("打开文件传输（\(session.displayName)）") {
                                onOpenFallback?(session.id)
                            }
                            .disabled(onOpenFallback == nil)
                        } else {
                            Text(model.fileFallbackResolution.brokenLink
                                 ? "已关联的配置不存在，请重新选择"
                                 : "VNC 没有标准文件传输通道，请选择一台 SSH/SFTP 服务器")
                        }
                        if model.linkableFallbackSessions.isEmpty {
                            Text("没有可用的 SSH/SFTP 配置")
                        } else {
                            Menu("关联 SSH/SFTP 配置") {
                                ForEach(model.linkableFallbackSessions) { session in
                                    Button {
                                        model.linkFileFallbackSession(session.id)
                                    } label: {
                                        if session.id == model.fileFallbackSessionID {
                                            Label(session.displayName, systemImage: "checkmark")
                                        } else {
                                            Text("\(session.displayName)（\(session.host)）")
                                        }
                                    }
                                }
                                Divider()
                                Button("取消关联") { model.linkFileFallbackSession(nil) }
                                    .disabled(model.fileFallbackSessionID == nil)
                            }
                        }
                    }
                }

                if !shows(.displaySettings) {
                    Section("显示") {
                        Menu("远端分辨率") { resolutionMenuContent }
                        Menu("显示器布局") { screenMenuContent }
                        Menu("本地缩放") { displayModeMenuContent }
                        Menu("画质") { qualityMenuContent }
                    }
                }

                if !shows(.detachWindow), let onToggleDetached {
                    Section("窗口") {
                        Button(isDetached ? "返回工作区" : "移到独立窗口") { onToggleDetached() }
                    }
                }
            } else if presentation.isConnecting {
                Text("正在连接…")
            } else {
                Text("未连接")
            }

            // 全屏按钮始终平铺在工具栏右侧，这里不重复；仅补会话操作
            if !presentation.isConnected {
                Divider()
                if presentation.isConnecting {
                    Button("取消连接") { model.cancelConnection() }
                } else {
                    Button("重新连接") { model.retry() }
                }
            } else if !shows(.disconnect) {
                Divider()
                Button("断开连接") { model.cancelConnection() }
            }
        } label: {
            menuIcon(systemName: "ellipsis")
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("更多：本宽度下未平铺的入口都收在这里（桌面 / 画面 / 文件 / 显示 / 窗口）")
        .accessibilityLabel("更多")
    }

    // MARK: - 菜单内容（分辨率 / 显示器 / 缩放 / 画质）

    /// 画质菜单：切换后立即重连以应用编码配置
    @ViewBuilder
    private var qualityMenuContent: some View {
        ForEach(Self.qualityOptions, id: \.id) { option in
            Button {
                model.setQuality(option.id)
            } label: {
                if option.id == model.quality {
                    Label(option.title, systemImage: "checkmark")
                } else {
                    Text(option.title)
                }
            }
        }
        Divider()
        Text("切换后会重新连接以应用编码配置")
    }

    @ViewBuilder
    private var displayModeMenuContent: some View {
        ForEach(Self.displayModes, id: \.id) { option in
            Button {
                model.setDisplayScaleMode(option.id)
            } label: {
                if option.id == model.displayScaleMode {
                    Label(option.title, systemImage: "checkmark")
                } else {
                    Text(option.title)
                }
            }
        }
        Divider()
        Text("远端分辨率不变，仅调整画面在本窗口的适配方式")
    }

    /// 分辨率策略菜单（TF-VNC-D3：窗口尺寸不驱动远端；只有用户主动选择）
    @ViewBuilder
    private var resolutionMenuContent: some View {
        Button {
            model.setResolutionPolicy(.keepRemote)
        } label: {
            if model.resolutionPolicy == .keepRemote {
                Label("保持远端原始分辨率", systemImage: "checkmark")
            } else {
                Text("保持远端原始分辨率")
            }
        }

        Divider()

        if model.availableResolutions.isEmpty {
            Text("尚无服务端尺寸信息")
        } else {
            ForEach(model.availableResolutions) { option in
                Button {
                    model.setResolutionPolicy(.fixed(width: option.width, height: option.height))
                } label: {
                    if model.resolutionPolicy == .fixed(width: option.width, height: option.height) {
                        Label(option.title, systemImage: "checkmark")
                    } else {
                        Text(option.detail.map { "\(option.title)（\($0)）" } ?? option.title)
                    }
                }
            }
            .disabled(!model.canAdjustRemoteResolution)
        }

        if !model.canAdjustRemoteResolution {
            Divider()
            Text(model.screenLayout.isMultiMonitor
                 ? "多屏布局下不提供单屏尺寸调整"
                 : "当前服务端不支持主动调整分辨率")
        }

        if let notice = model.resolutionRequestNotice {
            Divider()
            Text(notice)
        }
    }

    /// 多显示器（D4）：展示服务端真实布局，支持整屏/单屏查看
    @ViewBuilder
    private var screenMenuContent: some View {
        Button {
            model.selectScreen(nil)
        } label: {
            if model.selectedScreenID == nil {
                Label("整个桌面", systemImage: "checkmark")
            } else {
                Text("整个桌面")
            }
        }

        if let reason = model.screenLayout.untrustedReason {
            Divider()
            Text("布局不可信：\(reason)")
            Text("已按单一 Framebuffer 显示")
        } else if model.screenLayout.isMultiMonitor {
            Divider()
            ForEach(Array(model.screenLayout.screens.enumerated()), id: \.element.id) { index, screen in
                Button {
                    model.selectScreen(screen.id)
                } label: {
                    if model.selectedScreenID == screen.id {
                        Label("屏幕 \(index + 1)：\(screen.sizeText) · \(screen.positionText)",
                              systemImage: "checkmark")
                    } else {
                        Text("屏幕 \(index + 1)：\(screen.sizeText) · \(screen.positionText)")
                    }
                }
            }
            Divider()
            Text("单屏查看只改变本地显示区域")
            if model.screenLayout.hasGaps {
                Text("服务端屏幕之间存在间隙")
            }
        } else {
            Divider()
            Text("服务端未声明多显示器布局")
        }
    }

    // MARK: - 常量

    private static let environmentOptions: [TargetEnvironment] = [
        .unknownDesktop, .windowsDesktop, .linuxDesktop, .macosDesktop
    ]

    private func environmentTitle(_ option: TargetEnvironment) -> String {
        switch option {
        case .windowsDesktop: return "Windows 桌面"
        case .linuxDesktop: return "Linux 桌面"
        case .macosDesktop: return "macOS 桌面"
        default: return "未识别（仅通用动作）"
        }
    }

    private static let displayModes: [(id: String, title: String)] = [
        ("fit", "适应窗口（等比铺满，可放大）"),
        ("sharp", "清晰优先（1:1 物理像素，只缩小）"),
        ("actual", "原始大小（1:1 物理像素，可滚动）"),
    ]

    private static let qualityOptions: [(id: String, title: String)] = [
        ("high", "高质量"),
        ("balanced", "均衡"),
        ("low", "低带宽"),
    ]
}
