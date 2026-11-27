import SwiftUI
import AppKit

/// RDP 工作区标签页（Phase 2）：中央区远程桌面 + 底部状态条。
///
/// 结构与 SFTPBrowserView（.files Tab）同模式：由 TerminalWorkspaceView 的
/// 内容分支承载；生命周期由 appState.openTabs 驱动（关闭 Tab → engine.close）。
///
/// v0.28.39：
/// - 首次自适应——`.preparing` 态先显示连接界面并测量**实际工作区尺寸**，
///   由会话以该尺寸发起连接（不再用主屏估算值先连、再等动态分辨率收敛）；
/// - 连接过程展示——真实 FreeRDP 事件驱动的阶段列表 + 日志（RDPConnectingView）；
/// - 独立窗口 ↔ 工作区——同一 RDPNativeSession/引擎，仅改变视图宿主。
struct RDPWorkspaceView: View {
    @ObservedObject var session: RDPNativeSession
    @EnvironmentObject private var appState: AppState
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow
    @Environment(\.displayScale) private var displayScale
    @State private var showDisconnectConfirm = false
    @State private var lastLayoutSize: CGSize = .zero
    /// v0.28.40：远程文件进入剪贴板的临时提示（8 秒后自动消失）
    @State private var fileClipNotice: String?
    @State private var fileClipNoticeTask: Task<Void, Never>?
    /// v0.28.41：本地文件已复制 / 本地 → 远程传输进度
    @State private var fileTransferText: String?
    @State private var fileTransferFraction: Double?
    @State private var fileTransferTask: Task<Void, Never>?
    // v0.28.38：RDP 显示设置（缩放档/画面模式）——状态栏菜单读写并驱动重算
    @ObservedObject private var settings = TerminalSettings.shared

    /// 独立窗口上下文：返回工作区（由 RDPStandaloneWindow 注入）
    var onReturnToWorkspace: (() -> Void)? = nil
    /// 独立窗口关闭句柄：SwiftUI dismissWindow 在部分窗口场景不生效时，
    /// 由宿主直接关闭 NSWindow（v0.28.64 修复「断开连接点击无反应」）
    var onDisconnectWindow: (() -> Void)? = nil

    var body: some View {
        VStack(spacing: 0) {
            // 中央区：连接过程 / 远程画面 / 终态卡片
            ZStack {
                content
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.black)
            // v0.28.39：测量 RDP 内容区实际尺寸（与远程桌面视图同槽位）——
            // 首次连接前用它作为远端分辨率，避免「先错后跳」
            .background(layoutReporter)

            statusBar
        }
        .onDisappear {
            // 仅当标签确实已关闭（不在 openTabs / 不是拖出状态）才收尾：
            // 切换标签、拖出/返回窗口切换只是视图宿主变化，不得打断连接。
            guard !session.isDetached else { return }
            let stillOpen = appState.openTabs.contains { $0.id == session.id }
            guard !stillOpen else { return }
            switch session.phase {
            case .preparing, .connecting, .connected: session.close()
            case .disconnected, .failed: break
            }
        }
        // 图层冲突专项诊断（TERMFLOW_RDP_LAYERDUMP=1）：连接稳定后自动 dump
        // 整窗 NSView/CALayer 层级 + 自截图全窗 PNG 到 ~/Desktop/termflow-rdp-dump/
        //（同 tag 幂等；延时 3s 等首帧与玻璃效果渲染稳定）
        .onChange(of: session.phase) { _, phase in
            if phase == RDPNativeEngine.Phase.connected {
                RDPViewHierarchyDiagnostics.dumpWindowHierarchyOnce(tag: "connected")
            }
            // 连接断了：还在飞的 RDP 文件传输按中断记账（可重试），不能静默消失
            switch phase {
            case .disconnected, .failed:
                RDPTransferAdapter.shared.connectionClosed()
            case .preparing, .connecting, .connected:
                break
            }
        }
        .onChange(of: displayScale) { _, _ in
            // 首次连接前窗口换屏（backingScale 变化）→ 以新倍率重算初始尺寸
            reportLayout(lastLayoutSize)
        }
        // v0.28.40：远程复制文件 → 状态条临时提示（内容在粘贴时才传输，不伪造进度）
        // v0.28.41：本地复制文件 → 即时提示；远程粘贴时展示按字节累计的真实进度
        .task {
            // P8-G：文件剪贴板同时适配进统一的传输中心（协议 = RDP）。
            // 远程→本机方向没有逐字节回调，不登记带进度的任务（见适配器注释）。
            let adapter = RDPTransferAdapter.shared
            let connectionID = session.config.id
            let connectionLabel = session.config.displayName
            session.engine.onFileClipboardAvailable = { count in
                adapter.remoteFilesAvailable(count: count)
                fileClipNoticeTask?.cancel()
                // 远程 → 本机：CLIPRDR 只在粘贴时按块拉取，引擎没有逐字节回调，
                // 因此只如实说「就绪」，不给百分比（§6.2：无可靠状态回调就不伪造进度）
                fileClipNotice = "远程 \(count) 项文件已在粘贴板 · 粘贴后按需下载（无进度显示）"
                fileClipNoticeTask = Task {
                    try? await Task.sleep(for: .seconds(8))
                    guard !Task.isCancelled else { return }
                    await MainActor.run { fileClipNotice = nil }
                }
            }
            session.engine.onLocalFilesCopied = { count, totalBytes in
                adapter.localFilesAnnounced(count: count, totalBytes: totalBytes,
                                            connectionID: connectionID,
                                            connectionLabel: connectionLabel)
                fileTransferTask?.cancel()
                fileTransferFraction = nil
                let size = totalBytes > 0 ? "（\(byteText(totalBytes))）" : ""
                fileTransferText = "已复制 \(count) 项\(size) · 在远程粘贴时发送"
                fileTransferTask = Task {
                    try? await Task.sleep(for: .seconds(6))
                    guard !Task.isCancelled else { return }
                    await MainActor.run {
                        fileTransferText = nil
                        fileTransferFraction = nil
                    }
                }
            }
            session.engine.onFileTransferProgress = { sent, total in
                guard total > 0 else { return }
                adapter.uploadProgress(sent: sent, total: total)
                fileTransferTask?.cancel()
                let fraction = min(1, Double(sent) / Double(total))
                if sent >= total {
                    fileTransferText = "文件已发送（\(byteText(total))）"
                    fileTransferFraction = 1
                    fileTransferTask = Task {
                        try? await Task.sleep(for: .seconds(3))
                        guard !Task.isCancelled else { return }
                        await MainActor.run {
                            fileTransferText = nil
                            fileTransferFraction = nil
                        }
                    }
                } else {
                    fileTransferText =
                        "发送文件 \(Int(fraction * 100))% · \(byteText(sent)) / \(byteText(total))"
                    fileTransferFraction = fraction
                }
            }
        }
        // 断开确认挂在根视图：按钮所在状态条是条件分支，挂在按钮上时
        // macOS 可能不弹出确认框（点击「断开」看起来无反应）
        .alert("断开与 \(session.config.host) 的连接？", isPresented: $showDisconnectConfirm) {
            Button("断开", role: .destructive) {
                closeCurrentTab()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("远程桌面会话将立即结束。")
        }
    }

    // MARK: 中央区内容

    @ViewBuilder
    private var content: some View {
        switch session.phase {
        case .preparing, .connecting:
            RDPConnectingView(
                session: session,
                onCancel: { closeCurrentTab() },
                onRetry: { session.reconnect() },
                onCloseFailure: { closeCurrentTab() }
            )
        case .connected:
            ZStack(alignment: .top) {
                RDPMetalRepresentable(engine: session.engine)
                    .id(session.id)
                if session.engine.stage != .ready {
                    syncingPill
                }
            }
        case .disconnected:
            stateCard(icon: "arrow.down.circle", title: "连接已断开", tint: .secondary)
        case .failed(let message):
            stateCard(icon: "exclamationmark.triangle.fill", title: "连接失败",
                      detail: message, tint: .red)
        }
    }

    /// 已连接但首帧未到（PostConnect → 首帧之间的真实过渡，不伪造完成）
    private var syncingPill: some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text("正在同步远程画面…")
                .font(.system(size: 11))
                .foregroundStyle(TermFlowPalette.textSecondary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(TermFlowPalette.panelBackground.opacity(0.92))
        .clipShape(Capsule())
        .overlay(Capsule().strokeBorder(TermFlowPalette.divider))
        .padding(.top, 12)
        .allowsHitTesting(false)
    }

    /// 布局测量（不影响布局：作为 background 参与，尺寸 = 内容槽位）
    private var layoutReporter: some View {
        GeometryReader { proxy in
            Color.clear
                .onAppear { reportLayout(proxy.size) }
                .onChange(of: proxy.size) { _, size in reportLayout(size) }
        }
    }

    /// 文件大小展示（与 Finder 一致的文件计数风格）
    private func byteText(_ bytes: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(min(bytes, UInt64(Int64.max))),
                                  countStyle: .file)
    }

    /// 首次连接前上报实际工作区尺寸（逻辑点）→ 会话按 backing 像素启动引擎。
    ///
    /// 产品要求：无论 RDP 在独立窗口还是嵌入工作区，窗口尺寸变化都要自动
    /// 调整远端分辨率。C 侧 500ms 去抖 + 尺寸/缩放去重保证拖动期间只发最后
    /// 一次；状态条「应用窗口尺寸」保留为手动兜底。
    private func reportLayout(_ size: CGSize) {
        lastLayoutSize = size
        guard size.width > 50, size.height > 50 else { return }
        let option = RDPGeometryMath.UIScaleOption(rawValue: settings.rdpUIScalePercent) ?? .auto
        let target = RDPGeometryMath.remoteTarget(logical: size,
                                                  backingScale: displayScale,
                                                  option: option)
        switch session.phase {
        case .preparing:
            // 首次有效布局：以实际工作区尺寸 + 当前缩放档发起连接
            session.startIfNeeded(remoteSize: target.size,
                                  uiScalePercent: target.desktopScaleFactor)
        case .connecting, .connected:
            // 已连接/连接中跟随布局；C 层负责 500ms 去抖与重复请求抑制
            if session.hasStartedEngine {
                session.engine.requestResize(target.size,
                                             uiScalePercent: target.desktopScaleFactor)
            }
        default:
            break
        }
    }

    /// 用户显式触发：把当前窗口尺寸/缩放档应用到远端桌面。
    /// 这是连接建立后唯一允许修改远端分辨率的入口。
    private func applyRemoteResolutionNow() {
        guard session.phase == .connected || session.phase == .connecting,
              lastLayoutSize.width > 50, lastLayoutSize.height > 50 else { return }
        let option = RDPGeometryMath.UIScaleOption(rawValue: settings.rdpUIScalePercent) ?? .auto
        let target = RDPGeometryMath.remoteTarget(logical: lastLayoutSize,
                                                  backingScale: displayScale,
                                                  option: option)
        // 手动兜底：允许相同目标重试（force 跳过 C 层 lastSent 去重）
        session.engine.requestResize(target.size,
                                     uiScalePercent: target.desktopScaleFactor,
                                     force: true)
    }

    private func closeCurrentTab() {
        if let onDisconnectWindow {
            onDisconnectWindow()
            return
        }
        if session.isDetached {
            appState.closeDetachedRDPSession(session)
            dismissWindow(id: "rdp-window", value: session.id)
        } else {
            appState.closeTab(id: session.id)
        }
    }

    /// 独立窗口的断开确认：用 AppKit NSAlert（SwiftUI alert 在部分窗口宿主下
    /// 不呈现，表现为点击按钮无反应）；确认后直接关闭宿主窗口。
    private func confirmDisconnectInWindow() {
        let alert = NSAlert()
        alert.messageText = "断开与 \(session.config.host) 的连接？"
        alert.informativeText = "远程桌面会话将立即结束。"
        alert.alertStyle = .warning
        alert.addButton(withTitle: "断开")
        alert.addButton(withTitle: "取消")
        if alert.runModal() == .alertFirstButtonReturn {
            closeCurrentTab()
        }
    }

    // MARK: 状态卡

    private func stateCard(icon: String, title: String, detail: String? = nil,
                           tint: Color) -> some View {
        VStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 36))
                .foregroundStyle(tint)
            Text(title)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(TermFlowPalette.textPrimary)
            if let detail {
                Text(detail)
                    .font(.system(size: 12))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                    .multilineTextAlignment(.center)
            }
            TermFlowPrimaryButton("重新连接") { session.reconnect() }
        }
        .padding(40)
    }

    // MARK: 底部状态条

    private var statusBar: some View {
        HStack(spacing: 12) {
            Circle()
                .fill(statusColor)
                .frame(width: 7, height: 7)
            Text(statusText)
                .font(.system(size: 11))
                .foregroundStyle(TermFlowPalette.textSecondary)
            if session.phase == .connected {
                Text("·")
                    .foregroundStyle(TermFlowPalette.textTertiary)
                Text("\(Int(session.engine.desktopSize.width))×\(Int(session.engine.desktopSize.height))")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                // 远端分辨率只能由用户显式触发（本地窗口缩放不自动改远端）
                Button {
                    applyRemoteResolutionNow()
                } label: {
                    Label("应用窗口尺寸", systemImage: "rectangle.dashed")
                        .font(.system(size: 11))
                }
                .buttonStyle(.borderless).clickableCursor()
                .fixedSize()
                .foregroundStyle(TermFlowPalette.textSecondary)
                .help("把当前窗口尺寸/缩放档应用到远端桌面；本地拖动窗口本身不会修改远端分辨率")
                // v0.28.38：Windows UI 缩放档（菜单标题=用户选择；后随文本=远端实际生效，
                // 二者必须区分展示——用户批复二.4）。选择后由用户动作显式下发。
                Menu {
                    Button("自动（当前显示器 Retina 倍率）") {
                        settings.rdpUIScalePercent = RDPGeometryMath.UIScaleOption.auto.rawValue
                        applyRemoteResolutionNow()
                    }
                    Divider()
                    ForEach([125, 150, 175, 200], id: \.self) { percent in
                        Button("\(percent)%") {
                            settings.rdpUIScalePercent = percent
                            applyRemoteResolutionNow()
                        }
                    }
                } label: {
                    Label(uiScaleMenuLabel, systemImage: "arrow.up.left.and.arrow.down.right")
                        .font(.system(size: 11))
                }
                .menuIndicator(.hidden).clickableCursor()
                .fixedSize()
                .foregroundStyle(TermFlowPalette.textSecondary)
                .help("Windows UI 缩放（经 Display Control 下发）。自动 = 当前显示器 Retina 倍率（2x 屏即 200%）；选择后立即显式应用")
                Text(uiScaleEffectiveText)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(session.engine.uiScaleRequestPending != nil
                                     ? Color.orange : TermFlowPalette.textTertiary)
                    .help("远端实际生效状态：服务器应用布局（画面重建）后确认为已生效；持续待确认表明远端可能不支持动态 DPI——可在 Windows 显示设置中手动调整。不伪造生效状态。")
                // v0.28.38：画面缩放模式（纯本地呈现，不触碰远程分辨率）
                Menu {
                    ForEach(RDPGeometryMath.ZoomMode.allCases) { mode in
                        Button(mode.label) { settings.rdpZoomMode = mode.rawValue }
                    }
                } label: {
                    Label("画面 \(zoomMenuShortLabel)", systemImage: "rectangle.expand.vertical")
                        .font(.system(size: 11))
                }
                .menuIndicator(.hidden).clickableCursor()
                .fixedSize()
                .foregroundStyle(TermFlowPalette.textSecondary)
                .help("本地画面缩放模式：Fit 保持比例完整显示 / Fill 填满裁切 / 100% 原始像素。只影响本地呈现，不修改远程分辨率。")
                Button {
                    session.engine.sendCtrlAltDelete()
                } label: {
                    Label("Ctrl+Alt+Del", systemImage: "power")
                        .font(.system(size: 11))
                }
                .buttonStyle(.borderless).clickableCursor()
                .fixedSize()
                .foregroundStyle(TermFlowPalette.textSecondary)
                .help("向远端发送 Ctrl+Alt+Delete（Secure Attention Sequence）")
            }
            Spacer()
            // v0.28.41：本地 → 远程文件传输进度（真实字节累计，非模拟）
            if let fileTransferText {
                HStack(spacing: 6) {
                    if let fileTransferFraction {
                        ProgressView(value: fileTransferFraction)
                            .progressViewStyle(.linear)
                            .tint(.orange)
                            .frame(width: 64)
                    } else {
                        Image(systemName: "doc.on.clipboard")
                            .font(.system(size: 10))
                            .foregroundStyle(Color.orange)
                    }
                    Text(fileTransferText)
                        .font(.system(size: 10))
                        .foregroundStyle(Color.orange)
                        .lineLimit(1)
                }
                .transition(.opacity)
                .help("RDP 文件剪贴板复制只传元数据；远程粘贴时按块传输内容，进度按已发送字节统计")
            }
            // v0.28.40：文件剪贴板提示（仅真实事件触发，8 秒淡出）
            if let fileClipNotice {
                Label(fileClipNotice, systemImage: "doc.on.clipboard")
                    .font(.system(size: 10))
                    .foregroundStyle(Color.orange)
                    .transition(.opacity)
                    .help("文件列表已就绪；内容在粘贴时按块传输。FreeRDP 不提供逐字节回调，因此这里不显示百分比，也不提供「取消」——那会变成假按钮。大文件粘贴时会有等待。")
            }
            // v0.28.39：窗口宿主切换（同一会话/引擎，不重连）
            if session.isDetached {
                Button {
                    onReturnToWorkspace?()
                } label: {
                    Label("返回工作区", systemImage: "macwindow")
                        .font(.system(size: 11))
                }
                .buttonStyle(.borderless).clickableCursor()
                .foregroundStyle(TermFlowPalette.textSecondary)
                .help("把远程桌面移回 TermFlow 主工作区标签（连接不中断）")
            } else if session.phase == .connected {
                Button {
                    appState.detachRDPSession(session)
                    openWindow(id: "rdp-window", value: session.id)
                } label: {
                    Label("独立窗口", systemImage: "macwindow.on.rectangle")
                        .font(.system(size: 11))
                }
                .buttonStyle(.borderless).clickableCursor()
                .foregroundStyle(TermFlowPalette.textSecondary)
                .help("将远程桌面移到独立窗口（原标签页移除，连接不中断）")
            }
            if session.phase == .connected || session.phase == .connecting {
                Button {
                    if onDisconnectWindow != nil {
                        confirmDisconnectInWindow()
                    } else {
                        showDisconnectConfirm = true
                    }
                } label: {
                    Label(session.isDetached ? "断开连接" : "断开", systemImage: "xmark.circle")
                        .font(.system(size: 11))
                }
                .buttonStyle(.borderless).clickableCursor()
                .foregroundStyle(TermFlowPalette.textSecondary)
                .help("断开远程桌面连接")
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 28)
        .background(TermFlowPalette.bottomBarBackground)
        .overlay(alignment: .top) {
            Rectangle().fill(TermFlowPalette.divider).frame(height: 1)
        }
    }

    private var statusColor: Color {
        switch session.phase {
        case .preparing: return .orange
        case .connecting: return .orange
        case .connected: return .green
        case .disconnected: return .secondary
        case .failed: return .red
        }
    }

    private var statusText: String {
        switch session.phase {
        case .preparing: return "准备连接"
        case .connecting: return session.engine.stage.title
        case .connected:
            return session.engine.stage == .ready ? "已连接" : "已连接 · 同步画面"
        case .disconnected: return "已断开"
        case .failed: return "连接失败"
        }
    }

    // MARK: v0.28.38 缩放菜单文案（选择 vs 实际生效分开展示）

    /// 菜单标题：用户选择的档位
    private var uiScaleMenuLabel: String {
        let option = RDPGeometryMath.UIScaleOption(rawValue: settings.rdpUIScalePercent) ?? .auto
        return "缩放\(option.label)"
    }

    /// 后随文本：远端实际生效状态（待确认/已生效——如实展示，不假装成功）
    private var uiScaleEffectiveText: String {
        if let pending = session.engine.uiScaleRequestPending {
            return "已请求\(pending)%·待远端确认"
        }
        return "远端\(session.engine.uiScaleEffective)%已生效"
    }

    private var zoomMenuShortLabel: String {
        (RDPGeometryMath.ZoomMode(rawValue: settings.rdpZoomMode) ?? .fit).shortLabel
    }
}

/// RDPMetalView 的 SwiftUI 包装（接受键盘焦点 → 远程键鼠直发）
struct RDPMetalRepresentable: NSViewRepresentable {
    let engine: RDPNativeEngine
    // v0.28.38：设置变更（缩放档/画面模式）→ SwiftUI 重渲染 → updateNSView 同步
    @ObservedObject private var settings = TerminalSettings.shared

    func makeNSView(context: Context) -> RDPMetalView {
        let view = RDPMetalView(engine: engine)
        view.applyZoomMode(RDPGeometryMath.ZoomMode(rawValue: settings.rdpZoomMode) ?? .fit)
        return view
    }

    func updateNSView(_ view: RDPMetalView, context: Context) {
        // 画面模式即时切换（无新帧也重绘）；缩放档/设置变化后按当前窗口重算远端目标
        view.applyZoomMode(RDPGeometryMath.ZoomMode(rawValue: settings.rdpZoomMode) ?? .fit)
        view.refreshRemoteResolution()
    }
}

/// RDP 独立窗口（Phase 4）：拖出的远程桌面——RDPWorkspaceView 复用（状态卡/
/// 状态条/键盘/剪贴板同一路径）。
///
/// v0.28.39：窗口切换为**视图宿主变化**——同一 RDPNativeSession/引擎（不重连）。
/// - 关闭独立窗口（红绿灯/⌘W）→ 会话归还工作区标签，连接不中断；
/// - 真正断开走状态条「断开连接」（确认后关闭窗口）；
/// - App 退出时由 AppState 统一收尾（不归还）。
struct RDPStandaloneWindow: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismissWindow) private var dismissWindow
    /// 外观跟随设置（与主工作台一致：跟随系统/深色/浅色）
    @ObservedObject private var settings = TerminalSettings.shared
    let sessionID: UUID?
    @State private var session: RDPNativeSession?
    @State private var hostWindow: NSWindow?

    var body: some View {
        VStack(spacing: 0) {
            // v0.28.75：独立窗口显式标题栏——给红绿灯应用底色，
            // 避免其直接叠在远程画面上（对比度不足、与页面混淆）
            HStack(spacing: 8) {
                sessionBadge
                Spacer(minLength: 8)
            }
            .frame(height: 38)
            .background(TermFlowPalette.panelBackground)
            .overlay(alignment: .bottom) {
                Rectangle()
                    .fill(TermFlowPalette.divider)
                    .frame(height: 1)
            }

            Group {
                if let session {
                    RDPWorkspaceView(
                        session: session,
                        onReturnToWorkspace: {
                            appState.attachRDPSessionToWorkspace(session)
                            dismissWindow(id: "rdp-window", value: session.id)
                        },
                        onDisconnectWindow: {
                            appState.closeDetachedRDPSession(session)
                            hostWindow?.close()
                        }
                    )
                } else {
                    VStack(spacing: 10) {
                        Image(systemName: "exclamationmark.triangle")
                            .font(.system(size: 28, weight: .light))
                            .foregroundStyle(TermFlowPalette.textTertiary)
                        Text("远程桌面会话已结束（窗口不支持跨启动恢复）")
                            .font(.system(size: 12))
                            .foregroundStyle(TermFlowPalette.textSecondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(TermFlowPalette.windowBackground)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: 800, minHeight: 520)
        .ignoresSafeArea()
        .preferredColorScheme(settings.colorScheme)
        .background(WindowCapture { hostWindow = $0 })
        .task(id: sessionID) { load() }
        .onDisappear {
            guard let session else { return }
            appState.unregisterDetachedWindow(sessionID: session.id)
            if appState.isTerminating {
                appState.closeDetachedRDPSession(session)
                return
            }
            if session.isDetached {
                // 关闭独立窗口 = 归还工作区（不中断连接）；真正断开走「断开连接」
                appState.attachRDPSessionToWorkspace(session)
            } else if appState.rdpDetachedSessions[session.id] != nil {
                appState.closeDetachedRDPSession(session)
            }
        }
    }

    /// 红绿灯旁的会话名（84pt 让位区与 SFTP 窗口一致）
    private var sessionBadge: some View {
        HStack(spacing: 6) {
            Image(systemName: "display")
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(TermFlowPalette.accent)
            Text(session?.config.displayName ?? "远程桌面")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(TermFlowPalette.textPrimary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .padding(.horizontal, 9)
        .frame(height: 24)
        .background(
            Capsule(style: .continuous)
                .fill(TermFlowPalette.panelBackground.opacity(0.92))
        )
        .overlay(
            Capsule(style: .continuous)
                .strokeBorder(TermFlowPalette.divider)
        )
        .padding(.leading, 84)
    }

    private func load() {
        guard let sessionID, let s = appState.rdpDetachedSessions[sessionID] else { return }
        session = s
        // 登记窗口关闭句柄：会话返回工作区/终止时由 AppState 收起本窗口
        appState.registerDetachedWindow(sessionID: s.id) { [dismissWindow] in
            dismissWindow(id: "rdp-window", value: s.id)
        }
    }
}

/// 捕获 SwiftUI 窗口宿主（独立 RDP 窗口直接 close 用，绕过 dismissWindow 的
/// 场景匹配问题）。
private struct WindowCapture: NSViewRepresentable {
    let onWindow: (NSWindow?) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async { onWindow(view.window) }
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        DispatchQueue.main.async { onWindow(view.window) }
    }
}