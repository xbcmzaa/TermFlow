import SwiftUI
import AppKit
import Combine
import Darwin

/// RDP 工作区标签页（Phase 2）：中央区远程桌面 + 底部状态条。
///
/// 结构与 SFTPBrowserView（.files Tab）同模式：由 TerminalWorkspaceView 的
/// 内容分支承载；生命周期由 appState.openTabs 驱动（关闭 Tab → engine.close）。
///
/// v0.28.39：
/// - 首次自适应——`.preparing` 态先显示连接界面并测量**实际工作区尺寸**，
///   由会话以该尺寸发起连接（不再用主屏估算值先连、再等动态分辨率收敛）；
/// - 连接过程展示——真实 RDP 引擎事件驱动的阶段列表 + 日志（RDPConnectingView）；
/// - 独立窗口 ↔ 工作区——同一 RDPNativeSession/引擎，仅改变视图宿主。
struct RDPWorkspaceView: View {
    @ObservedObject var session: RDPNativeSession
    @EnvironmentObject private var appState: AppState
    @Environment(\.displayScale) private var displayScale
    @State private var showDisconnectConfirm = false
    @State private var lastLayoutSize: CGSize = .zero
    /// v0.28.40：远程文件进入剪贴板的临时提示（8 秒后自动消失）
    @State private var fileClipNotice: String?
    @State private var fileClipNoticeTask: Task<Void, Never>?
    /// v0.28.41：本地文件已复制 / 上传与下载的真实进度
    @State private var fileTransferText: String?
    @State private var fileTransferFraction: Double?
    @State private var fileTransferTask: Task<Void, Never>?
    /// 当前传输方向与是否可取消（取消按钮只在真实传输中存在）
    @State private var fileTransferDirection: RDPFileTransferEvent.Direction?
    @State private var fileTransferActive = false
    // v0.28.38：RDP 显示设置（缩放档/画面模式）——工具栏菜单读写并驱动重算
    @ObservedObject private var settings = TerminalSettings.shared
    /// 显示设置面板（对齐用户截图：模式/分辨率/Retina/多显示器）
    @State private var showDisplayPanel = false
    @State private var customWidthText = ""
    @State private var customHeightText = ""
    /// 分辨率滑轨当前停留的预设档位（拖动时只回显，松手/键盘调节后下发）
    @State private var resolutionSliderIndex: Double = 0
    // 顶部工具栏弹出面板（遥测 / 共享文件夹 / 剪贴板 / 设置 / 发送按键）
    @State private var showTelemetryPanel = false
    @State private var showDrivePanel = false
    @State private var showAudioPanel = false
    @State private var showClipboardPanel = false
    /// 调用本机 Windows App 的反馈 / 未安装提示
    @State private var windowsAppNotice: String?
    @State private var showWindowsAppMissing = false
    @State private var showSettingsPanel = false
    @State private var showSendKeysPanel = false
    /// 宿主 NSWindow（全屏切换与通知过滤）
    @State private var hostWindow: NSWindow?
    @State private var isFullscreen = false
    /// 沉浸全屏：鼠标移到窗口顶边时唤出「退出全屏」按钮（不常驻）
    @State private var showsFullscreenExitAffordance = false
    /// 剪贴板操作反馈（真实结果，不伪造成功）
    @State private var clipboardActionNotice: String?
    /// 当前连接的实际 IP（配置为域名时解析一次；不展示主机名占位）
    @State private var remoteIPAddress: String?
    /// 本次面板内新增的共享目录（立即回显；落盘后重连生效）
    @State private var driveSharesOverride: [RDPDriveShare]?
    @State private var driveActionNotice: String?
    /// 已保存但需重连才能挂载/卸载的变更
    @State private var driveNeedsReconnect = false

    // MARK: RDP 读屏问 AI
    /// 框选进行中（截图本身只作为下一轮上下文送入右侧 AI 面板，不单独浮层展示）
    @State private var isSelectingVisionRegion = false
    @State private var visionCaptureNotice: String?

    /// 工具栏图标保持单色；只在异常状态着色，避免与设计稿的 macOS 观感混杂。
    private var audioStatusColor: Color {
        switch session.engine.audioState {
        case .connected, .waiting: return TermFlowPalette.textSecondary
        case .unavailable: return TermFlowPalette.statusError
        case .disabled: return TermFlowPalette.textTertiary
        }
    }

    private var driveStatusColor: Color {
        switch session.engine.driveState {
        case .mapped, .none, .disconnected: return TermFlowPalette.textSecondary
        case .pending: return TermFlowPalette.statusWarn
        case .failed: return TermFlowPalette.statusError
        }
    }

    /// 音频状态条是否占位（会话结束后隐藏，避免残留「等待通道」）
    private var showsAudioStatus: Bool {
        guard session.engine.audioEnabled else { return false }
        switch session.phase {
        case .preparing, .connecting, .connected: return true
        case .disconnected, .failed: return false
        }
    }

    /// 驱动器短标签（完整共享名/路径在 help 中）
    private var driveShortLabel: String {
        let count = session.engine.driveShares.count
        let base: String
        switch session.engine.driveState {
        case .mapped: base = "共享"
        case .pending: base = "共享…"
        case .failed: base = "共享失败"
        case .disconnected: base = "共享已卸载"
        case .none: base = "共享"
        }
        return count > 1 ? "\(base) \(count)" : base
    }

    var body: some View {
        VStack(spacing: 0) {
            // 工具栏置顶（对齐用户截图）；状态与按钮均绑定真实会话状态。
            // 沉浸全屏时整条工具栏隐藏，只留远端画面（Esc / 顶边按钮退出）。
            if !isFullscreen {
                sessionToolbar
            }

            // 中央区：连接过程 / 远程画面 / 终态卡片
            ZStack {
                content
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.black)
            // v0.28.39：测量 RDP 内容区实际尺寸（与远程桌面视图同槽位）——
            // 首次连接前用它作为远端分辨率，避免「先错后跳」
            .background(layoutReporter)
        }
        .background(RDPHostWindowReader { hostWindow = $0 })
        // 沉浸全屏：顶边唤出退出按钮；Esc 直接退出（本地事件监视，不夺第一响应者）
        .overlay(alignment: .top) {
            if isFullscreen, showsFullscreenExitAffordance {
                fullscreenExitAffordance
            }
        }
        .background(RDPFullscreenInputMonitor(
            isActive: isFullscreen,
            onEscape: { exitFullscreen() },
            onTopEdgeHover: { showsFullscreenExitAffordance = $0 }
        ))
        .onDisappear {
            // 仅当标签确实已关闭才收尾：切标签只是视图宿主变化，不得打断连接。
            let stillOpen = appState.openTabs.contains { $0.id == session.id }
            guard !stillOpen else { return }
            // 全屏中关闭视图：先恢复工作区侧栏，避免留下被收起的布局
            if isFullscreen { announceFullscreen(false) }
            switch session.phase {
            case .preparing, .connecting, .connected: session.close()
            case .disconnected, .failed: break
            }
        }
        // 全屏状态只由宿主窗口的真实通知驱动（绿灯/Esc 退出同样能恢复侧栏）
        .onReceive(NotificationCenter.default.publisher(
            for: NSWindow.didEnterFullScreenNotification)) { note in
            guard let window = note.object as? NSWindow, window === hostWindow else { return }
            announceFullscreen(true)
        }
        .onReceive(NotificationCenter.default.publisher(
            for: NSWindow.didExitFullScreenNotification)) { note in
            guard let window = note.object as? NSWindow, window === hostWindow else { return }
            announceFullscreen(false)
        }
        // 图层冲突专项诊断（TERMFLOW_RDP_LAYERDUMP=1）：连接稳定后自动 dump
        // 整窗 NSView/CALayer 层级 + 自截图全窗 PNG 到 ~/Desktop/termflow-rdp-dump/
        //（同 tag 幂等；延时 3s 等首帧与玻璃效果渲染稳定）
        .onChange(of: session.phase) { _, phase in
            if phase == RDPSessionTypes.Phase.connected {
                RDPViewHierarchyDiagnostics.dumpWindowHierarchyOnce(tag: "connected")
                // 固定分辨率模式：连接建立后按设置显式下发（不依赖窗口布局）
                applyFixedResolutionIfNeeded()
            }
            // 连接断了：还在飞的 RDP 文件传输按中断记账（可重试），不能静默消失；
            // 顶部进度 / 提示也必须立刻清空，不能残留在状态条上。
            switch phase {
            case .disconnected, .failed:
                RDPTransferAdapter.shared.connectionClosed()
                RDPTransferAdapter.shared.onCancelRequested = nil
                clearTransferNotices()
            case .preparing, .connecting:
                clearTransferNotices()
            case .connected:
                break
            }
        }
        .onAppear {
            // 恢复上次的显示模式：固定分辨率/本地画面模式不跟随窗口布局
            syncAutoResolutionFlag()
            applyFixedResolutionIfNeeded()
            // 只读/剪贴板同步开关同样按持久化设置恢复
            session.engine.isInputEnabled = !settings.rdpReadOnly
            session.engine.isClipboardSyncEnabled = settings.rdpClipboardSync
            // 本地音量/静音恢复（仅 IronRDP 播放路径支持）
            session.engine.setAudioVolume(settings.rdpAudioVolume)
            session.engine.setAudioMuted(settings.rdpAudioMuted)
        }
        // 右侧 AI 面板发起「重新截屏」：只响应当前会话，截图再作为下一轮上下文送回面板
        .onReceive(NotificationCenter.default.publisher(
            for: .termFlowRDPVisionCaptureRequested)) { note in
            guard let targetID = note.userInfo?["sessionID"] as? UUID,
                  targetID == session.id else { return }
            guard session.phase == .connected else {
                flashVisionNotice("RDP 会话未连接，无法重新截屏")
                return
            }
            if note.userInfo?["region"] as? Bool == true {
                startVisionRegionSelection()
            } else {
                captureVisionImage()
            }
        }
        .onChange(of: settings.rdpAutoResolution) { _, enabled in
            syncAutoResolutionFlag()
        }
        .onChange(of: settings.rdpDynamicMaxDimension) { _, _ in
            if settings.rdpAutoResolution { applyRemoteResolutionNow() }
        }
        .onChange(of: displayScale) { _, _ in
            // 首次连接前窗口换屏（backingScale 变化）→ 以新倍率重算初始尺寸
            reportLayout(lastLayoutSize)
        }
        // 显示器增减/重排：多屏模式下自动按新 NSScreen 布局重发；失败时引擎回退单屏。
        .onReceive(NotificationCenter.default.publisher(
            for: NSApplication.didChangeScreenParametersNotification)) { _ in
            guard session.phase == .connected,
                  session.engine.displayMode == .multi else { return }
            _ = session.engine.refreshMultiMonitorLayout(primaryID: windowScreenID)
        }
        // v0.28.40：远程复制文件 → 状态条临时提示（内容在粘贴时才传输，不伪造进度）
        // v0.28.41：本地复制文件 → 即时提示；上传 / 下载都展示真实字节进度，可取消
        .task(id: session.config.host) {
            await resolveRemoteIPAddress()
        }
        .task {
            // P8-G：文件剪贴板同时适配进统一的传输中心（协议 = RDP）。
            let adapter = RDPTransferAdapter.shared
            let connectionID = session.config.id
            let connectionLabel = session.config.displayName
            session.engine.onRemoteFileBatch = { count, transferID, totalBytes in
                fileClipNoticeTask?.cancel()
                if transferID > 0 {
                    // Iron 路径：收到列表即开始下载，进度随后到达。
                    adapter.remoteFilesAvailable(count: count, transferID: transferID,
                                                 totalBytes: totalBytes,
                                                 connectionID: connectionID,
                                                 connectionLabel: connectionLabel)
                    fileClipNotice = "正在接收远程 \(count) 项文件…"
                } else {
                    // 不支持逐字节回调的后端：只如实说「就绪」，并自动消失。
                    adapter.remoteFilesAvailable(count: count, transferID: transferID,
                                                 totalBytes: totalBytes,
                                                 connectionID: connectionID,
                                                 connectionLabel: connectionLabel)
                    fileClipNotice = "远程 \(count) 项文件已在粘贴板 · 粘贴后按需下载"
                    fileClipNoticeTask = Task {
                        try? await Task.sleep(for: .seconds(8))
                        guard !Task.isCancelled else { return }
                        await MainActor.run { fileClipNotice = nil }
                    }
                }
            }
            session.engine.onLocalFilesCopied = { count, totalBytes in
                adapter.localFilesAnnounced(count: count, totalBytes: totalBytes,
                                            connectionID: connectionID,
                                            connectionLabel: connectionLabel)
                fileTransferTask?.cancel()
                fileTransferFraction = nil
                fileTransferActive = false
                fileTransferDirection = nil
                let size = totalBytes > 0 ? "（\(byteText(totalBytes))）" : ""
                fileTransferText = "已复制 \(count) 项\(size) · 在远程粘贴时发送"
                scheduleTransferNoticeClear(after: 6)
            }
            session.engine.onFileTransferEvent = { event in
                adapter.handle(event)
                fileTransferTask?.cancel()
                switch event.state {
                case .progress:
                    guard event.total > 0 else { return }
                    let fraction = min(1, Double(event.transferred) / Double(event.total))
                    let verb = event.direction == .upload ? "发送" : "接收"
                    let name = event.fileName.map { " \($0)" } ?? ""
                    fileTransferDirection = event.direction
                    fileTransferActive = true
                    fileTransferFraction = fraction
                    fileTransferText = "\(verb)文件\(name) · \(Int(fraction * 100))% · "
                        + "\(byteText(event.transferred)) / \(byteText(event.total))"
                    fileClipNotice = nil
                case .completed:
                    fileTransferActive = false
                    fileTransferFraction = 1
                    fileTransferText = event.direction == .upload
                        ? "文件已发送（\(byteText(event.total))）"
                        : "文件已接收，已放入本机剪贴板（\(event.fileCount) 项 · \(byteText(event.total))）"
                    fileClipNotice = nil
                    scheduleTransferNoticeClear(after: 3)
                case .cancelled:
                    fileTransferActive = false
                    fileTransferFraction = nil
                    fileTransferText = event.direction == .upload ? "已取消发送" : "已取消接收"
                    fileClipNotice = nil
                    scheduleTransferNoticeClear(after: 3)
                case .failed:
                    fileTransferActive = false
                    fileTransferFraction = nil
                    fileTransferText = "\(event.direction == .upload ? "发送" : "接收")失败："
                        + "\(event.message ?? "未知错误")"
                    fileClipNotice = nil
                    scheduleTransferNoticeClear(after: 6)
                }
            }
            // 传输中心 / 顶部提示的取消都走这里：先让引擎真正停传，再清 UI。
            adapter.onCancelRequested = { direction in
                session.engine.cancelFileTransfer(direction: direction)
                fileTransferTask?.cancel()
                fileTransferActive = false
                fileTransferFraction = nil
                fileTransferText = direction == .upload ? "已取消发送" : "已取消接收"
                fileClipNotice = nil
                scheduleTransferNoticeClear(after: 3)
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
        .alert("未安装 Windows App", isPresented: $showWindowsAppMissing) {
            Button("前往 App Store") {
                NSWorkspace.shared.open(RDPWindowsAppLauncher.appStoreURL)
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("安装 Microsoft Windows App 后，可一键打开当前会话并预填地址与用户名；"
                 + "密码仍需在应用中确认一次。")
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
                RDPMetalRepresentable(engine: session.engine, capture: session.capture)
                    .id(session.id)
                if session.engine.stage != .ready {
                    syncingPill
                }
                if isSelectingVisionRegion {
                    RDPRegionSelectionOverlay(
                        onComplete: { rect, viewSize in
                            completeVisionRegion(rect, viewSize: viewSize)
                        },
                        onCancel: { isSelectingVisionRegion = false }
                    )
                }
            }
            .overlay(alignment: .bottom) {
                if let visionCaptureNotice {
                    Text(visionCaptureNotice)
                        .font(.system(size: 11))
                        .foregroundStyle(TermFlowPalette.textPrimary)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(TermFlowPalette.panelBackground.opacity(0.96),
                                    in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .stroke(TermFlowPalette.divider, lineWidth: 1))
                        .padding(.bottom, 16)
                }
                captureToast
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

    /// 安排传输提示自动消失（完成 / 取消 / 失败都必须收尾，不留在状态条）。
    private func scheduleTransferNoticeClear(after seconds: Double) {
        fileTransferTask?.cancel()
        fileTransferTask = Task {
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            await MainActor.run {
                fileTransferText = nil
                fileTransferFraction = nil
                fileTransferActive = false
                fileTransferDirection = nil
            }
        }
    }

    /// 断线 / 重连：立即清空上传下载提示，避免残留上一次会话的进度。
    private func clearTransferNotices() {
        fileTransferTask?.cancel()
        fileTransferTask = nil
        fileTransferText = nil
        fileTransferFraction = nil
        fileTransferActive = false
        fileTransferDirection = nil
        fileClipNoticeTask?.cancel()
        fileClipNoticeTask = nil
        fileClipNotice = nil
    }

    /// 首次连接前上报实际工作区尺寸（逻辑点）→ 会话按 backing 像素启动引擎。
    ///
    /// 产品要求：无论 RDP 在独立窗口还是嵌入工作区，窗口尺寸变化都要自动
    /// 调整远端分辨率。C 侧 500ms 去抖 + 尺寸/缩放去重保证拖动期间只发最后
    /// 一次；常规用法不需要任何手动「应用」按钮。
    private func reportLayout(_ size: CGSize) {
        lastLayoutSize = size
        guard size.width > 50, size.height > 50 else { return }
        let option = RDPGeometryMath.UIScaleOption(rawValue: settings.rdpUIScalePercent) ?? .auto
        let autoTarget = RDPGeometryMath.remoteTarget(logical: size,
                                                      backingScale: displayScale,
                                                      option: option,
                                                      maxDimension: settings.rdpDynamicMaxDimension)
        // 固定分辨率模式：远端不由窗口布局驱动；首连/重连仍以固定尺寸启动。
        let fixedSize = clampedFixedSize
        let targetSize = fixedSize ?? autoTarget.size
        let scale = fixedSize == nil ? autoTarget.desktopScaleFactor : retinaScalePercent
        switch session.phase {
        case .preparing:
            // 首次有效布局：以实际工作区尺寸 + 当前缩放档发起连接
            session.startIfNeeded(remoteSize: targetSize,
                                  uiScalePercent: scale)
        case .connecting, .connected:
            // 已连接/连接中跟随布局；C 层负责 500ms 去抖与重复请求抑制。
            // 固定分辨率/本地画面模式下窗口变化只影响本地呈现，不下发新尺寸。
            if fixedSize == nil, session.hasStartedEngine {
                session.engine.requestResize(targetSize,
                                             uiScalePercent: scale)
            }
        default:
            break
        }
    }

    /// 用户改变缩放档/显示模式时显式下发；另外仅在自动请求长时间待确认时作为重试入口
    /// （窄窗「更多」里的条件项）。正常布局变化由 reportLayout 自动下发。
    private func applyRemoteResolutionNow() {
        guard session.phase == .connected || session.phase == .connecting else { return }
        if let size = clampedFixedSize {
            session.engine.applyFixedRemoteResolution(size, uiScalePercent: retinaScalePercent)
            return
        }
        guard lastLayoutSize.width > 50, lastLayoutSize.height > 50 else { return }
        let option = RDPGeometryMath.UIScaleOption(rawValue: settings.rdpUIScalePercent) ?? .auto
        let target = RDPGeometryMath.remoteTarget(logical: lastLayoutSize,
                                                  backingScale: displayScale,
                                                  option: option,
                                                  maxDimension: settings.rdpDynamicMaxDimension)
        // 手动重试：跳过 C 层 lastSent 去重（仅缩放档变更/自动请求待确认时调用）
        session.engine.requestResize(target.size,
                                     uiScalePercent: target.desktopScaleFactor,
                                     force: true)
    }

    private func closeCurrentTab() {
        appState.closeTab(id: session.id)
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

    // MARK: 顶部工具栏（对齐用户截图；窄窗口低频操作收进「更多」）

    /// 工具栏宽度（窄窗判定；初值取宽屏避免首帧闪烁）
    @State private var toolbarWidth: CGFloat = 1000

    private var isNarrow: Bool {
        RDPToolbarLayout.density(for: toolbarWidth) == .narrow
    }

    /// 宽屏：全部入口平铺；紧凑：收起文字型入口并显示「更多」；窄屏：再收起设备/截图类图标。
    private var isWide: Bool {
        RDPToolbarLayout.density(for: toolbarWidth) == .wide
    }

    // MARK: AI 读屏动作

    private func captureVisionImage() {
        guard let png = session.capture.snapshotPNG(), !png.isEmpty else {
            flashVisionNotice("当前没有可截取的远程画面")
            return
        }
        attachVisionToAI(png)
    }

    private func startVisionRegionSelection() {
        guard session.capture.currentFrameData() != nil else {
            flashVisionNotice("当前没有可截取的远程画面")
            return
        }
        isSelectingVisionRegion = true
    }

    private func completeVisionRegion(_ rect: CGRect, viewSize: CGSize) {
        isSelectingVisionRegion = false
        guard let png = session.capture.snapshotPNG(), !png.isEmpty else {
            flashVisionNotice("框选失败：当前没有可截取的远程画面")
            return
        }
        let mode = RDPGeometryMath.ZoomMode(rawValue: settings.rdpZoomMode) ?? .fit
        guard let cropped = RDPVisionCrop.crop(png: png, selectionRect: rect,
                                               viewSize: viewSize, zoomMode: mode,
                                               displayScale: displayScale) else {
            flashVisionNotice("框选区域太小或不在画面内")
            return
        }
        attachVisionToAI(cropped)
    }

    /// 统一入口：截图只作为下一轮上下文交给右侧 AI，不再单独维护浮层/对话。
    private func attachVisionToAI(_ png: Data) {
        let prompt = "请分析这张远程桌面截图，指出当前界面或报错的问题，并给出下一步操作建议。"
        guard appState.aiAssistant.attachVision(
            imagePNG: png,
            prompt: prompt,
            sessionID: session.id,
            sessionTitle: session.config.displayName
        ) else {
            flashVisionNotice("AI 正在生成，请稍后重新截屏")
            return
        }
        appState.rightSidebar.userShow(.assistant)
        flashVisionNotice("截图已放入右侧 AI 输入框，确认提示词后发送")
    }

    private func flashVisionNotice(_ text: String) {
        visionCaptureNotice = text
        Task {
            try? await Task.sleep(for: .seconds(3))
            if visionCaptureNotice == text { visionCaptureNotice = nil }
        }
    }

    private var sessionToolbar: some View {
        HStack(spacing: 6) {
            sessionIdentity

            if session.phase == .connected, isWide {
                toolbarDivider
                keyboardModeLabel
                sendKeysButton
                displaySelectorButton
            }

            Spacer(minLength: 6)

            transferNotices

            if session.phase == .connected {
                telemetryButton
                if !isNarrow {
                    driveButton
                    audioButton
                }
                clipboardButton
                settingsButton
                if !isNarrow {
                    visionButton
                    screenshotButton
                }
                recordingButton
            }

            if !isWide,
               session.phase == .connected || session.phase == .connecting {
                overflowMenu
            }

            if session.phase == .connected {
                toolbarDivider
                fullscreenButton
                reconnectButton
            }
            if session.phase == .connected || session.phase == .connecting {
                disconnectButton
            }
        }
        .padding(.horizontal, 8)
        // 关键：把行宽约束到可用宽度，否则溢出时 onGeometryChange 读到的是
        // 内容的理想宽度（永远「宽屏」），密度分档永远不会生效。
        .frame(maxWidth: .infinity)
        .frame(height: 30)
        .background(TermFlowPalette.panelBackground)
        .overlay(alignment: .bottom) {
            Rectangle().fill(TermFlowPalette.divider).frame(height: 1)
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { toolbarWidth = $0 }
    }

    /// 工具栏分组竖线：与 SSH 会话工具行同高（14pt），不参与文字基线。
    private var toolbarDivider: some View {
        Rectangle()
            .fill(TermFlowPalette.divider)
            .frame(width: 1, height: 14)
            .padding(.horizontal, 2)
    }

    /// 左端真实会话身份：状态点 + 显示器 + 主机 + 加密锁 + 分辨率/阶段。
    private var sessionIdentity: some View {
        HStack(spacing: 6) {
            Circle().fill(statusColor).frame(width: 7, height: 7)
            Image(systemName: "display")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(TermFlowPalette.accent)
                .help(session.config.host.isEmpty ? session.config.displayName : session.config.host)
            // 会话名称只在标签页展示一次；工具栏不再重复（用户反馈多余）。

            if session.phase == .connected,
               let encryption = session.engine.telemetry?.encryption {
                Image(systemName: "lock.fill")
                    .font(.system(size: 9))
                    .foregroundStyle(TermFlowPalette.statusOK)
                    .help("连接加密：\(encryption)")
            }

            if session.phase == .connected {
                if let remoteIPAddress {
                    // 自适应：IPv4 按内容自然宽度，IP 与分辨率固定 8pt 小组间距；
                    // 只有地址过长（IPv6）时才优先压缩 IP 并中间省略，分辨率保持完整。
                    HStack(spacing: 8) {
                        Text(remoteIPAddress)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(TermFlowPalette.textSecondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .layoutPriority(0)
                            .help("当前连接的实际 IP 地址：\(remoteIPAddress)")
                        remoteSizeText
                    }
                } else {
                    remoteSizeText
                }
            } else {
                Text(statusText)
                    .font(.system(size: 11))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                    .lineLimit(1)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    /// 分辨率：固定尺寸、不参与压缩；窄窗口下优先挤压 IP 而不是挤走它。
    private var remoteSizeText: some View {
        Text(currentRemoteSizeText)
            .font(.system(size: 11, design: .monospaced))
            .foregroundStyle(TermFlowPalette.textSecondary)
            .lineLimit(1)
            .fixedSize()
            .layoutPriority(1)
            .help("远端桌面实际尺寸（以 DesktopResize 回读为准）")
    }

    private var currentRemoteSizeText: String {
        let size = session.engine.desktopSize == .zero
            ? (session.engine.initialRemoteSize ?? .zero)
            : session.engine.desktopSize
        guard size.width > 0, size.height > 0 else { return "—" }
        return "\(Int(size.width))×\(Int(size.height))"
    }

    /// 解析当前会话的实际 IP：已是 IP 直接显示；域名只取 DNS 解析结果。
    private func resolveRemoteIPAddress() async {
        let host = session.config.host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty else {
            remoteIPAddress = nil
            return
        }
        if Self.isIPAddressLiteral(host) {
            remoteIPAddress = host
            return
        }
        let resolved = await Task.detached(priority: .utility) {
            Self.lookupIPAddress(host)
        }.value
        remoteIPAddress = resolved
    }

    nonisolated private static func isIPAddressLiteral(_ host: String) -> Bool {
        var ipv4 = in_addr()
        if inet_pton(AF_INET, host, &ipv4) == 1 { return true }
        var ipv6 = in6_addr()
        return inet_pton(AF_INET6, host, &ipv6) == 1
    }

    nonisolated private static func lookupIPAddress(_ host: String) -> String? {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        hints.ai_flags = AI_ADDRCONFIG
        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &result) == 0, let first = result else {
            return nil
        }
        defer { freeaddrinfo(result) }
        var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        guard getnameinfo(first.pointee.ai_addr, first.pointee.ai_addrlen,
                          &buffer, socklen_t(buffer.count),
                          nil, 0, NI_NUMERICHOST) == 0 else { return nil }
        return String(cString: buffer)
    }

    // MARK: 快捷键映射（真实设置项 rdpKeyboardMode）

    private var keyboardMode: RDPKeymap.KeyboardMode {
        RDPKeymap.KeyboardMode(rawValue: settings.rdpKeyboardMode) ?? .windowsPhysical
    }

    /// 工具栏仅展示当前映射（本项目此位置不提供切换）；切换入口在会话设置。
    private var keyboardModeLabel: some View {
        Label("快捷键：\(keyboardMode == .macHabit ? "本地" : "Windows")",
              systemImage: "keyboard")
            .font(.system(size: 11))
            .fixedSize()
            .foregroundStyle(TermFlowPalette.textTertiary)
            .help("当前键盘映射：本地=⌘→Ctrl；Windows=⌘→Win。"
                  + "可在「会话设置」中切换；系统保留组合键请用「发送按键」。")
    }

    // MARK: 发送按键（真实 scancode 序列 / 剪贴板按键盘输入）

    private var sendKeysButton: some View {
        Button { showSendKeysPanel = true } label: {
            Label("发送按键", systemImage: "command")
                .font(.system(size: 11))
                .padding(.horizontal, 5)
                .frame(height: 22)
                .termFlowIconHover(isActive: showSendKeysPanel, cornerRadius: 6)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless).clickableCursor()
        .fixedSize()
        .help("向远端发送真实组合键（scancode 直发）；系统保留组合键不会被本机拦截")
        .popover(isPresented: $showSendKeysPanel, arrowEdge: .bottom) {
            sendKeysPanel
        }
    }

    private var sendKeysPanel: some View {
        VStack(alignment: .leading, spacing: 12) {
            RDPPopoverHeader("发送组合键", systemImage: "command")
            RDPPopoverSectionTitle("组合键")
            RDPPopoverGroup {
                ForEach(RDPSessionTypes.Shortcut.allCases) { shortcut in
                    Button {
                        session.engine.sendShortcut(shortcut)
                        showSendKeysPanel = false
                    } label: {
                        HStack(spacing: 8) {
                            Text(shortcut.title).font(.system(size: 11))
                            Spacer(minLength: 12)
                            Text(shortcut.subtitle)
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(TermFlowPalette.textSecondary)
                        }
                        .padding(.vertical, 5)
                        .padding(.horizontal, 7)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            Button {
                _ = session.engine.sendClipboardTextAsKeystrokes()
                showSendKeysPanel = false
            } label: {
                Label("将剪贴板按键盘输入", systemImage: "text.cursor")
                    .font(.system(size: 11, weight: .medium))
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(TermFlowPageButtonStyle(kind: .standard))
            .clickableCursor()
            RDPPopoverFooter(text: "组合键以 scancode 直发远端；系统保留组合键不会被本机拦截。")
        }
        .modifier(RDPPopoverSurface(width: 320))
    }

    // MARK: 遥测（真实 RTT / 吞吐 / 分辨率 / 加密）

    private var telemetryButton: some View {
        Button { showTelemetryPanel = true } label: {
            HStack(spacing: 5) {
                RDPQualitySignalBars(
                    level: RDPToolbarLayout.signalLevel(rttMs: session.engine.telemetry?.rttMs),
                    tint: telemetryQuality.color)
                Text(telemetryShortLabel)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(TermFlowPalette.textSecondary)
            }
        }
        .buttonStyle(RDPToolbarIconButtonStyle(isActive: showTelemetryPanel))
        .clickableCursor()
        .fixedSize()
        .help("连接遥测：信号质量 / 延迟 / 分辨率 / 加密")
        .popover(isPresented: $showTelemetryPanel, arrowEdge: .bottom) {
            telemetryPanel
        }
    }

    private var telemetryShortLabel: String {
        guard session.phase == .connected, let telemetry = session.engine.telemetry else {
            return "N/A"
        }
        return telemetry.rttMs.map { "\($0)ms" } ?? "RTT N/A"
    }

    private var telemetryPanel: some View {
        let telemetry = session.engine.telemetry
        let quality = telemetryQuality
        return VStack(alignment: .leading, spacing: 12) {
            RDPPopoverHeader("连接遥测", systemImage: "waveform.path.ecg") {
                Text(quality.label)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(quality.color)
                    .padding(.horizontal, 7).padding(.vertical, 2)
                    .background(Capsule().fill(quality.color.opacity(0.16)))
            }
            RDPPopoverGroup {
                HStack(spacing: 12) {
                    telemetryMetric("延迟", RDPToolbarLayout.rttLabel(telemetry?.rttMs),
                                    color: quality.color)
                    telemetryMetric("分辨率", currentRemoteSizeText)
                }
                Divider()
                HStack {
                    Text("RDP 加密").font(.system(size: 10, weight: .medium))
                        .foregroundStyle(TermFlowPalette.textSecondary)
                    Spacer()
                    if let encryption = telemetry?.encryption {
                        Label(encryption, systemImage: "lock.fill")
                            .font(.system(size: 10))
                            .foregroundStyle(TermFlowPalette.statusOK)
                    } else {
                        Text("N/A").font(.system(size: 10))
                            .foregroundStyle(TermFlowPalette.textTertiary)
                    }
                }
            }
        }
        .modifier(RDPPopoverSurface(width: 320))
    }

    private var telemetryQuality: (label: String, color: Color) {
        guard let rtt = session.engine.telemetry?.rttMs else {
            return ("N/A", TermFlowPalette.textSecondary)
        }
        switch rtt {
        case ..<31: return ("极佳", TermFlowPalette.statusOK)
        case ..<81: return ("良好", TermFlowPalette.statusOK)
        case ..<151: return ("一般", TermFlowPalette.statusWarn)
        default: return ("较差", TermFlowPalette.statusError)
        }
    }

    private func telemetryMetric(_ title: String, _ value: String,
                                 color: Color = TermFlowPalette.textPrimary) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.system(size: 9))
                .foregroundStyle(TermFlowPalette.textSecondary)
            Text(value)
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(color)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: 共享文件夹（RDPDR；只展示真实注册状态）

    private var driveButton: some View {
        Button { showDrivePanel = true } label: {
            RDPToolbarIcon(systemName: "externaldrive", color: driveStatusColor)
        }
        .buttonStyle(RDPToolbarIconButtonStyle(isActive: showDrivePanel))
        .clickableCursor()
        .help(driveStatusHelp)
        .popover(isPresented: $showDrivePanel, arrowEdge: .bottom) {
            drivePanel
        }
    }

    private var drivePanel: some View {
        let shares = configuredDriveShares
        return VStack(alignment: .leading, spacing: 12) {
            RDPPopoverHeader("共享文件夹 (RDPDR)", systemImage: "laptopcomputer") {
                // 页面按钮基准（29pt / 13pt / 11pt 内边距 / 7.5 圆角 / 图标间距 5.5）
                TermFlowSecondaryButton("添加文件夹", systemImage: "folder.badge.plus") {
                    addDriveShare()
                }
            }

            RDPPopoverSectionTitle("已挂载文件夹")
            if shares.isEmpty {
                RDPPopoverEmptyState(
                    title: "未挂载文件夹",
                    systemImage: "externaldrive.badge.plus",
                    message: "将本机文件夹挂载为远程 Windows 桌面上的虚拟磁盘。"
                )
            } else {
                RDPPopoverGroup {
                    VStack(spacing: 0) {
                        ForEach(shares) { share in
                            VStack(alignment: .leading, spacing: 7) {
                                HStack(spacing: 8) {
                                    Image(systemName: "folder")
                                        .font(.system(size: 12))
                                        .foregroundStyle(TermFlowPalette.accent)
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(share.shareName)
                                            .font(.system(size: 11, weight: .medium))
                                        Text(share.path)
                                            .font(.system(size: 9, design: .monospaced))
                                            .foregroundStyle(TermFlowPalette.textSecondary)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                    }
                                    Spacer(minLength: 8)
                                    Button {
                                        removeDriveShare(share)
                                    } label: {
                                        Image(systemName: "trash")
                                            .font(.system(size: 10))
                                            .frame(width: 20, height: 20)
                                    }
                                    .buttonStyle(.borderless)
                                    .foregroundStyle(TermFlowPalette.textTertiary)
                                    .clickableCursor()
                                    .help("取消挂载“\(share.shareName)”")
                                }
                                RDPPopoverControlRow("只读") {
                                    Toggle("", isOn: driveReadOnlyBinding(share))
                                        .labelsHidden().toggleStyle(.switch).controlSize(.small)
                                }
                            }
                            .padding(.horizontal, 2)
                            .padding(.vertical, 8)
                            if share.id != shares.last?.id {
                                Divider()
                            }
                        }
                    }
                }
            }

            if driveNeedsReconnect {
                HStack(spacing: 8) {
                    Text("更改已保存，重连后生效")
                        .font(.system(size: 10))
                        .foregroundStyle(TermFlowPalette.statusWarn)
                    Spacer(minLength: 8)
                    TermFlowPrimaryButton("重新连接") { reconnectToApplyDriveChanges() }
                }
            } else if let driveActionNotice {
                RDPPopoverFooter(text: driveActionNotice)
            }

            Divider()

            RDPPopoverFooter(text: "Windows：此电脑 → TermFlow 上的 "
                 + (shares.first.map { "“\($0.shareName)”" } ?? "文件夹")
                 + "（\\\\tsclient\\\(shares.first?.shareName ?? "<名称>")）。"
                 + "仅保存在本机，不参与云同步。")
        }
        .modifier(RDPPopoverSurface(width: 340))
    }

    /// 面板展示的共享目录：本次新增优先，否则读会话配置（持久化值）。
    private var configuredDriveShares: [RDPDriveShare] {
        if let driveSharesOverride { return driveSharesOverride }
        let config = latestConfigForSession
        return RDPDriveMapping.resolveShares(
            config.protoSettings.rdpDriveShares ?? [],
            legacyPath: config.protoSettings.rdpDrivePath,
            legacyReadOnly: config.protoSettings.rdpDriveReadOnly ?? false)
    }

    private var latestConfigForSession: SessionConfig {
        appState.store.sessions.first(where: { $0.id == session.config.id }) ?? session.config
    }

    private func driveReadOnlyBinding(_ share: RDPDriveShare) -> Binding<Bool> {
        Binding(
            get: {
                configuredDriveShares.first(where: { $0.id == share.id })?.readOnly
                    ?? share.readOnly
            },
            set: { setDriveReadOnly(share, readOnly: $0) }
        )
    }

    private func addDriveShare() {
        let panel = NSOpenPanel()
        panel.title = "选择要共享到 Windows 的文件夹"
        panel.prompt = "添加文件夹"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        guard panel.runModal() == .OK, let url = panel.url else { return }

        let path = RDPDriveMapping.normalizedDirectoryPath(url.path) ?? url.path
        var shares = configuredDriveShares
        guard !shares.contains(where: { $0.path == path }) else {
            driveActionNotice = "该文件夹已在共享列表中。"
            return
        }
        let share = RDPDriveShare(shareName: RDPDriveMapping.shareName(forPath: path),
                                  path: path)
        shares.append(share)
        persistDriveShares(shares)
        if session.phase == .connected {
            if session.engine.addDriveShare(share) {
                driveNeedsReconnect = false
                driveActionNotice = "已挂载“\(share.shareName)”"
            } else {
                driveNeedsReconnect = true
                driveActionNotice = "已保存“\(share.shareName)”；重连后生效"
            }
        }
    }

    private func removeDriveShare(_ share: RDPDriveShare) {
        var shares = configuredDriveShares
        shares.removeAll { $0.id == share.id }
        persistDriveShares(shares)
        if session.phase == .connected {
            if session.engine.removeDriveShare(share) {
                driveNeedsReconnect = false
                driveActionNotice = "已卸载“\(share.shareName)”"
            } else {
                driveNeedsReconnect = true
                driveActionNotice = "已移除“\(share.shareName)”；重连后生效"
            }
        }
    }

    private func setDriveReadOnly(_ share: RDPDriveShare, readOnly: Bool) {
        guard share.readOnly != readOnly else { return }
        var updated = share
        updated.readOnly = readOnly

        var shares = configuredDriveShares
        if let index = shares.firstIndex(where: { $0.id == share.id }) {
            shares[index] = updated
        }
        persistDriveShares(shares)

        // RDPDR 后端的只读在创建时固定：运行中切换用卸载 + 重新挂载即时生效。
        guard session.phase == .connected else { return }
        if session.engine.driveDeviceIDs[share.id] != nil {
            _ = session.engine.removeDriveShare(share)
            if session.engine.addDriveShare(updated) {
                driveNeedsReconnect = false
                driveActionNotice = readOnly ? "已设为只读" : "已取消只读"
                return
            }
        }
        driveNeedsReconnect = true
        driveActionNotice = "只读设置已保存；重连后生效"
    }

    private func persistDriveShares(_ shares: [RDPDriveShare]) {
        let normalized = RDPDriveMapping.normalizedSharesForPersistence(shares)
        var config = latestConfigForSession
        config.protoSettings.rdpDriveShares = normalized.isEmpty ? nil : normalized
        config.protoSettings.rdpDrivePath = nil
        appState.store.upsert(config)
        driveSharesOverride = normalized
    }

    private func reconnectToApplyDriveChanges() {
        guard session.phase == .connected else { return }
        driveNeedsReconnect = false
        driveActionNotice = nil
        session.close()
        session.reconnect()
    }

    // MARK: 剪贴板（同步开关 / 立即推送 / 选择文件）

    private var clipboardButton: some View {
        Button { showClipboardPanel = true } label: {
            RDPToolbarIcon(systemName: "clipboard")
        }
        .buttonStyle(RDPToolbarIconButtonStyle(isActive: showClipboardPanel))
        .clickableCursor()
        .help("剪贴板同步：文本双向；RDP 文件剪贴板在粘贴时按块传输")
        .popover(isPresented: $showClipboardPanel, arrowEdge: .bottom) {
            clipboardPanel
        }
    }

    private var clipboardPanel: some View {
        VStack(alignment: .leading, spacing: 12) {
            RDPPopoverHeader("同步剪贴板", systemImage: "doc.on.clipboard")

            RDPPopoverSectionTitle("文本")
            RDPPopoverGroup {
                RDPPopoverControlRow("文本双向同步", systemImage: "arrow.left.arrow.right") {
                    Toggle("", isOn: clipboardSyncBinding)
                        .labelsHidden().toggleStyle(.switch).controlSize(.small)
                }
            }
            Button {
                session.engine.pushLocalClipboardNow()
                clipboardActionNotice = "已推送本机剪贴板（文件只通告元数据）"
            } label: {
                Label("立即推送本机剪贴板", systemImage: "arrow.up.doc.on.clipboard")
                    .font(.system(size: 11, weight: .medium))
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(TermFlowPageButtonStyle(kind: .standard))
            .clickableCursor()

            if let clipboardActionNotice {
                RDPPopoverFooter(text: clipboardActionNotice)
            }

            Divider()

            RDPPopoverSectionTitle("RDP 文件剪贴板")
            RDPPopoverGroup {
                RDPPopoverControlRow("选择本地文件发送", systemImage: "doc.badge.plus") {
                    TermFlowSecondaryButton("选择…") {
                        pickLocalFilesToSend()
                    }
                }
            }

            RDPPopoverFooter(text: "在远程复制文件后可在此下载；选择本地文件后，"
                             + "在远端粘贴时按块传输。")
        }
        .modifier(RDPPopoverSurface(width: 340))
    }

    private var clipboardSyncBinding: Binding<Bool> {
        Binding(
            get: { settings.rdpClipboardSync },
            set: { enabled in
                settings.rdpClipboardSync = enabled
                session.engine.isClipboardSyncEnabled = enabled
            }
        )
    }

    private func pickLocalFilesToSend() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.prompt = "发送到远端剪贴板"
        guard panel.runModal() == .OK else { return }
        let count = session.engine.sendLocalFilesToRemote(panel.urls)
        clipboardActionNotice = count > 0
            ? "已通告 \(count) 项文件；在远端粘贴时传输"
            : "文件无法通告（检查通道状态或文件名）"
    }

    // MARK: 会话设置（只读 / Retina / Cmd→Ctrl）

    private var settingsButton: some View {
        Button { showSettingsPanel = true } label: {
            RDPToolbarIcon(systemName: "slider.horizontal.3")
        }
        .buttonStyle(RDPToolbarIconButtonStyle(isActive: showSettingsPanel))
        .clickableCursor()
        .help("会话设置：只读 / 键盘映射 / 自动录制")
        .popover(isPresented: $showSettingsPanel, arrowEdge: .bottom) {
            settingsPanel
        }
    }

    private var settingsPanel: some View {
        VStack(alignment: .leading, spacing: 12) {
            RDPPopoverHeader("会话设置", systemImage: "slider.horizontal.3")
            RDPPopoverSectionTitle("会话行为")
            RDPPopoverGroup {
                settingsToggle("只读模式", systemImage: "eye", isOn: readOnlyBinding,
                               help: "开启后本机键鼠/滚轮与 Unicode 输入不再发往远端；"
                                   + "画面与剪贴板接收不受影响。")
                settingsToggle("Cmd 映射为 Ctrl", systemImage: "command",
                               isOn: cmdAsCtrlBinding,
                               help: "开：⌘→Ctrl（Mac 习惯）；关：⌘→Win（Windows 物理键位）。")
                settingsToggle("会话连接后自动录制", systemImage: "record.circle",
                               isOn: $session.autoRecord,
                               help: "仅对本次会话生效；开始后逐帧录制 Metal 渲染画面，"
                                   + "不通过外部抓屏，也不为录制降帧。录像文件可在左侧「日志」页查看。")
            }
            Divider()
            RDPPopoverSectionTitle("打开方式")
            Button {
                openInWindowsApp()
            } label: {
                Label("在 Windows App 中打开", systemImage: "arrow.up.forward.app")
                    .font(.system(size: 11, weight: .medium))
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(TermFlowPageButtonStyle(kind: .standard))
            .clickableCursor()
            RDPPopoverFooter(text: windowsAppNotice
                             ?? "传递地址、用户名与音频/剪贴板设置；密码需在 Windows App 中确认一次。")
        }
        .modifier(RDPPopoverSurface(width: 340))
    }

    /// 生成带完整参数的 `.rdp`，交给本机 Windows App；未安装时给出 App Store 引导。
    private func openInWindowsApp() {
        guard let appURL = RDPWindowsAppLauncher.installedApplicationURL() else {
            showWindowsAppMissing = true
            return
        }
        do {
            let prepared = try RDPWindowsAppLauncher.prepareSession(
                config: latestConfigForSession,
                audioEnabled: settings.rdpAudioOutputEnabled,
                clipboardEnabled: settings.rdpClipboardSync
            )
            windowsAppNotice = "正在打开 Windows App…"
            RDPWindowsAppLauncher.open(prepared, applicationURL: appURL) { error in
                DispatchQueue.main.async {
                    if let error {
                        windowsAppNotice = "打开 Windows App 失败：\(error.localizedDescription)"
                    } else {
                        windowsAppNotice = "已交给 Windows App；首次连接需确认一次密码。"
                    }
                }
            }
        } catch {
            windowsAppNotice = "生成会话配置失败：\(error.localizedDescription)"
        }
    }

    private func settingsToggle(_ title: String, systemImage: String,
                                isOn: Binding<Bool>, help: String) -> some View {
        RDPPopoverControlRow(title, systemImage: systemImage) {
            Toggle("", isOn: isOn)
                .labelsHidden().toggleStyle(.switch).controlSize(.small)
        }
        .help(help)
    }

    private var readOnlyBinding: Binding<Bool> {
        Binding(
            get: { settings.rdpReadOnly },
            set: { enabled in
                // 先抬起已按下的修饰键，再锁定输入——避免远端 Ctrl/Alt 卡住
                if enabled { session.engine.releaseAllRemoteKeys() }
                settings.rdpReadOnly = enabled
                session.engine.isInputEnabled = !enabled
            }
        )
    }

    private var cmdAsCtrlBinding: Binding<Bool> {
        Binding(
            get: { keyboardMode == .macHabit },
            set: { enabled in
                settings.rdpKeyboardMode = enabled
                    ? RDPKeymap.KeyboardMode.macHabit.rawValue
                    : RDPKeymap.KeyboardMode.windowsPhysical.rawValue
            }
        )
    }

    // MARK: 全屏（原生 toggleFullScreen；进入时收起工作区侧栏）

    private var fullscreenButton: some View {
        Button { toggleFullscreen() } label: {
            RDPToolbarIcon(systemName: isFullscreen
                           ? "arrow.down.right.and.arrow.up.left"
                           : "arrow.up.left.and.arrow.down.right")
        }
        .buttonStyle(RDPToolbarIconButtonStyle())
        .clickableCursor()
        .help(isFullscreen ? "退出全屏（Esc）" : "全屏（隐藏全部界面，仅留远端画面）")
    }

    private func toggleFullscreen() {
        guard let window = hostWindow ?? NSApp.keyWindow ?? NSApp.mainWindow else { return }
        window.toggleFullScreen(nil)
    }

    /// 沉浸全屏退出入口（Esc / 顶边按钮）：走系统 toggleFullScreen，
    /// 由 didExitFullScreen 通知统一恢复工具栏、标签行与左右侧栏。
    private func exitFullscreen() {
        showsFullscreenExitAffordance = false
        guard let window = hostWindow ?? NSApp.keyWindow ?? NSApp.mainWindow else { return }
        guard window.styleMask.contains(.fullScreen) else { return }
        window.toggleFullScreen(nil)
    }

    /// 只在鼠标贴近窗口顶边时出现：点击退出，移开即隐藏。
    private var fullscreenExitAffordance: some View {
        Button { exitFullscreen() } label: {
            HStack(spacing: 6) {
                Image(systemName: "arrow.down.right.and.arrow.up.left")
                Text("退出全屏（Esc）")
            }
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(.white)
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(Capsule().fill(Color.black.opacity(0.72)))
            .overlay(Capsule().stroke(Color.white.opacity(0.18), lineWidth: 1))
        }
        .buttonStyle(.plain)
        .help("退出全屏")
        // 下移一点，避免贴顶时被系统全屏菜单栏遮住
        .padding(.top, 30)
        .transition(.opacity)
    }

    /// 只在状态真正变化时广播，避免重复收起/恢复侧栏。
    private func announceFullscreen(_ active: Bool) {
        guard isFullscreen != active else { return }
        isFullscreen = active
        if !active { showsFullscreenExitAffordance = false }
        NotificationCenter.default.post(
            name: active ? .termFlowRDPFullscreenEntered : .termFlowRDPFullscreenExited,
            object: nil)
    }

    private var reconnectButton: some View {
        Button { session.reconnect() } label: {
            RDPToolbarIcon(systemName: "arrow.clockwise")
        }
        .buttonStyle(RDPToolbarIconButtonStyle())
        .clickableCursor()
        .help("重新连接（重新执行探针/证书/凭据流程）")
    }

    // MARK: A 会话

    private var disconnectButton: some View {
        Button { showDisconnectConfirm = true } label: {
            RDPToolbarIcon(systemName: "power")
        }
        .buttonStyle(RDPToolbarIconButtonStyle())
        .clickableCursor()
        .help("断开远程桌面连接")
    }

    // MARK: 截图 / 录屏 / AI 读屏

    private var visionButton: some View {
        Menu {
            Button("截取整屏") { captureVisionImage() }
            Button("框选区域") { startVisionRegionSelection() }
        } label: {
            RDPToolbarIcon(systemName: "sparkles")
                .frame(minWidth: 26, minHeight: 26)
                .termFlowIconHover(cornerRadius: 6)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("截取远程画面送入右侧 AI 面板（截图只在内存中，发送时才离开本机）")
        .accessibilityLabel("截取画面并询问 AI")
    }

    private var screenshotButton: some View {
        Menu {
            Button("复制 PNG 到剪贴板") { session.copyScreenshot() }
            Button("保存 PNG 截图…") { session.saveScreenshot() }
        } label: {
            RDPToolbarIcon(systemName: "camera.viewfinder")
                .frame(minWidth: 26, minHeight: 26)
                .termFlowIconHover(cornerRadius: 6)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("截取当前远程画面（PNG）")
        .accessibilityLabel("截图")
    }

    private var recordingButton: some View {
        Button { session.toggleRecording() } label: {
            HStack(spacing: 5) {
                RDPToolbarIcon(systemName: session.isRecording ? "stop.circle.fill" : "record.circle",
                               color: session.isRecording ? TermFlowPalette.statusError
                                                          : TermFlowPalette.textSecondary)
                if session.isRecording {
                    Text(recordingElapsedText)
                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                        .foregroundStyle(TermFlowPalette.statusError)
                        .fixedSize()
                }
            }
            .padding(.horizontal, session.isRecording ? 4 : 0)
            .frame(minWidth: 26, minHeight: 26)
        }
        .buttonStyle(RDPToolbarIconButtonStyle(isActive: session.isRecording))
        .clickableCursor()
        .help(session.isRecording
              ? "停止录制并保存 MP4（\(session.recordingFrameCount) 帧）"
              : "开始录制当前远程画面（H.264，不含音频）")
    }

    private var recordingElapsedText: String {
        let total = Int(session.recordingElapsed.rounded())
        return String(format: "%02d:%02d", total / 60, total % 60)
    }

    private var captureToast: some View {
        Group {
            if let notice = session.captureNotice {
                Text(notice)
                    .font(.system(size: 11))
                    .foregroundStyle(TermFlowPalette.textPrimary)
                    .lineLimit(2)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(TermFlowPalette.panelBackground.opacity(0.96))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .stroke(TermFlowPalette.divider, lineWidth: 1)
                    )
                    .shadow(color: .black.opacity(0.18), radius: 8, y: 2)
                    .padding(.bottom, 16)
                    .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.16), value: session.captureNotice)
    }

    // MARK: B 显示（动态自适应 / 固定分辨率 / 本地画面 / 多显示器）

    /// 截图清单的四种显示选择；动态自适应 = 跟随窗口与显示器。
    private enum RDPDisplayChoice: String {
        case dynamic, fitWindow, original, fill

        var title: String {
            switch self {
            case .dynamic: return "动态自适应"
            case .fitWindow: return "适应窗口"
            case .original: return "1:1 原始尺寸"
            case .fill: return "拉伸填充"
            }
        }

        /// 分段栏用的短标签（完整说明在按钮 tooltip / 面板 footer）
        var shortTitle: String {
            switch self {
            case .dynamic: return "动态"
            case .fitWindow: return "适应"
            case .original: return "原始"
            case .fill: return "填充"
            }
        }

        var icon: String {
            switch self {
            case .dynamic: return "arrow.up.left.and.arrow.down.right"
            case .fitWindow: return "rectangle"
            case .original: return "rectangle.dashed"
            case .fill: return "rectangle.fill"
            }
        }

        var zoomMode: RDPGeometryMath.ZoomMode? {
            switch self {
            case .dynamic, .fitWindow: return .fit
            case .original: return .original
            case .fill: return .fill
            }
        }
    }

    /// 多显示器分段（二选一/三选一），供标准分段控件使用
    private enum RDPMonitorChoice: String, CaseIterable, Hashable {
        case single, dual, all
    }

    private var displayChoiceBinding: Binding<RDPDisplayChoice> {
        Binding(get: { displayChoice }, set: { selectDisplayChoice($0) })
    }

    private var monitorChoice: RDPMonitorChoice {
        guard session.engine.displayMode == .multi else { return .single }
        let enabled = session.engine.activeMonitorLayout?.enabledCount ?? 0
        let count = RDPScreenCatalog.snapshot().count
        guard enabled >= 2 else { return .single }
        if enabled == 2 { return .dual }
        if count > 2, enabled >= count { return .all }
        return .dual
    }

    private var monitorChoiceBinding: Binding<RDPMonitorChoice> {
        Binding(get: { monitorChoice }, set: { choice in
            switch choice {
            case .single:
                session.engine.switchToSingleDisplay()
                if !settings.rdpAutoResolution { applyFixedResolutionIfNeeded() }
            case .dual:
                _ = session.engine.activateDualMonitor(primaryID: windowScreenID)
            case .all:
                _ = session.engine.activateMultiMonitor(primaryID: windowScreenID)
            }
        })
    }

    private func monitorSegments(screenCount: Int,
                                 multiAvailable: Bool) -> [TermFlowSegment<RDPMonitorChoice>] {
        var segments: [TermFlowSegment<RDPMonitorChoice>] = [
            TermFlowSegment(item: .single, title: "单屏",
                            systemImage: "display"),
            TermFlowSegment(item: .dual, title: "双屏",
                            systemImage: "display.2",
                            isEnabled: multiAvailable)
        ]
        if screenCount > 2 {
            segments.append(TermFlowSegment(item: .all,
                            title: "全部（\(screenCount)）",
                            systemImage: "rectangle.on.rectangle",
                            isEnabled: multiAvailable))
        }
        return segments
    }

    private var displayChoice: RDPDisplayChoice {
        if settings.rdpAutoResolution { return .dynamic }
        switch RDPGeometryMath.ZoomMode(rawValue: settings.rdpZoomMode) ?? .fit {
        case .fit: return .fitWindow
        case .fill: return .fill
        case .original: return .original
        }
    }

    private var displaySelectorButton: some View {
        Button { openDisplayPanel() } label: {
            Label(displayChoice.title, systemImage: displayChoice.icon)
                .font(.system(size: 11))
                .padding(.horizontal, 5)
                .frame(height: 22)
                .termFlowIconHover(isActive: showDisplayPanel, cornerRadius: 6)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless).clickableCursor()
        .fixedSize()
        .help("显示：\(displayChoice.title)。动态自适应跟随窗口与显示器；"
              + "固定分辨率/本地画面模式下窗口变化只影响本地呈现。")
        .popover(isPresented: $showDisplayPanel, arrowEdge: .bottom) {
            displayPanel
        }
    }

    /// 对齐用户截图的显示面板：模式 → 分辨率预设/自定义 → Retina → 多显示器。
    private var displayPanel: some View {
        let engine: RDPEngine = session.engine
        let screenCount = RDPScreenCatalog.snapshot().count
        let caps = engine.displayCapabilities
        let multiAvailable = caps.channelAvailable && screenCount >= 2
        let current = engine.desktopSize == .zero
            ? (engine.initialRemoteSize ?? .zero) : engine.desktopSize
        return VStack(alignment: .leading, spacing: 12) {
            RDPPopoverHeader("显示", systemImage: "display") {
                Text("\(Int(current.width))×\(Int(current.height))")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(TermFlowPalette.textSecondary)
            }

            RDPPopoverSectionTitle("画面模式")
            TermFlowStandardSegmentedPicker(
                segments: [RDPDisplayChoice.dynamic, .fitWindow, .original, .fill].map {
                    TermFlowSegment(item: $0,
                                    title: $0.shortTitle,
                                    systemImage: $0.icon)
                },
                selection: displayChoiceBinding)

            Divider()

            RDPPopoverSectionTitle("分辨率")
            RDPPopoverGroup {
                TermFlowSlider(value: resolutionSliderIndexBinding,
                               in: 0...Double(Self.resolutionPresets.count - 1),
                               step: 1,
                               label: "分辨率",
                               showsStepMarkers: true,
                               onEditingChanged: { editing in
                                   guard !editing else { return }
                                   applyResolutionPreset(at: Int(resolutionSliderIndex.rounded()))
                               },
                               valueText: { value in
                                   let preset = Self.resolutionPreset(at: Int(value.rounded()))
                                   return "\(preset.width) × \(preset.height)"
                               })
                    .disabled(engine.displayMode == .multi)
                HStack(spacing: 6) {
                    TermFlowTextField("宽", text: $customWidthText, width: 72, monospaced: true)
                    Text("×").foregroundStyle(TermFlowPalette.textSecondary)
                    TermFlowTextField("高", text: $customHeightText, width: 72, monospaced: true)
                    Spacer(minLength: 4)
                    TermFlowSecondaryButton("应用") {
                        if let width = Int(customWidthText), let height = Int(customHeightText) {
                            applyResolutionPreset(width: width, height: height)
                        }
                    }
                    .disabled(!customResolutionValid || engine.displayMode == .multi)
                }
            }

            Divider()

            RDPPopoverSectionTitle("缩放与性能")
            Text("Windows UI 缩放")
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(TermFlowPalette.textSecondary)
            TermFlowStandardSegmentedPicker(
                segments: RDPGeometryMath.UIScaleOption.allCases.map {
                    TermFlowSegment(item: $0, title: $0.label)
                },
                selection: uiScaleOptionBinding)
            .disabled(engine.displayMode == .multi)

            Text("清晰度与性能")
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(TermFlowPalette.textSecondary)
            TermFlowStandardSegmentedPicker(
                segments: [
                    TermFlowSegment(item: 0, title: "原生"),
                    TermFlowSegment(item: 1920, title: "平衡"),
                    TermFlowSegment(item: 1280, title: "流畅")
                ],
                selection: dynamicQualityBinding)
            .disabled(displayChoice != .dynamic)
            .help("仅动态自适应生效：限制远端长边后本地等比放大，降低带宽与 GPU 负载")

            Divider()

            RDPPopoverSectionTitle("多显示器布局") {
                Text("\(screenCount) 屏")
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textSecondary)
            }
            TermFlowStandardSegmentedPicker(
                segments: monitorSegments(screenCount: screenCount,
                                          multiAvailable: multiAvailable),
                selection: monitorChoiceBinding)
            .help("多屏需要至少 2 台 Mac 显示器且 DisplayControl 通道可用。")
            if engine.displayMode == .multi {
                TermFlowSecondaryButton("刷新布局") {
                    _ = engine.refreshMultiMonitorLayout(primaryID: windowScreenID)
                }
            }
            Text(displayStatusText)
                .font(.system(size: 10))
                .foregroundStyle(displayStatusColor)
                .lineLimit(1)
                .truncationMode(.tail)
                .help(displayStatusText + "\n" + displayPreviewText)
        }
        .modifier(RDPPopoverSurface(width: 340))
    }

    /// 分辨率滑轨档位：按宽高升序排列原有预设，最高档补 4K。
    private static let resolutionPresets: [(width: Int, height: Int)] = [
        (1280, 800), (1366, 768), (1440, 900),
        (1600, 900), (1920, 1080), (2560, 1440),
        (3840, 2160)
    ]

    private static func resolutionPreset(at index: Int) -> (width: Int, height: Int) {
        let clamped = min(max(index, 0), resolutionPresets.count - 1)
        return resolutionPresets[clamped]
    }

    /// 当前远端尺寸命中的档位；未命中时取最接近的一档（拖动前先对齐滑轨位置）。
    private static func closestResolutionPresetIndex(to size: CGSize) -> Int {
        let width = Int(size.width)
        let height = Int(size.height)
        // 尚未拿到远端尺寸时按常见的 1920 × 1080 起步，避免滑轨随机停在最小档
        guard width > 0, height > 0 else {
            return resolutionPresets.firstIndex { $0.width == 1920 && $0.height == 1080 } ?? 0
        }
        if let exact = resolutionPresets.firstIndex(where: {
            $0.width == width && $0.height == height
        }) {
            return exact
        }
        let nearest = resolutionPresets.enumerated().min { lhs, rhs in
            let lhsDistance = abs(lhs.element.width - width) + abs(lhs.element.height - height)
            let rhsDistance = abs(rhs.element.width - width) + abs(rhs.element.height - height)
            return lhsDistance < rhsDistance
        }
        return nearest?.offset ?? 0
    }

    private var resolutionSliderIndexBinding: Binding<Double> {
        Binding(
            get: { resolutionSliderIndex },
            set: { newValue in
                let clamped = min(max(newValue.rounded(), 0),
                                  Double(Self.resolutionPresets.count - 1))
                resolutionSliderIndex = clamped
            }
        )
    }

    private func applyResolutionPreset(at index: Int) {
        let preset = Self.resolutionPreset(at: index)
        applyResolutionPreset(width: preset.width, height: preset.height)
    }

    private var customResolutionValid: Bool {
        guard let width = Int(customWidthText), let height = Int(customHeightText) else {
            return false
        }
        return (200...8192).contains(width) && (200...8192).contains(height)
    }

    private var uiScaleOptionBinding: Binding<RDPGeometryMath.UIScaleOption> {
        Binding(
            get: { RDPGeometryMath.UIScaleOption(rawValue: settings.rdpUIScalePercent) ?? .auto },
            set: { option in
                settings.rdpUIScalePercent = option.rawValue
                applyUIScaleChange()
            }
        )
    }

    private var dynamicQualityBinding: Binding<Int> {
        Binding(
            get: { settings.rdpDynamicMaxDimension },
            set: { value in
                settings.rdpDynamicMaxDimension = value
            }
        )
    }

    private func applyUIScaleChange() {
        if settings.rdpAutoResolution {
            applyRemoteResolutionNow()
        } else if clampedFixedSize != nil {
            applyFixedResolutionIfNeeded()
        } else {
            reapplyCurrentRemoteSize()
        }
    }

    private func openDisplayPanel() {
        let current = session.engine.desktopSize == .zero
            ? (session.engine.initialRemoteSize ?? .zero) : session.engine.desktopSize
        customWidthText = "\(Int(current.width))"
        customHeightText = "\(Int(current.height))"
        resolutionSliderIndex = Double(
            Self.closestResolutionPresetIndex(to: clampedFixedSize ?? current))
        showDisplayPanel = true
    }

    private func selectDisplayChoice(_ choice: RDPDisplayChoice) {
        if session.engine.displayMode == .multi {
            session.engine.switchToSingleDisplay()
        }
        switch choice {
        case .dynamic:
            settings.rdpAutoResolution = true
            settings.rdpFixedWidth = 0
            settings.rdpFixedHeight = 0
            settings.rdpZoomMode = RDPGeometryMath.ZoomMode.fit.rawValue
            session.engine.isAutoResolutionEnabled = true
            applyRemoteResolutionNow()
        case .fitWindow, .original, .fill:
            settings.rdpAutoResolution = false
            settings.rdpZoomMode = (choice.zoomMode ?? .fit).rawValue
            session.engine.isAutoResolutionEnabled = false
            // 已有固定分辨率预设时按其下发；否则保持当前远端尺寸
            applyFixedResolutionIfNeeded()
        }
    }

    /// 分辨率预设/自定义：切固定分辨率 + 适应窗口呈现（多屏先回单屏）。
    private func applyResolutionPreset(width: Int, height: Int) {
        guard (200...8192).contains(width), (200...8192).contains(height) else { return }
        if session.engine.displayMode == .multi {
            session.engine.switchToSingleDisplay()
        }
        let size = RDPGeometryMath.clampRemote(
            size: CGSize(width: CGFloat(width), height: CGFloat(height)))
        settings.rdpAutoResolution = false
        settings.rdpZoomMode = RDPGeometryMath.ZoomMode.fit.rawValue
        settings.rdpFixedWidth = Int(size.width)
        settings.rdpFixedHeight = Int(size.height)
        session.engine.isAutoResolutionEnabled = false
        session.engine.applyFixedRemoteResolution(size, uiScalePercent: retinaScalePercent)
    }

    private var retinaScalePercent: Int {
        if settings.rdpUIScalePercent == 0 {
            return Int((displayScale * 100).rounded())
        }
        return min(max(settings.rdpUIScalePercent, 100), 500)
    }

    /// 固定分辨率（自动自适应关闭且预设有效）；无效时返回 nil（保持当前远端尺寸）。
    private var clampedFixedSize: CGSize? {
        guard !settings.rdpAutoResolution,
              (200...8192).contains(settings.rdpFixedWidth),
              (150...8192).contains(settings.rdpFixedHeight) else { return nil }
        return RDPGeometryMath.clampRemote(
            size: CGSize(width: CGFloat(settings.rdpFixedWidth),
                         height: CGFloat(settings.rdpFixedHeight)))
    }

    private func applyFixedResolutionIfNeeded() {
        guard session.phase == .connected, session.engine.displayMode == .single,
              let size = clampedFixedSize else { return }
        session.engine.applyFixedRemoteResolution(size, uiScalePercent: retinaScalePercent)
    }

    /// 本地画面模式未选固定预设：按当前远端尺寸重新下发 UI 缩放（Retina 开关生效）。
    private func reapplyCurrentRemoteSize() {
        guard session.phase == .connected, session.engine.displayMode == .single,
              session.engine.desktopSize.width >= 200,
              session.engine.desktopSize.height >= 150 else { return }
        let size = RDPGeometryMath.clampRemote(size: session.engine.desktopSize)
        session.engine.applyFixedRemoteResolution(size, uiScalePercent: retinaScalePercent)
    }

    /// 设置 → 引擎开关同步（固定分辨率/本地画面模式下窗口变化只影响本地呈现）。
    private func syncAutoResolutionFlag() {
        session.engine.isAutoResolutionEnabled = settings.rdpAutoResolution
    }

    // MARK: D 设备（只展示真实通道状态，不做假开关）

    @ViewBuilder
    private var audioButton: some View {
        if showsAudioStatus {
            if session.engine.audioVolumeControlAvailable {
                Button { showAudioPanel = true } label: {
                    RDPToolbarIcon(systemName: session.engine.audioMuted
                                   ? "speaker.slash" : "speaker.wave.2",
                                   color: audioStatusColor)
                }
                .buttonStyle(RDPToolbarIconButtonStyle(isActive: showAudioPanel))
                .clickableCursor()
                .help("共享音频：音量与静音（只影响本机播放）")
                .popover(isPresented: $showAudioPanel, arrowEdge: .bottom) {
                    audioPanel
                }
            } else {
                Label(session.engine.audioState.title, systemImage: "speaker.wave.2")
                    .font(.system(size: 10))
                    .foregroundStyle(audioStatusColor)
                    .fixedSize()
                    .help("音频状态只反映 rdpsnd 通道事件；不会伪造播放进度")
            }
        }
    }

    private var audioPanel: some View {
        let status = audioPanelStatus
        return VStack(alignment: .leading, spacing: 12) {
            RDPPopoverHeader("共享音频", systemImage: "speaker.wave.2") {
                Text(status.title)
                    .font(.system(size: 10))
                    .foregroundStyle(status.color)
            }

            RDPPopoverSectionTitle("音量")
            RDPPopoverGroup {
                HStack(spacing: 8) {
                    Button {
                        let muted = !session.engine.audioMuted
                        session.engine.setAudioMuted(muted)
                        settings.rdpAudioMuted = muted
                    } label: {
                        Image(systemName: session.engine.audioMuted
                              ? "speaker.slash.fill" : "speaker.wave.2.fill")
                            .font(.system(size: 13))
                            .frame(width: 22, height: 22)
                    }
                    .buttonStyle(.borderless).clickableCursor()
                    .help(session.engine.audioMuted ? "取消静音" : "静音")

                    Slider(value: audioVolumeBinding, in: 0...1)
                        .controlSize(.small)
                        .disabled(session.engine.audioMuted)

                    Text("\(Int((session.engine.audioVolume * 100).rounded()))%")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(TermFlowPalette.textSecondary)
                        .frame(width: 34, alignment: .trailing)
                }
            }

            if session.engine.audioState == .unavailable {
                RDPPopoverFooter(text: "音频通道不可用")
            }
        }
        .modifier(RDPPopoverSurface(width: 320))
    }

    private var audioVolumeBinding: Binding<Double> {
        Binding(
            get: { session.engine.audioVolume },
            set: { value in
                session.engine.setAudioVolume(value)
                settings.rdpAudioVolume = value
            }
        )
    }

    /// 面板文案：通道已协商但尚未收到声音时只说明「已就绪」，不谎称正在播放。
    private var audioPanelStatus: (title: String, color: Color) {
        switch session.engine.audioState {
        case .connected: return ("正在播放", TermFlowPalette.statusOK)
        case .waiting:
            return session.phase == .connected
                ? ("通道已就绪", TermFlowPalette.textSecondary)
                : ("等待连接", TermFlowPalette.textSecondary)
        case .unavailable: return ("不可用", TermFlowPalette.statusError)
        case .disabled: return ("已关闭", TermFlowPalette.textSecondary)
        }
    }

    /// 共享目录配置明细（help 提示，不占用工具栏文字）。
    private var driveStatusHelp: String {
        let shares = configuredDriveShares
        guard !shares.isEmpty else {
            return "共享文件夹：添加本机目录后，以 \\\\tsclient\\<共享名> 出现在远程 Windows。"
        }
        let lines = shares.map { "\($0.shareName) → \($0.path)" }
        return "共享文件夹（\(shares.count) 个）：\n" + lines.joined(separator: "\n")
    }

    // MARK: - 多显示器（TF-RDP-DISPLAY-02）

    private var displayStatusColor: Color {
        switch session.engine.displayState {
        case .accepted: return TermFlowPalette.statusOK
        case .failed, .unavailable: return TermFlowPalette.statusWarn
        case .sent, .pending: return .orange
        case .ready: return TermFlowPalette.textSecondary
        }
    }

    private var displayPreviewLayout: RDPMonitorLayout {
        let caps = session.engine.displayCapabilities
        let limit = caps.capsReceived ? caps.maxMonitors : RDPMonitorLayoutCalculator.maxMonitors
        return RDPMonitorLayoutCalculator.makeLayout(
            screens: RDPScreenCatalog.snapshot(), maxMonitors: limit)
    }

    private var displayPreviewText: String {
        let layout = displayPreviewLayout
        guard !layout.monitors.isEmpty else { return "未检测到显示器" }
        return layout.previewLines.joined(separator: "\n")
    }

    /// 只显示真实状态：通道不可用/未确认/被拒绝都如实说明，不伪造“已启用”。
    private var displayStatusText: String {
        guard let engine = session.engine else { return "会话已释放" }
        let layout = displayPreviewLayout
        let macScreens = layout.monitors.count
        let mode = engine.displayMode == .multi ? "多屏" : "单屏"
        if engine.displayTimedOut, engine.displayState == .sent {
            return "当前 \(mode)：已发送 \(engine.displayMonitorCount) 屏布局，"
                + "3s 内未收到匹配的桌面尺寸回读（可能被拒绝或忽略）"
        }
        switch engine.displayState {
        case .unavailable:
            return "当前 \(mode)：DisplayControl 通道未连接（多屏不可用）"
        case .pending:
            return "当前 \(mode)：DisplayControl 已连接，等待服务端能力集"
        case .ready:
            let caps = engine.displayCapabilities
            let limit = caps.capsReceived ? "\(caps.maxMonitors)" : "未确认（默认 16）"
            return "当前 \(mode)：DisplayControl 可用 · 服务端上限 \(limit) 屏 · Mac \(macScreens) 屏"
        case .sent:
            return "当前 \(mode)：已发送 \(engine.displayMonitorCount) 屏布局，等待远端确认…"
        case .accepted:
            return "当前 \(mode)：远端已接受 · 请求 "
                + "\(Int(engine.displayRequestedSize.width))×\(Int(engine.displayRequestedSize.height))"
                + " · 实际 \(Int(engine.displayActualSize.width))×\(Int(engine.displayActualSize.height))"
        case .failed:
            return "当前 \(mode)：多屏失败 · " + engine.displayFailureText(engine.displayFailureReason)
        }
    }

    /// 当前 RDP 窗口所在屏幕（主屏标记跟随窗口，而不是固定系统主屏）。
    private var windowScreenID: String? {
        guard let screen = NSApp.keyWindow?.screen ?? NSApp.mainWindow?.screen else { return nil }
        return RDPScreenCatalog.identifier(for: screen)
    }

    @ViewBuilder
    private var displayLayoutMenu: some View {
        if let engine = session.engine {
            let caps = engine.displayCapabilities
            let layout = displayPreviewLayout
            Menu("显示器布局（\(engine.displayMode == .multi ? "多屏" : "单屏")）") {
            Button("单屏（跟随窗口）") { engine.switchToSingleDisplay() }
                .disabled(engine.displayMode == .single)

            Button("多屏（匹配 Mac 显示器）") {
                _ = engine.activateMultiMonitor(primaryID: windowScreenID)
            }
            .disabled(engine.displayMode == .multi
                      || !caps.channelAvailable
                      || layout.monitors.count < 2)

            if engine.displayMode == .multi {
                Button("刷新布局") {
                    _ = engine.refreshMultiMonitorLayout(primaryID: windowScreenID)
                }
            }

            Divider()
            Text(displayStatusText)
            ForEach(Array(layout.previewLines.enumerated()), id: \.offset) { _, line in
                Text(line)
            }
            if layout.truncatedCount > 0 {
                Text("服务端上限不足：\(layout.monitors.count) 屏中 \(layout.truncatedCount) 屏无法发送")
            }
            Text("限制：多屏布局发送到 Windows 的合并虚拟桌面，仍在本窗口渲染；"
                 + "不创建多个 Mac 窗口。是否被服务端接受以尺寸回读为准。")
        }
            .help("DisplayControl 多显示器；仅通道真实可用时可操作")
        }
    }

    // MARK: 传输提示（真实事件）

    @ViewBuilder
    private var transferNotices: some View {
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
                    .truncationMode(.middle)
                    .frame(maxWidth: 150, alignment: .leading)
                if fileTransferActive, let direction = fileTransferDirection {
                    Button {
                        RDPTransferAdapter.shared.cancelActiveTransfer(direction: direction)
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 10))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Color.orange)
                    .clickableCursor()
                    .help(direction == .upload ? "取消发送" : "取消接收")
                }
            }
            .transition(.opacity)
            .help("RDP 文件剪贴板：上传在远程粘贴时按块发送，下载在收到文件列表后按块接收；进度按真实字节统计")
        }
        if let fileClipNotice {
            Label(fileClipNotice, systemImage: "doc.on.clipboard")
                .font(.system(size: 10))
                .foregroundStyle(Color.orange)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: 180, alignment: .leading)
                .transition(.opacity)
                .help("远端文件列表已到达，正在按需下载；大文件请等待进度完成或点取消。")
        }
    }

    // MARK: 窄窗二级菜单（低频操作收纳）

    private var overflowMenu: some View {
        Menu {
            if session.phase == .connected {
                // 截图 / 录屏 / AI 读屏入口（窄窗口与宽窗口共用同一套真实动作）
                Button("截取整屏并问 AI") { captureVisionImage() }
                Button("框选区域并问 AI") { startVisionRegionSelection() }
                Divider()
                Button("复制截图到剪贴板") { session.copyScreenshot() }
                Button("保存 PNG 截图…") { session.saveScreenshot() }
                Button(session.isRecording ? "停止录制并保存" : "开始录制会话") {
                    session.toggleRecording()
                }
                Divider()
                // 手动兜底仅在上一次自动下发尚未确认时出现（例如 DisplayControl
                // 请求丢失或服务器未重建桌面）；常规路径不占任何入口。
                if session.engine.uiScaleRequestPending != nil {
                    Button("重新下发分辨率与缩放") { applyRemoteResolutionNow() }
                    Divider()
                }
                Text("快捷键：\(keyboardMode == .macHabit ? "本地（⌘ → Ctrl）" : "Windows（⌘ → Win）")")
                Menu("发送按键") {
                    ForEach(RDPSessionTypes.Shortcut.allCases) { shortcut in
                        Button(shortcut.title) { session.engine.sendShortcut(shortcut) }
                    }
                    Divider()
                    Button("将剪贴板按键盘输入") {
                        _ = session.engine.sendClipboardTextAsKeystrokes()
                    }
                }
                Button("释放所有按键") { session.engine.releaseAllRemoteKeys() }
                displayLayoutMenu
                Divider()
            }
            if showsAudioStatus {
                Text("音频：\(session.engine.audioState.title)")
            }
            if session.engine.hasDriveConfiguration {
                Text("共享目录：\(driveShortLabel)")
            }
            Button(isFullscreen ? "退出全屏" : "全屏") { toggleFullscreen() }
                .help("全屏（隐藏全部界面，仅留远端画面；Esc 退出）")
        } label: {
            RDPToolbarIcon(systemName: "ellipsis.circle")
                .frame(minWidth: 26, minHeight: 26)
                .termFlowIconHover(cornerRadius: 6)
                .contentShape(Rectangle())
        }
        .menuIndicator(.hidden).clickableCursor()
        .fixedSize()
        .help("更多：低频操作收在二级菜单（显示/输入/设备/窗口）")
        .accessibilityLabel("更多")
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

    /// 菜单标题：用户选择的档位（auto = 动态自适应）
    private var uiScaleMenuLabel: String {
        let option = RDPGeometryMath.UIScaleOption(rawValue: settings.rdpUIScalePercent) ?? .auto
        return option == .auto ? "动态自适应" : "缩放\(option.label)"
    }

    /// 后随文本：远端实际生效状态（待确认/已生效——如实展示，不假装成功）
    private var uiScaleEffectiveText: String {
        if let pending = session.engine.uiScaleRequestPending {
            return "已请求\(pending)%·待远端确认"
        }
        return "远端\(session.engine.uiScaleEffective)%已生效"
    }
}

/// RDPMetalView 的 SwiftUI 包装（接受键盘焦点 → 远程键鼠直发）
struct RDPMetalRepresentable: NSViewRepresentable {
    let engine: RDPEngine
    let capture: RDPCaptureService?
    // v0.28.38：设置变更（缩放档/画面模式）→ SwiftUI 重渲染 → updateNSView 同步
    @ObservedObject private var settings = TerminalSettings.shared

    func makeNSView(context: Context) -> RDPMetalView {
        let view = RDPMetalView(engine: engine)
        view.applyZoomMode(RDPGeometryMath.ZoomMode(rawValue: settings.rdpZoomMode) ?? .fit)
        if let capture {
            view.onFrameCaptured = { base, width, height, stride in
                capture.captureFrame(base: base, width: width, height: height, stride: stride)
            }
        }
        return view
    }

    func updateNSView(_ view: RDPMetalView, context: Context) {
        // 画面模式即时切换（无新帧也重绘）；缩放档/设置变化后按当前窗口重算远端目标
        view.applyZoomMode(RDPGeometryMath.ZoomMode(rawValue: settings.rdpZoomMode) ?? .fit)
        view.refreshRemoteResolution()
    }

    /// 视图销毁：解除帧回调、停合成帧定时器。在途 GPU 工作由 Metal 自行完成，
    /// 不等待、不销毁会话（会话生命周期由 openTabs/引擎负责）。
    static func dismantleNSView(_ nsView: RDPMetalView, coordinator: ()) {
        nsView.onFrameCaptured = nil
        nsView.shutdown()
    }
}

// MARK: - RDP 工具栏 / 浮层统一视觉

/// 工具栏图标按钮：与 SSH 会话工具行共用同一套语义（`termFlowIconHover`）：
/// 26×26 命中区、圆角 8；悬停提亮前景，激活用强调色，禁用降透明度。
private struct RDPToolbarIconButtonStyle: ButtonStyle {
    var isActive: Bool = false
    @State private var hovering = false
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(foreground)
            .frame(minWidth: 26, minHeight: 26)
            .background(
                RoundedRectangle(cornerRadius: TermFlowControlTokens.radiusMD, style: .continuous)
                    .fill(fill(pressed: configuration.isPressed))
            )
            .contentShape(RoundedRectangle(cornerRadius: TermFlowControlTokens.radiusMD,
                                          style: .continuous))
            .opacity(isEnabled ? 1 : 0.45)
            .onHover { hovering = $0 }
            .animation(.easeOut(duration: 0.12), value: hovering)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }

    private var foreground: Color {
        if isActive { return TermFlowPalette.accent }
        return hovering ? TermFlowPalette.textPrimary : TermFlowPalette.textSecondary
    }

    private func fill(pressed: Bool) -> Color {
        if pressed { return TermFlowPalette.textPrimary.opacity(0.14) }
        if isActive { return TermFlowPalette.accent.opacity(0.14) }
        return hovering ? TermFlowPalette.textPrimary.opacity(0.06) : .clear
    }
}

private struct RDPToolbarIcon: View {
    let systemName: String
    /// 传 nil 时继承按钮样式的前景（悬停/激活自动变色）；
    /// 状态色（音频 / 共享 / 录制）仍显式传入。
    var color: Color? = nil

    var body: some View {
        if let color {
            image.foregroundStyle(color)
        } else {
            image
        }
    }

    private var image: some View {
        Image(systemName: systemName)
            .font(.system(size: 13, weight: .regular))
            .symbolRenderingMode(.monochrome)
    }
}

/// 浮层标题：14pt 强调色图标 + 13pt 半粗标题，可带右侧控件。
private struct RDPPopoverHeader<Trailing: View>: View {
    let title: String
    let systemImage: String
    var tint: Color
    let trailing: Trailing

    init(_ title: String, systemImage: String,
         tint: Color = TermFlowPalette.accent,
         @ViewBuilder trailing: () -> Trailing) {
        self.title = title
        self.systemImage = systemImage
        self.tint = tint
        self.trailing = trailing()
    }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: systemImage)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(tint)
                .frame(width: 18, alignment: .leading)
            Text(title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(TermFlowPalette.textPrimary)
            Spacer(minLength: 8)
            trailing
        }
    }
}

private extension RDPPopoverHeader where Trailing == EmptyView {
    init(_ title: String, systemImage: String,
         tint: Color = TermFlowPalette.accent) {
        self.init(title, systemImage: systemImage, tint: tint) { EmptyView() }
    }
}

/// 浮层统一容器：16pt 内边距 + 固定宽度。
private struct RDPPopoverSurface: ViewModifier {
    var width: CGFloat = 340

    func body(content: Content) -> some View {
        content
            .padding(16)
            .frame(width: width)
            .background(TermFlowPalette.windowBackground)
    }
}

/// 浮层分组：统一 8pt 圆角、半透明底色与内边距，避免各面板各写一套。
private struct RDPPopoverGroup<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            content
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(TermFlowPalette.panelBackground.opacity(0.55))
        )
    }
}

/// 浮层分组标题：11pt 半粗 + 可选右侧说明，建立统一标题层级。
private struct RDPPopoverSectionTitle<Trailing: View>: View {
    let title: String
    let trailing: Trailing

    init(_ title: String, @ViewBuilder trailing: () -> Trailing) {
        self.title = title
        self.trailing = trailing()
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(TermFlowPalette.textPrimary)
            Spacer(minLength: 8)
            trailing
        }
    }
}

private extension RDPPopoverSectionTitle where Trailing == EmptyView {
    init(_ title: String) { self.init(title) { EmptyView() } }
}

/// 浮层选择行：显示模式、多显示器等共用同一选中态与禁用样式。
/// 浮层标签 + 右侧控件行：开关/下拉统一对齐方式与最小间距。
private struct RDPPopoverControlRow<Control: View>: View {
    let title: String
    var systemImage: String?
    let control: Control

    init(_ title: String, systemImage: String? = nil,
         @ViewBuilder control: () -> Control) {
        self.title = title
        self.systemImage = systemImage
        self.control = control()
    }

    var body: some View {
        HStack(spacing: 8) {
            if let systemImage {
                Label(title, systemImage: systemImage)
                    .font(.system(size: 11))
            } else {
                Text(title).font(.system(size: 11))
            }
            Spacer(minLength: 8)
            control
        }
    }
}

/// 浮层空态：统一图标/标题/说明与虚线容器，避免各面板重复手写。
private struct RDPPopoverEmptyState: View {
    let title: String
    var systemImage: String = "tray"
    let message: String

    var body: some View {
        VStack(spacing: 6) {
            Image(systemName: systemImage)
                .font(.system(size: 18, weight: .light))
                .foregroundStyle(TermFlowPalette.textTertiary)
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(TermFlowPalette.textSecondary)
            Text(message)
                .font(.system(size: 10))
                .foregroundStyle(TermFlowPalette.textTertiary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 20)
        .padding(.horizontal, 14)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(TermFlowPalette.panelBackground.opacity(0.5))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(TermFlowPalette.divider,
                                      style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
                )
        )
    }
}

/// 浮层说明文字：10pt 次级色，统一行距。
private struct RDPPopoverFooter: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 10))
            .foregroundStyle(TermFlowPalette.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
            .lineSpacing(2)
    }
}

/// B5 兼容占位：TermFlowApp 中的 `WindowGroup(id: "rdp-window")` 仍引用此类型/// （B5 文件不可修改）。独立窗口入口已从工具栏移除，本视图不再可达，也不接入
/// 任何会话/引擎；远程桌面统一在会话标签内显示，并可用顶部工具栏原生全屏。
struct RDPStandaloneWindow: View {
    let sessionID: UUID?

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "macwindow.on.rectangle")
                .font(.system(size: 28, weight: .light))
                .foregroundStyle(TermFlowPalette.textTertiary)
            Text("独立窗口已移除")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(TermFlowPalette.textPrimary)
            Text("远程桌面统一在会话标签内显示；顶部工具栏提供原生全屏。")
                .font(.system(size: 11))
                .foregroundStyle(TermFlowPalette.textSecondary)
        }
        .frame(minWidth: 420, minHeight: 240)
        .background(TermFlowPalette.windowBackground)
    }
}

/// 沉浸全屏输入监视：Esc 退出 + 鼠标贴顶边唤出退出按钮。
/// 用本地事件监视器实现，不改变第一响应者，不影响远程键鼠链路。
private struct RDPFullscreenInputMonitor: NSViewRepresentable {
    let isActive: Bool
    let onEscape: () -> Void
    let onTopEdgeHover: (Bool) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        context.coordinator.hostView = view
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.hostView = nsView
        context.coordinator.onEscape = onEscape
        context.coordinator.onTopEdgeHover = onTopEdgeHover
        context.coordinator.setActive(isActive)
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.setActive(false)
    }

    @MainActor
    final class Coordinator {
        weak var hostView: NSView?
        var onEscape: (() -> Void)?
        var onTopEdgeHover: ((Bool) -> Void)?

        private var keyMonitor: Any?
        private var mouseMonitor: Any?
        private var restoredAcceptsMouseMoved: Bool?
        private var lastNearTop = false

        func setActive(_ active: Bool) {
            if active, keyMonitor == nil {
                install()
            } else if !active, keyMonitor != nil {
                teardown()
            }
        }

        private func install() {
            keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                // 本地监视器回调在主线程运行；NSEvent 非 Sendable，只把基础字段带入隔离域
                let keyCode = event.keyCode
                let modifiers = event.modifierFlags
                let windowNumber = event.windowNumber
                guard keyCode == 53,
                      modifiers.intersection([.command, .control, .option]).isEmpty else {
                    return event
                }
                let consumed = MainActor.assumeIsolated { () -> Bool in
                    guard let self, let window = self.hostView?.window,
                          window.windowNumber == windowNumber,
                          window.attachedSheet == nil else { return false }
                    // Esc（不带 ⌘/⌃/⌥）：退出沉浸全屏
                    self.onEscape?()
                    return true
                }
                return consumed ? nil : event
            }
            mouseMonitor = NSEvent.addLocalMonitorForEvents(matching: .mouseMoved) { [weak self] event in
                let windowNumber = event.windowNumber
                let mouseY = NSEvent.mouseLocation.y
                MainActor.assumeIsolated {
                    guard let self, let window = self.hostView?.window,
                          window.windowNumber == windowNumber else { return }
                    let nearTop = mouseY >= window.frame.maxY - 6
                    if nearTop != self.lastNearTop {
                        self.lastNearTop = nearTop
                        self.onTopEdgeHover?(nearTop)
                    }
                }
                return event
            }
            if let window = hostView?.window {
                restoredAcceptsMouseMoved = window.acceptsMouseMovedEvents
                window.acceptsMouseMovedEvents = true
            }
        }

        private func teardown() {
            if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
            if let mouseMonitor { NSEvent.removeMonitor(mouseMonitor) }
            keyMonitor = nil
            mouseMonitor = nil
            if let window = hostView?.window, let previous = restoredAcceptsMouseMoved {
                window.acceptsMouseMovedEvents = previous
            }
            restoredAcceptsMouseMoved = nil
            if lastNearTop {
                lastNearTop = false
                onTopEdgeHover?(false)
            }
        }
    }
}

/// 捕获 RDP 视图的宿主 NSWindow（全屏切换与通知过滤）。
private struct RDPHostWindowReader: NSViewRepresentable {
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

extension Notification.Name {
    /// RDP 视图进入原生全屏：工作区收起导航栏与左右侧栏。
    static let termFlowRDPFullscreenEntered =
        Notification.Name("termflow.rdp.fullscreen.entered")
    /// RDP 视图退出原生全屏：工作区恢复进入前的面板可见性。
    static let termFlowRDPFullscreenExited =
        Notification.Name("termflow.rdp.fullscreen.exited")
}

// MARK: - 工具栏布局与遥测文案（纯逻辑，便于单测）

/// 任务书 A–E 的入口按窗口宽度分档：
/// - wide：全部入口平铺；
/// - narrow：只保留会话状态、分辨率、遥测、断开，其余低频操作进「更多」二级菜单。
/// 阈值按中文标签实测留出的安全余量（比 Netcatty 的 540/820 更宽）。
enum RDPToolbarLayout {
    enum Density: Equatable {
        case wide, compact, narrow
    }

    static func density(for width: CGFloat) -> Density {
        if width < 620 { return .narrow }
        if width < 900 { return .compact }
        return .wide
    }

    /// 状态条上的简短遥测（RTT 测不到就显示 N/A，不省略成 0）
    static func compactTelemetryLabel(rttMs: Int?, fps: Double) -> String {
        let rtt = rttMs.map { $0 <= 0 ? "<1ms" : "\($0)ms" } ?? "RTT N/A"
        return "\(rtt) · \(Int(max(0, fps).rounded()))fps"
    }

    static func rttLabel(_ ms: Int?) -> String {
        guard let ms else { return "N/A" }
        // 内核 RTT 精度 1ms：0 表示已建立但平均值 <1ms（局域网），不是无样本。
        return ms <= 0 ? "<1 ms" : "\(ms) ms"
    }

    /// 手机信号柱：3 格 = 好，2 格 = 中，1 格 = 差；无 RTT 样本时 0 格（不伪造）。
    static func signalLevel(rttMs: Int?) -> Int {
        guard let ms = rttMs else { return 0 }
        switch ms {
        case ..<81: return 3
        case ..<151: return 2
        default: return 1
        }
    }

    static func fpsLabel(_ fps: Double) -> String {
        "\(Int(max(0, fps).rounded())) fps"
    }

    /// 毫秒值；无样本（nil）→ N/A，不把 0 当作有效耗时
    static func msLabel(_ milliseconds: Double?) -> String {
        guard let value = milliseconds, value.isFinite, value >= 0 else { return "N/A" }
        return String(format: "%.1f ms", value)
    }

    static func rateLabel(_ bytesPerSecond: Double?) -> String {
        guard let value = bytesPerSecond, value.isFinite, value >= 0 else { return "N/A" }
        if value < 1024 { return "\(Int(value)) B/s" }
        if value < 1024 * 1024 { return String(format: "%.1f KB/s", value / 1024) }
        return String(format: "%.1f MB/s", value / (1024 * 1024))
    }

    static func byteLabel(_ bytes: UInt64?) -> String {
        guard let bytes else { return "N/A" }
        let value = Double(bytes)
        if value < 1024 { return "\(bytes) B" }
        if value < 1024 * 1024 { return String(format: "%.1f KB", value / 1024) }
        if value < 1024 * 1024 * 1024 { return String(format: "%.1f MB", value / (1024 * 1024)) }
        return String(format: "%.2f GB", value / (1024 * 1024 * 1024))
    }
}

/// 连接质量信号柱（手机信号样式）：只按真实 RTT 填充，
/// 无样本时三格全部置灰，不伪造任何格数。
struct RDPQualitySignalBars: View {
    let level: Int
    let tint: Color

    var body: some View {
        HStack(alignment: .bottom, spacing: 1.5) {
            ForEach(0..<3, id: \.self) { index in
                RoundedRectangle(cornerRadius: 0.7)
                    .fill(index < level ? tint : TermFlowPalette.textTertiary.opacity(0.28))
                    .frame(width: 2.6, height: CGFloat(4 + index * 3))
            }
        }
        .frame(height: 10, alignment: .bottom)
        .accessibilityLabel(level == 0 ? "连接质量未知"
            : (level == 3 ? "连接质量好" : (level == 2 ? "连接质量中等" : "连接质量差")))
    }
}
