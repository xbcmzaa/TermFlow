import SwiftUI
import SwiftTerm

// MARK: - 真实终端宿主（Phase 3 / v0.10.0）
// SwiftTerm TerminalView ⇄ TerminalSession（v0.7 服务层复用）：
// - 输出：session.attachOutputSink → terminalView.feed（连接先于视图挂载时由 backlog 一次性 flush）
// - 输入：TerminalViewDelegate.send → session.send
// - 广播（v0.11.0）：广播开启时输入同步发到所有已连接终端（appState.broadcast）
// - 尺寸：delegate.sizeChanged → session.resize（PTY 侧同步）
// - OSC 0/2：SwiftTerm 解析 → setTerminalTitle → session.setTitle（标签标题随远端变化）
// - OSC 7：SwiftTerm 解析 → hostCurrentDirectoryUpdate → session.setCurrentDirectory（SFTP/文件栏跟随）

/// 真实终端格：格头（会话/状态/OSC 7 目录）+ SwiftTerm 宿主 + 连接状态浮层 + 补全弹窗
struct RealTerminalPane: View {
    @ObservedObject var session: TerminalSession
    /// 广播调度（v0.11.0：输入同步）
    @ObservedObject var appState: AppState
    /// 恢复态主会话点击“连接”（startRestoredTerminal 原位重连；pane 不需要）
    var onConnectRestored: (() -> Void)?
    @ObservedObject private var settings = TerminalSettings.shared
    /// 本格独立的补全控制器（P2：分屏/多服务器上下文隔离）
    @StateObject private var suggestion: SuggestionController

    init(session: TerminalSession, appState: AppState, onConnectRestored: (() -> Void)? = nil) {
        self.session = session
        self.appState = appState
        self.onConnectRestored = onConnectRestored
        // StateObject wrappedValue 为 autoclosure：首次 body 访问时才建控制器
        _suggestion = StateObject(wrappedValue: SuggestionController(engine: .shared))
    }

    /// 生效主题：会话临时 > 服务器 > 全局
    private var effectiveTheme: TerminalTheme {
        settings.effectiveTheme(serverThemeID: session.config.themeID,
                                sessionOverrideID: session.themeOverrideID)
    }

    var body: some View {
        VStack(spacing: 0) {
            paneHeader
            ZStack {
                RealTerminalSurface(
                    session: session,
                    appState: appState,
                    settings: settings,
                    theme: effectiveTheme,
                    suggestionController: suggestion
                )
                stateOverlay
            }
            // P2：补全弹窗（左上原点 overlay，不抢焦点；终端保持 first responder）
            .overlay(alignment: .topLeading) {
                if suggestion.isVisible {
                    CommandSuggestionPopup(controller: suggestion)
                }
            }
        }
        .frame(minWidth: 240, minHeight: 120)
        .background(TermFlowPalette.terminalBackground)
    }

    // MARK: 格头（与 Mock pane 同构：色点 + 标识 + 目录）

    private var paneHeader: some View {
        HStack(spacing: 6) {
            Circle().fill(phaseColor).frame(width: 5, height: 5)
            Text(paneTitle)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(TermFlowPalette.textSecondary)
                .lineLimit(1)
            Spacer()
            Text(session.currentDirectory ?? "")
                .font(.system(size: 9, design: .monospaced))
                .foregroundStyle(TermFlowPalette.textTertiary)
                .lineLimit(1)
                .truncationMode(.middle)
            Text("\(session.columns)×\(session.rows)")
                .font(.system(size: 8, design: .monospaced))
                .foregroundStyle(TermFlowPalette.textTertiary)

            Menu {
                Button("跟随服务器 / 全局") { session.themeOverrideID = nil }
                Divider()
                ForEach(TerminalTheme.builtins) { theme in
                    Button {
                        session.themeOverrideID = theme.id
                    } label: {
                        if effectiveTheme.id == theme.id {
                            Label(theme.name, systemImage: "checkmark")
                        } else {
                            Text(theme.name)
                        }
                    }
                }
            } label: {
                Image(systemName: "paintpalette")
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                    .frame(width: 18, height: 18)
                    .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .menuIndicator(.hidden)
            .help("本会话临时主题（优先于服务器与全局设置）")
        }
        .padding(.horizontal, 10)
        .frame(height: 22)
        .background(TermFlowPalette.panelSubBackground)
        .help("\(session.config.displayName) · \(session.config.authSummary)")
    }

    private var paneTitle: String {
        let base = session.isRestored ? "\(session.title)（恢复）" : session.title
        return base
    }

    private var phaseColor: SwiftUI.Color {
        switch session.phase {
        case .connected: return TermFlowPalette.statusOK
        case .connecting, .reconnecting: return TermFlowPalette.statusWarn
        case .failed: return TermFlowPalette.statusError
        case .idle, .closed: return TermFlowPalette.textTertiary
        }
    }

    // MARK: 连接状态浮层（连接中/失败/恢复待连/已结束）

    @ViewBuilder
    private var stateOverlay: some View {
        switch session.phase {
        case .connected:
            EmptyView()
        case .connecting:
            stateCard(icon: "hourglass", tint: TermFlowPalette.statusWarn,
                      title: "连接中", detail: "\(session.config.host):\(String(session.config.port))")
        case .reconnecting(let attempt):
            stateCard(icon: "arrow.triangle.2.circlepath", tint: TermFlowPalette.statusWarn,
                      title: "重连中（第 \(attempt) 次）", detail: "\(session.config.host):\(String(session.config.port))")
        case .failed(let message):
            VStack(spacing: 10) {
                stateCard(icon: "exclamationmark.triangle", tint: TermFlowPalette.statusError,
                          title: "连接失败", detail: message)
                Button {
                    session.restart()
                } label: {
                    Text("重连")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 4)
                        .background(TermFlowPalette.accent.clipShape(Capsule()))
                }
                .buttonStyle(.plain)
            }
        case .idle:
            if session.isRestored {
                VStack(spacing: 10) {
                    stateCard(icon: "clock.arrow.circlepath", tint: TermFlowPalette.textTertiary,
                              title: "会话已恢复（未连接）", detail: "点击连接重新建立 SSH 通道")
                    if let onConnectRestored {
                        Button(action: onConnectRestored) {
                            Text("连接")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 4)
                                .background(TermFlowPalette.accent.clipShape(Capsule()))
                        }
                        .buttonStyle(.plain)
                    }
                }
            } else {
                EmptyView()
            }
        case .closed:
            stateCard(icon: "checkmark.circle", tint: TermFlowPalette.textTertiary,
                      title: "会话已结束", detail: "远端 shell 已退出")
        }
    }

    private func stateCard(icon: String, tint: SwiftUI.Color, title: String, detail: String) -> some View {
        VStack(spacing: 6) {
            Image(systemName: icon)
                .font(.system(size: 20, weight: .light))
                .foregroundStyle(tint)
            Text(title)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(TermFlowPalette.textPrimary)
            Text(detail)
                .font(.system(size: 10))
                .foregroundStyle(TermFlowPalette.textSecondary)
                .multilineTextAlignment(.center)
        }
        .padding(16)
        .background(TermFlowPalette.panelBackground.opacity(0.92).clipShape(RoundedRectangle(cornerRadius: 10)))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(TermFlowPalette.divider))
        .padding(10)
    }
}

// MARK: - SwiftTerm NSView 桥

struct RealTerminalSurface: NSViewRepresentable {
    let session: TerminalSession
    let appState: AppState
    @ObservedObject var settings: TerminalSettings
    let theme: TerminalTheme
    let suggestionController: SuggestionController

    func makeCoordinator() -> Coordinator {
        Coordinator(session: session, appState: appState, settings: settings,
                     theme: theme, suggestionController: suggestionController)
    }

    func makeNSView(context: Context) -> TerminalView {
        var options = TerminalOptions.default
        options.cursorStyle = CursorStyle(tagName: settings.swiftTermCursorStyle()) ?? .blinkBlock
        // TermFlowTerminalView：语义右键菜单（IP/URL/路径等）+ 命令补全键盘分流
        let view = TermFlowTerminalView(frame: .zero, font: settings.font, options: options)
        context.coordinator.view = view
        view.terminalDelegate = context.coordinator
        applyAppearance(to: view, coordinator: context.coordinator)
        // 补全接线（P2）：控制器拿到 view/session；buffer 变化驱动 refresh；输出打点驱动降级判活
        view.suggestionController = suggestionController
        suggestionController.attach(view: view, session: session)
        view.notifyUpdateChanges = true
        // 输出桥：挂载 sink（backlog flush 由 TerminalSession 负责）
        session.attachOutputSink { [weak view] bytes in
            view?.feed(byteArray: bytes)
            suggestionController.noteOutput()
        }
        return view
    }

    func updateNSView(_ view: TerminalView, context: Context) {
        applyAppearance(to: view, coordinator: context.coordinator)
    }

    static func dismantleNSView(_ view: TerminalView, coordinator: Coordinator) {
        coordinator.view = nil
        coordinator.session.detachOutputSink()
    }

    private func applyAppearance(to view: TerminalView, coordinator: Coordinator) {
        let font = NSFont(name: settings.fontName, size: settings.fontSize)
            ?? NSFont.monospacedSystemFont(ofSize: settings.fontSize, weight: .regular)
        view.font = font

        // ANSI 16 色 → SwiftTerm 自动生成 256 色扩展；TrueColor 由 SGR 38;2/48;2 直接处理
        view.installColors(theme.ansi.map {
            SwiftTerm.Color(red8: UInt16($0.r), green8: UInt16($0.g), blue8: UInt16($0.b))
        })

        view.nativeBackgroundColor = theme.nsBackgroundColor
        view.nativeForegroundColor = theme.nsForegroundColor
        view.caretColor = theme.nsCursorColor
        view.selectedTextBackgroundColor = theme.nsSelectionColor
        view.selectedTextForegroundColor = theme.nsForegroundColor
        view.lineSpacing = max(0.9, min(1.8, settings.lineHeight))
        // URL 交互：悬停即高亮、单击打开（http/https 经 SwiftTerm 安全校验后直接放行）
        view.linkHighlightMode = .hover

        // 语义高亮桥：设置/主题变化时刷新识别快照；挂接/摘除 provider 由
        // TerminalView didSet 触发整屏重绘，配置变化时手动补一次重绘
        let bridge = coordinator.semanticBridge
        let configChanged = bridge.update(settings: settings, theme: theme)
        let provider: (any TerminalSemanticHighlightProvider)? = settings.semanticHighlightEnabled ? bridge : nil
        if view.semanticHighlightProvider !== provider {
            view.semanticHighlightProvider = provider
        } else if configChanged {
            view.requestRedraw()
        }
    }

    // MARK: 委托桥

    @MainActor
    final class Coordinator: NSObject, TerminalViewDelegate {
        weak var view: TerminalView?
        let session: TerminalSession
        let appState: AppState
        /// 补全控制器（rangeChanged → refresh 的桥）
        let suggestionController: SuggestionController
        /// 语义高亮桥（每格一份：开关/主题快照独立，缓存按配置版本隔离）
        let semanticBridge: SemanticHighlightBridge

        init(session: TerminalSession, appState: AppState,
             settings: TerminalSettings, theme: TerminalTheme,
             suggestionController: SuggestionController) {
            self.session = session
            self.appState = appState
            self.suggestionController = suggestionController
            self.semanticBridge = SemanticHighlightBridge(settings: settings, theme: theme)
        }

        nonisolated func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
            Task { @MainActor in
                self.session.resize(cols: newCols, rows: newRows)
            }
        }

        nonisolated func setTerminalTitle(source: TerminalView, title: String) {
            Task { @MainActor in
                self.session.setTitle(title)
            }
        }

        nonisolated func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {
            Task { @MainActor in
                self.session.setCurrentDirectory(directory)
            }
        }

        nonisolated func send(source: TerminalView, data: ArraySlice<UInt8>) {
            let bytes = Array(data)
            Task { @MainActor in
                self.session.send(bytes)
                // 广播模式：输入同步到除本会话外所有已连接终端（含各标签分屏 pane）
                if self.appState.broadcastEnabled, !bytes.isEmpty {
                    self.appState.broadcast(bytes, excluding: self.session.id)
                }
            }
        }

        nonisolated func scrolled(source: TerminalView, position: Double) {}

        nonisolated func rangeChanged(source: TerminalView, startY: Int, endY: Int) {
            // P2：buffer 变化（含键盘回显）驱动补全重建（控制器内部有频控/守卫）
            Task { @MainActor in
                self.suggestionController.refresh()
            }
        }
    }
}
