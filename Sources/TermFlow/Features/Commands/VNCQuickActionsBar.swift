import SwiftUI

// MARK: - VNC 工作区桌面快捷动作栏（v0.31.0；v0.33.0 随 VNC 迁入主工作区标签）
//
// 按桌面环境过滤动作（Windows/Linux/macOS/unknown 各自可见集合不同，未识别只显示
// 跨平台通用项）；按键动作经 VNCActionExecutor 成对 keyDown/keyUp 发送，
// 全屏为客户端窗口行为走窗口 API。仅连接建立后可发送按键。

struct VNCQuickActionsBar: View {
    @ObservedObject var model: VNCWindowModel
    var isDetached: Bool = false
    var onToggleDetached: (() -> Void)? = nil
    /// 直接绑定全屏控制器，避免独立窗口下依赖可选 handler 的时序
    var onToggleFullScreen: (() -> Void)? = nil
    /// 打开关联 SSH/SFTP 配置的文件工作区（VNC 无原生文件通道时的备用入口）
    var onOpenFallback: ((UUID) -> Void)? = nil
    @ObservedObject private var settings = TerminalSettings.shared

    /// 桌面环境：会话内选择（未识别时可在本栏直接切换，选择结果会写回会话配置）
    private var environment: TargetEnvironment { model.desktopEnvironment }

    private var actions: [VNCDesktopAction] {
        VNCDesktopActionLibrary.visible(in: environment)
    }

    /// Linux 的 F1–F7 虚拟终端动作收进子菜单，避免动作栏在窄窗口下溢出
    private var virtualTerminalActions: [VNCDesktopAction] {
        actions.filter { $0.id.hasPrefix("vnc.ctrl-alt-f") }
    }

    /// 系统组合键（Super/Win、Alt+F4、PrintScreen）收进子菜单
    private var systemKeyActions: [VNCDesktopAction] {
        let ids: Set<String> = ["vnc.super", "vnc.alt-f4", "vnc.print-screen"]
        return actions.filter { ids.contains($0.id) }
    }

    private var inlineActions: [VNCDesktopAction] {
        let grouped = Set(virtualTerminalActions.map(\.id)).union(systemKeyActions.map(\.id))
        return actions.filter { !grouped.contains($0.id) }
    }

    /// 工具栏实测宽度：与 RDP 会话工具栏同一套密度分档（宽屏全展开 / 窄屏收进溢出菜单）
    @State private var barWidth: CGFloat = 1200
    private var isWide: Bool { barWidth >= 1000 }
    private var isNarrow: Bool { barWidth < 760 }

    var body: some View {
        HStack(spacing: 6) {
            // 会话身份（对齐 RDP 工具栏）：状态点 + 阶段 + 主机端口 + 远端分辨率
            statusSegment

            if model.phase == .connected {
                hostSegment
            }

            if model.phase == .connected, isWide {
                toolbarDivider
                environmentMenu

                if !systemKeyActions.isEmpty {
                    actionMenu(icon: "keyboard", title: "系统键",
                               help: "常用系统组合键：Super/Win、Alt+F4、PrintScreen",
                               items: systemKeyActions)
                }

                if !virtualTerminalActions.isEmpty {
                    actionMenu(icon: "terminal", title: "虚拟终端",
                               help: "Linux 虚拟终端切换（Ctrl+Alt+F1–F7）",
                               items: virtualTerminalActions)
                }
            }

            Spacer(minLength: 6)

            if model.phase == .connected, isWide {
                ForEach(inlineActions) { action in
                    actionButton(action)
                }
                toolbarDivider
            }

            if model.phase == .connected {
                smallButton(icon: "arrow.clockwise", title: isNarrow ? "" : "刷新",
                            help: "重新绘制当前远端画面（不重连、不改变远端状态）",
                            enabled: true) {
                    model.refreshScreen()
                }

                screenshotMenu
                sftpMenu
                sessionInfoMenu
            }

            if let onToggleDetached, isWide {
                toolbarDivider
                detachedButton(onToggleDetached)
            }

            // 窄屏 / 未连接：其余入口统一收进溢出菜单，避免横向溢出
            if isNarrow || model.phase != .connected {
                overflowMenu
            }
        }
        .padding(.horizontal, 8)
        .frame(maxWidth: .infinity)
        .frame(height: 30)
        .background(TermFlowPalette.panelSubBackground)
        .overlay(alignment: .bottom) {
            Rectangle().fill(TermFlowPalette.divider).frame(height: 1)
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { barWidth = $0 }
    }

    // MARK: - 左侧会话身份

    /// 主机:端口（与 RDP 工具栏同样的 monospaced 展示）
    private var endpointText: String {
        let port = model.config.port == 0 ? 5900 : model.config.port
        return "\(model.config.host):\(String(port))"
    }

    /// 按目标系统（或已识别桌面）给出的图标
    private var platformSymbol: String {
        switch model.desktopEnvironment {
        case .macosDesktop: return "apple.logo"
        case .windowsDesktop: return "pc"
        case .linuxDesktop: return "terminal"
        default: return model.config.targetPlatform.symbol
        }
    }

    private var platformSymbolHelp: String {
        switch model.desktopEnvironment {
        case .macosDesktop: return "目标系统：macOS 桌面"
        case .windowsDesktop: return "目标系统：Windows 桌面"
        case .linuxDesktop: return "目标系统：Linux 桌面"
        default: return "目标系统未识别：可在会话编辑器中指定，或在本栏下拉里选择桌面环境"
        }
    }

    /// 主机端口 + 远端分辨率：已连接时必须能在工具栏直接看到连的是哪台机器
    private var hostSegment: some View {
        HStack(spacing: 8) {
            // 目标系统图标：让「连的是哪种桌面」在工具栏一眼可见
            Image(systemName: platformSymbol)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(TermFlowPalette.accent)
                .help(platformSymbolHelp)

            Text(endpointText)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(TermFlowPalette.textSecondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .help("当前连接：\(endpointText)")

            Text(model.resolutionText)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(TermFlowPalette.textSecondary)
                .lineLimit(1)
                .fixedSize()
                .help("远端画面分辨率")
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private var toolbarDivider: some View {
        Rectangle()
            .fill(TermFlowPalette.divider)
            .frame(width: 1, height: 14)
    }

    /// 桌面环境下拉（决定可见动作集合）
    private var environmentMenu: some View {
        Menu {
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
        } label: {
            HStack(spacing: 3) {
                Text(environment == .unknownDesktop ? "未识别（选择环境）" : environment.label)
                    .font(.system(size: 10, weight: .medium))
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.system(size: 7, weight: .bold))
            }
            .foregroundStyle(TermFlowPalette.accent)
            .padding(.horizontal, 8)
            .frame(height: 24)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(TermFlowPalette.accent.opacity(0.10))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(TermFlowPalette.accent.opacity(0.22))
            )
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(environmentHelp)
    }

    private var screenshotMenu: some View {
        Menu {
            Button("复制到剪贴板") { model.copyScreenshotToPasteboard() }
            Button("保存 PNG…") { model.saveScreenshotWithPanel() }
        } label: {
            barLabel(icon: "camera", title: isNarrow ? "" : "截图")
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .disabled(!model.canTakeScreenshot)
        .help("截取远端画面：复制到剪贴板或另存为图片")
    }

    private func detachedButton(_ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                // 与 RDP 独立窗口保持同一套图标/文案
                Image(systemName: isDetached ? "macwindow" : "macwindow.on.rectangle")
                    .font(.system(size: 9))
                Text(isDetached ? "返回工作区" : "独立窗口")
                    .font(.system(size: 11))
                    .lineLimit(1)
            }
            .foregroundStyle(TermFlowPalette.textSecondary)
            .padding(.horizontal, 8)
            .frame(height: 24)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(TermFlowPalette.accent.opacity(0.08))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(TermFlowPalette.accent.opacity(0.25))
            )
        }
        .buttonStyle(.plain)
        .clickableCursor()
        .help(isDetached
              ? "把远程桌面移回 TermFlow 主工作区标签（连接不中断）"
              : "将远程桌面移到独立窗口（原标签页移除，连接不中断）")
    }

    /// 窄屏 / 未连接时的统一溢出入口（与 RDP 的 overflowMenu 行为一致）
    private var overflowMenu: some View {
        Menu {
            if model.phase == .connected {
                Section("桌面环境") {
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

                Section("操作") {
                    ForEach(visibleMenuActions) { action in
                        Button(action.title) { perform(action) }
                    }
                    Divider()
                    Button("刷新画面") { model.refreshScreen() }
                    Button("复制截图到剪贴板") { model.copyScreenshotToPasteboard() }
                        .disabled(!model.canTakeScreenshot)
                    Button("保存截图为 PNG…") { model.saveScreenshotWithPanel() }
                        .disabled(!model.canTakeScreenshot)
                }

                Section("显示") {
                    Button(model.isPerformancePanelVisible ? "隐藏性能信息" : "显示性能信息") {
                        model.isPerformancePanelVisible.toggle()
                    }
                    Menu("远端分辨率") { resolutionMenuContent }
                    Menu("显示器布局") { screenMenuContent }
                    Menu("本地缩放") { displayModeMenuContent }
                    Menu("画质") { qualityMenuContent }
                }

                if let onToggleDetached {
                    Section {
                        Button(isDetached ? "返回工作区" : "移到独立窗口") { onToggleDetached() }
                    }
                }
            } else {
                Text(model.phase == .connecting ? "正在连接…" : "未连接")
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 11, weight: .semibold))
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("更多操作")
    }

    /// 溢出菜单里的桌面动作：窄屏收起的可执行动作
    private var visibleMenuActions: [VNCDesktopAction] {
        actions.filter { isActionAvailable($0) }
    }

    // MARK: - 文件传输（SFTP 备用入口）

    /// 关联的 SSH/SFTP 配置（用户显式选择；nil = 未关联）
    private var linkedFallback: SessionConfig? {
        model.fileFallbackResolution.session
    }

    private var sftpMenuTitle: String {
        guard model.phase == .connected else { return "文件传输" }
        if linkedFallback != nil { return "文件传输" }
        return model.fileFallbackResolution.brokenLink ? "文件传输（关联失效）" : "文件传输（未关联）"
    }

    private var sftpMenuHelp: String {
        if let session = linkedFallback {
            return "经关联的 SSH/SFTP「\(session.displayName)」传输文件；VNC 协议本身没有文件通道"
        }
        if model.fileFallbackResolution.brokenLink {
            return "已关联的 SSH/SFTP 配置不存在（可能已被删除），请重新选择"
        }
        return "VNC（RFB）没有标准文件传输通道；选择一台已有 SSH/SFTP 配置即可传输文件"
    }

    /// 顶部工具栏的文件传输入口：不再单独占一行提示条
    private var sftpMenu: some View {
        Menu {
            if let session = linkedFallback {
                Button("打开文件传输（SFTP）") { onOpenFallback?(session.id) }
                Divider()
            } else {
                Text(model.fileFallbackResolution.brokenLink
                     ? "已关联的配置不存在，请重新选择"
                     : "VNC 没有标准文件传输通道，请选择一台 SSH/SFTP 服务器")
                Divider()
            }

            if model.linkableFallbackSessions.isEmpty {
                Text("没有可用的 SSH/SFTP 配置")
            } else {
                ForEach(model.linkableFallbackSessions) { session in
                    Button {
                        model.linkFileFallbackSession(session.id)
                    } label: {
                        if session.id == model.fileFallbackSessionID {
                            Label("\(session.displayName)（\(session.host)）", systemImage: "checkmark")
                        } else {
                            Text("\(session.displayName)（\(session.host):\(String(session.port))）")
                        }
                    }
                }
            }

            Divider()
            Button("取消关联") { model.linkFileFallbackSession(nil) }
                .disabled(model.fileFallbackSessionID == nil)
        } label: {
            barLabel(icon: "folder.badge.gearshape",
                     title: isNarrow ? "" : sftpMenuTitle,
                     showsChevron: !isNarrow)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .disabled(model.phase != .connected)
        .help(sftpMenuHelp)
    }

    private static let environmentOptions: [TargetEnvironment] = [
        .unknownDesktop, .windowsDesktop, .linuxDesktop, .macosDesktop
    ]

    private var environmentHelp: String {
        var text = "桌面环境决定可见动作集合；未识别只显示跨平台通用动作"
        if let name = model.detectedDesktopName, !name.isEmpty {
            text += "。服务器桌面名：\(name)"
        }
        if environment != .unknownDesktop {
            text += model.environmentIsManual ? "（手动选择）" : "（自动识别）"
        }
        return text
    }

    private func environmentTitle(_ option: TargetEnvironment) -> String {
        switch option {
        case .windowsDesktop: return "Windows 桌面"
        case .linuxDesktop: return "Linux 桌面"
        case .macosDesktop: return "macOS 桌面"
        default: return "未识别（仅通用动作）"
        }
    }

    private func actionButton(_ action: VNCDesktopAction) -> some View {
        Button {
            perform(action)
        } label: {
            HStack(spacing: 4) {
                Image(systemName: action.symbol)
                    .font(.system(size: 9))
                Text(action.title)
                    .font(.system(size: 11))
                    .lineLimit(1)
            }
            .foregroundStyle(TermFlowPalette.textSecondary)
            .padding(.horizontal, 8)
            .frame(height: 24)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(TermFlowPalette.accent.opacity(0.08))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(TermFlowPalette.accent.opacity(0.25))
            )
        }
        .buttonStyle(.plain)
        .clickableCursor()
        .help(action.detail)
        .disabled(!isActionAvailable(action))
    }

    /// 动作子菜单（系统键 / 虚拟终端）：只在已连接时可发送
    private func actionMenu(icon: String, title: String, help: String,
                            items: [VNCDesktopAction]) -> some View {
        Menu {
            ForEach(items) { action in
                Button(action.title) { perform(action) }
                    .disabled(model.phase != .connected)
            }
        } label: {
            barLabel(icon: icon, title: title, showsChevron: true)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(help)
    }

    /// 统一的小药丸标签（与动作按钮同一套视觉）
    private func barLabel(icon: String, title: String, showsChevron: Bool = false) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon)
                .font(.system(size: 9))
            Text(title)
                .font(.system(size: 11))
                .lineLimit(1)
            if showsChevron {
                Image(systemName: "chevron.down")
                    .font(.system(size: 7, weight: .bold))
            }
        }
        .foregroundStyle(TermFlowPalette.textSecondary)
        .padding(.horizontal, 8)
        .frame(height: 24)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(TermFlowPalette.accent.opacity(0.08))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(TermFlowPalette.accent.opacity(0.25))
        )
    }

    private func smallButton(icon: String, title: String, help: String,
                             enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            barLabel(icon: icon, title: title)
        }
        .buttonStyle(.plain)
        .clickableCursor()
        .help(help)
        .disabled(!enabled)
    }

    /// 全屏任何状态可用（客户端窗口行为）；按键动作需已连接
    private func isActionAvailable(_ action: VNCDesktopAction) -> Bool {
        switch action.kind {
        case .toggleFullScreen:
            return true
        case .keyChord:
            return model.phase == .connected
        }
    }

    private func perform(_ action: VNCDesktopAction) {
        switch action.kind {
        case .toggleFullScreen:
            (onToggleFullScreen ?? model.toggleFullScreenHandler)?()
        case .keyChord:
            guard model.phase == .connected else { return }
            VNCActionExecutor.perform(action, sender: model) { [onToggleFullScreen] in
                (onToggleFullScreen ?? model.toggleFullScreenHandler)?()
            }
        }
    }

    // MARK: - 连接状态（原底部状态栏）

    private var statusText: String {
        switch model.phase {
        case .connecting: return "连接中…"
        case .connected: return "已连接"
        case .failed: return "连接失败"
        case .disconnected: return "已断开"
        }
    }

    private var statusColor: SwiftUI.Color {
        switch model.phase {
        case .connected: return TermFlowPalette.statusOK
        case .connecting: return TermFlowPalette.statusWarn
        case .failed: return TermFlowPalette.statusError
        case .disconnected: return TermFlowPalette.textTertiary
        }
    }

    private var statusSegment: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(statusColor)
                .frame(width: 6, height: 6)
            Text(statusText)
                .font(.system(size: 10))
                .foregroundStyle(TermFlowPalette.textSecondary)
                .lineLimit(1)
            if let notice = model.autoReconnectNotice {
                Text("· \(notice)")
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.statusWarn)
                    .lineLimit(1)
                Button("取消重连") { model.stopAutoReconnect() }
                    .buttonStyle(.borderless)
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.accent)
                    .clickableCursor()
            } else if let notice = model.actionNotice {
                Text("· \(notice)")
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: 240, alignment: .leading)
        .help(statusHelp)
    }

    private var statusHelp: String {
        "\(model.config.host):\(String(model.config.port == 0 ? 5900 : model.config.port))"
            + " · \(model.resolutionText) · \(model.displayModeLabel) · \(model.qualityLabel)"
    }

    // MARK: - 会话信息（分辨率 / 显示器 / 缩放 / 画质）

    /// 顶部工具栏的会话信息入口：连接信息（主机、分辨率、显示器、缩放、画质）都在这里，
    /// 不再占用画面底部的状态栏高度。
    private var sessionInfoMenu: some View {
        Menu {
            Text("\(model.config.host):\(String(model.config.port == 0 ? 5900 : model.config.port))")
            Text("远端分辨率：\(model.resolutionText)")
            Text("显示器：\(model.screenMenuTitle)")
            Text("本地缩放：\(model.displayModeLabel)")
            Text("画质：\(model.qualityLabel)")
            if model.autoReconnectNotice != nil {
                Divider()
                Button("取消自动重连") { model.stopAutoReconnect() }
            }
            Divider()
            Menu("远端分辨率") { resolutionMenuContent }
            Menu("显示器布局") { screenMenuContent }
            Menu("本地缩放") { displayModeMenuContent }
            Menu("画质") { qualityMenuContent }
            Divider()
            Button(model.isPerformancePanelVisible ? "隐藏性能信息" : "显示性能信息") {
                model.isPerformancePanelVisible.toggle()
            }
        } label: {
            barLabel(icon: "info.circle", title: model.resolutionText, showsChevron: true)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("连接信息与显示设置")
    }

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
