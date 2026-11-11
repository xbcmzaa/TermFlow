import SwiftUI

/// RDP 工作区标签页（Phase 2）：中央区远程桌面 + 底部状态条。
///
/// 结构与 SFTPBrowserView（.files Tab）同模式：由 TerminalWorkspaceView 的
/// 内容分支承载；生命周期由 appState.openTabs 驱动（关闭 Tab → engine.close）。
struct RDPWorkspaceView: View {
    @ObservedObject var session: RDPNativeSession
    @EnvironmentObject private var appState: AppState
    @Environment(\.openWindow) private var openWindow
    @State private var showDisconnectConfirm = false
    // v0.28.38：RDP 显示设置（缩放档/画面模式）——状态栏菜单读写并驱动重算
    @ObservedObject private var settings = TerminalSettings.shared

    var body: some View {
        VStack(spacing: 0) {
            // 中央区：远程画面（connecting 态显示进度）
            ZStack {
                switch session.phase {
                case .connecting:
                    connectingCard
                case .connected:
                    RDPMetalRepresentable(engine: session.engine)
                        .id(session.id)
                case .disconnected:
                    stateCard(icon: "arrow.down.circle", title: "连接已断开",
                              tint: .secondary)
                case .failed(let message):
                    stateCard(icon: "exclamationmark.triangle.fill", title: "连接失败",
                              detail: message, tint: .red)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.black)

            statusBar
        }
        .onDisappear {
            // Tab 关闭/切换走 appState.closeSession；此处仅处理视图树移除时的兑底。
            // 拖出独立窗口（isDetached）：移动语义——引擎由独立窗口接管，不关
            guard !session.isDetached,
                  session.phase == .connected || session.phase == .connecting else { return }
            session.close()
        }
        // 图层冲突专项诊断（TERMFLOW_RDP_LAYERDUMP=1）：连接稳定后自动 dump
        // 整窗 NSView/CALayer 层级 + 自截图全窗 PNG 到 ~/Desktop/termflow-rdp-dump/
        //（同 tag 幂等；延时 3s 等首帧与玻璃效果渲染稳定）
        .onChange(of: session.phase) { _, phase in
            if phase == .connected {
                RDPViewHierarchyDiagnostics.dumpWindowHierarchyOnce(tag: "connected")
            }
        }
    }

    // MARK: 状态卡

    private var connectingCard: some View {
        VStack(spacing: 14) {
            ProgressView()
                .controlSize(.large)
            Text("正在连接 \(session.config.host):\(session.config.port)…")
                .font(.system(size: 13))
                .foregroundStyle(TermFlowPalette.textSecondary)
            Text("FreeRDP 3.33.0 · 原生渲染")
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(TermFlowPalette.textTertiary)
        }
        .padding(40)
    }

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
            if session.phase != .connecting {
                Button("重新连接") { session.reconnect() }
                    .buttonStyle(.borderedProminent)
            }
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
                // v0.28.38：Windows UI 缩放档（菜单标题=用户选择；后随文本=远端实际生效，
                // 二者必须区分展示——用户批复二.4）
                Menu {
                    Button("自动（跟随显示器 Retina 倍率）") {
                        settings.rdpUIScalePercent = RDPGeometryMath.UIScaleOption.auto.rawValue
                    }
                    Divider()
                    ForEach([125, 150, 175, 200], id: \.self) { percent in
                        Button("\(percent)%") { settings.rdpUIScalePercent = percent }
                    }
                } label: {
                    Label(uiScaleMenuLabel, systemImage: "arrow.up.left.and.arrow.down.right")
                        .font(.system(size: 11))
                }
                .menuIndicator(.hidden)
                .fixedSize()
                .foregroundStyle(TermFlowPalette.textSecondary)
                .help("Windows UI 缩放（经 Display Control 下发）。自动 = 当前显示器 Retina 倍率（2x 屏即 200%）")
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
                .menuIndicator(.hidden)
                .fixedSize()
                .foregroundStyle(TermFlowPalette.textSecondary)
                .help("本地画面缩放模式：Fit 保持比例完整显示 / Fill 填满裁切 / 100% 原始像素。不影响远程分辨率。")
            }
            Spacer()
            if session.phase == .connected {
                // Phase 4：拖出独立窗口（移动语义——Tab 移除、引擎由窗口接管）
                Button {
                    appState.detachRDPSession(session)
                    openWindow(id: "rdp-window", value: session.id)
                } label: {
                    Label("独立窗口", systemImage: "arrow.up.left.and.arrow.down.right")
                        .font(.system(size: 11))
                }
                .buttonStyle(.borderless)
                .foregroundStyle(TermFlowPalette.textSecondary)
                .help("将远程桌面移到独立窗口（原标签页移除，连接不中断）")
                Button {
                    showDisconnectConfirm = true
                } label: {
                    Label("断开", systemImage: "xmark.circle")
                        .font(.system(size: 11))
                }
                .buttonStyle(.borderless)
                .foregroundStyle(TermFlowPalette.textSecondary)
                .help("断开远程桌面连接")
                .confirmationDialog("断开与 \(session.config.host) 的连接？",
                                    isPresented: $showDisconnectConfirm, titleVisibility: .visible) {
                    Button("断开", role: .destructive) { session.close() }
                    Button("取消", role: .cancel) {}
                }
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
        case .connecting: return .orange
        case .connected: return .green
        case .disconnected: return .secondary
        case .failed: return .red
        }
    }

    private var statusText: String {
        switch session.phase {
        case .connecting: return "连接中"
        case .connected: return "已连接"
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
        // 画面模式即时切换（无新帧也重绘）；缩放档变更重算远程目标（去重内置）
        view.applyZoomMode(RDPGeometryMath.ZoomMode(rawValue: settings.rdpZoomMode) ?? .fit)
        view.refreshRemoteResolution()
    }
}

/// RDP 独立窗口（Phase 4）：拖出的远程桌面——RDPWorkspaceView 复用（状态卡/
/// 状态条/键盘/剪贴板同一路径）；窗口关闭时断开引擎并移除登记。
/// 注：断开/失败后的「重新连接」经 AppState.connect 完整编排后以新标签页承载
///（探针/证书流程不变；独立窗口不承接新会话——首版取舍）。
struct RDPStandaloneWindow: View {
    @EnvironmentObject private var appState: AppState
    let sessionID: UUID?
    @State private var session: RDPNativeSession?

    var body: some View {
        Group {
            if let session {
                RDPWorkspaceView(session: session)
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
        .frame(minWidth: 800, minHeight: 520)
        .task(id: sessionID) { load() }
        .onDisappear {
            // 窗口关闭（含 app 退出）：断开 + 移除登记；RDPWorkspaceView 的
            // onDisappear 因 isDetached 跳过 close，由此处统一收尾
            if let session, session.phase == .connected || session.phase == .connecting {
                appState.closeDetachedRDPSession(session)
            }
        }
    }

    private func load() {
        guard let sessionID, let s = appState.rdpDetachedSessions[sessionID] else { return }
        session = s
    }
}
