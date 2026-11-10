import SwiftUI

/// RDP 工作区标签页（Phase 2）：中央区远程桌面 + 底部状态条。
///
/// 结构与 SFTPBrowserView（.files Tab）同模式：由 TerminalWorkspaceView 的
/// 内容分支承载；生命周期由 appState.openTabs 驱动（关闭 Tab → engine.close）。
struct RDPWorkspaceView: View {
    @ObservedObject var session: RDPNativeSession
    @State private var showDisconnectConfirm = false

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
            // Tab 关闭/切换走 appState.closeSession；此处仅处理视图树移除时的兜底
            if session.phase == .connected || session.phase == .connecting {
                session.close()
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
            }
            Spacer()
            if session.phase == .connected {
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
}

/// RDPMetalView 的 SwiftUI 包装（接受键盘焦点 → 远程键鼠直发）
struct RDPMetalRepresentable: NSViewRepresentable {
    let engine: RDPNativeEngine

    func makeNSView(context: Context) -> RDPMetalView {
        RDPMetalView(engine: engine)
    }

    func updateNSView(_ view: RDPMetalView, context: Context) {}
}
