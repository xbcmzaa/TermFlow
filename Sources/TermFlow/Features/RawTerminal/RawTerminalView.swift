import SwiftUI
import AppKit
import SwiftTerm

/// Telnet / 串口通用终端窗口内容（SwiftTerm + 底部状态条）
/// v0.31.0：注入 snippetStore 时显示底部快捷命令栏（预置插入终端 + 自定义点击发送）
/// v0.32.0：Phase B 门控挂载——network.* 环境挂载网络设备补全（弹窗 + 键盘分流）
struct RawTerminalHostView<Session: RawTerminalSession & ObservableObject>: View {
    @ObservedObject var session: Session
    var snippetStore: SnippetStore? = nil
    @ObservedObject private var settings = TerminalSettings.shared
    /// v0.32.0：本会话补全控制器（门控在 Surface 接线层：未挂载时键盘 100% 直通）
    @StateObject private var suggestion: SuggestionController = SuggestionController(engine: .shared)

    private var theme: TerminalTheme {
        settings.effectiveTheme(
            serverThemeID: "",
            sessionOverrideID: session.config.themeID.isEmpty ? nil : session.config.themeID
        )
    }

    @State private var showConnectOverlay = false
    /// 串口等瞬时连接：至少展示 0.7s 的连接过程，避免一闪而过
    @State private var holdOverlayUntil: Date?
    /// v0.33.9：本地回显（串口设备不回显时，按键至少能在屏幕上看到）
    @AppStorage("termflow.serial.localEcho") private var serialLocalEcho = false
    /// v0.34.0：零接收检测设置与是否已到提醒时机
    @State private var diagnosticsSettings = SerialDiagnosticsSettings.load()
    @State private var quietHintVisible = false
    @State private var probeTimedOut = false
    /// v0.34.0：设备/驱动快照（IOKit 后台查询；nil 表示尚未取到）
    @State private var deviceSnapshot: SerialDeviceSnapshot?
    @State private var showDiagnostics = false

    private var serial: SerialSession? { session as? SerialSession }

    /// 串口已连接且至今未发生任何收发（观察窗口计时的前提）
    private var serialQuiet: Bool {
        guard let serial else { return false }
        return serial.phase == .connected
            && serial.receivedByteCount == 0
            && serial.transmittedByteCount == 0
    }

    private var showNoDataHint: Bool { quietHintVisible || probeTimedOut }

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                RawTerminalSurface(session: session, settings: settings, theme: theme,
                                   suggestionController: suggestion,
                                   localEcho: serial == nil ? false : serialLocalEcho)
                    .padding(.horizontal, settings.terminalPadding)
                    .background(Color(nsColor: theme.nsBackgroundColor))
                if showConnectOverlay {
                    connectOverlay
                        .transition(.opacity)
                }
            }

            if let serial, showNoDataHint {
                noDataHintBar(serial)
                    .transition(.opacity)
            }

            if let store = snippetStore,
               let context = CommandCenterContext.resolve(for: session.config,
                                                    isConnected: session.statusText == "已连接") {
                RawSessionQuickBar(session: session, store: store, context: context)
            }

            HStack(spacing: 6) {
                Circle()
                    .fill(statusColor)
                    .frame(width: 6, height: 6)
                Text(session.statusText)
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                Spacer()
                Text(session.config.proto.label)
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                if session.config.proto == .telnet {
                    Text("· \(session.config.protoSettings.terminalEncoding)")
                        .font(.system(size: 10))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                }
                if let serial = session as? SerialSession {
                    Text("· \(serial.baudRateText)")
                        .font(.system(size: 10))
                        .foregroundStyle(serial.baudRateMismatch
                                         ? TermFlowPalette.statusWarn
                                         : TermFlowPalette.textTertiary)
                        .help(serial.baudRateMismatch
                              ? "驱动实际波特率 \(serial.baudRateText)，与配置 \(serial.config.protoSettings.baudRate) bps 不一致，通常会导致乱码"
                              : "驱动已确认波特率")
                    Text("· 接收 \(serial.receivedByteCountText)")
                        .font(.system(size: 10))
                        .foregroundStyle(serial.hasReceivedData
                                         ? TermFlowPalette.textSecondary
                                         : TermFlowPalette.textTertiary)
                        .help("本次连接已从设备收到的字节数")
                    Button {
                        showDiagnostics.toggle()
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "stethoscope")
                                .font(.system(size: 9, weight: .semibold))
                            Text("诊断")
                                .font(.system(size: 10))
                        }
                        .foregroundStyle(TermFlowPalette.textSecondary)
                    }
                    .buttonStyle(.borderless)
                    .help("查看 USB 芯片、驱动绑定与收发统计")
                    .popover(isPresented: $showDiagnostics, arrowEdge: .bottom) {
                        diagnosticsPanel(serial)
                    }
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 24)
            .background(TermFlowPalette.bottomBarBackground)
            .overlay(alignment: .top) {
                Rectangle().fill(TermFlowPalette.divider).frame(height: 1)
            }
        }
        .background(Color(nsColor: theme.nsBackgroundColor))
        // v0.32.0 Phase B：补全弹窗 overlay（与 RealTerminalPane 同模式——挂在
        // 全域坐标系 ZStack 上，不抢焦点，终端保持 first responder）
        .overlay(alignment: .topLeading) {
            if suggestion.isVisible {
                CommandSuggestionPopup(controller: suggestion)
            }
        }
        .preferredColorScheme(settings.colorScheme)
        .onAppear {
            let firstStart = session.connectStage == 0
            session.start()
            if firstStart {
                holdOverlayUntil = Date().addingTimeInterval(0.7)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) {
                    holdOverlayUntil = nil
                    updateConnectOverlay(for: session.connectionPhase)
                }
            }
            updateConnectOverlay(for: session.connectionPhase)
        }
        .onChange(of: session.connectionPhase) { _, phase in
            updateConnectOverlay(for: phase)
        }
        // v0.34.0：零接收检测——按「观察窗口」提醒；只有明确发送测试后超时无回应才判定疑似异常。
        // 串口可能连接被动设备，RX=0 本身不是故障，因此不做任何自动断开。
        .task(id: serialQuiet) {
            guard serialQuiet, diagnosticsSettings.enabled else {
                quietHintVisible = false
                return
            }
            try? await Task.sleep(nanoseconds: UInt64(diagnosticsSettings.observationSeconds * 1_000_000_000))
            guard !Task.isCancelled else { return }
            withAnimation(.easeInOut(duration: 0.15)) { quietHintVisible = true }
        }
        .task(id: serial?.awaitingResponseSince) {
            guard serial?.awaitingResponseSince != nil else {
                probeTimedOut = false
                return
            }
            try? await Task.sleep(nanoseconds: UInt64(diagnosticsSettings.responseTimeoutSeconds * 1_000_000_000))
            guard !Task.isCancelled else { return }
            if serial?.awaitingResponseSince != nil {
                withAnimation(.easeInOut(duration: 0.15)) { probeTimedOut = true }
            }
        }
        .onChange(of: serial?.receivedByteCount) { _, count in
            if (count ?? 0) > 0 {
                quietHintVisible = false
                probeTimedOut = false
            }
        }
        .task(id: serial?.config.protoSettings.serialPath) {
            await refreshDeviceSnapshot()
        }
        // v0.33.0：标签切换不销毁连接——关闭标签由 AppState.close 统一 disconnect
    }

    // MARK: - 已连接但未收到数据（v0.34.0）
    //
    // 如实区分三种情况：设备静默（被动设备正常）、发送测试无回应（疑似通信异常）、
    // PL2303 已知兼容性风险。以 TX/RX 字节计数为证据，不猜测、不伪造内容。

    private func noDataHintBar(_ serial: SerialSession) -> some View {
        let chip = deviceSnapshot?.chip
        let isPL2303 = chip?.isPL2303Family ?? false
        let accent = probeTimedOut ? TermFlowPalette.statusError : TermFlowPalette.statusWarn
        return HStack(spacing: 8) {
            Image(systemName: probeTimedOut ? "exclamationmark.triangle.fill" : "waveform.slash")
                .font(.system(size: 11))
                .foregroundStyle(accent)
            Text(probeTimedOut ? "发送测试后未收到回应" : "已连接，还没有收到设备数据")
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(TermFlowPalette.textSecondary)
            Text(hintDetail(serial: serial, isPL2303: isPL2303))
                .font(.system(size: 10))
                .foregroundStyle(TermFlowPalette.textTertiary)
                .lineLimit(1)
            Spacer(minLength: 4)
            Button("发送测试") {
                serial.sendProbe()
            }
            .buttonStyle(.bordered)
            .buttonBorderShape(.capsule)
            .controlSize(.small)
            .help("发送回车（CR）并开始等待设备回应")
            Button("诊断") {
                showDiagnostics = true
            }
            .buttonStyle(.bordered)
            .buttonBorderShape(.capsule)
            .controlSize(.small)
            .popover(isPresented: $showDiagnostics, arrowEdge: .bottom) {
                diagnosticsPanel(serial)
            }
            Toggle(isOn: $serialLocalEcho) {
                Text("本地回显")
            }
            .toggleStyle(.button)
            .buttonStyle(.bordered)
            .buttonBorderShape(.capsule)
            .controlSize(.small)
            .help("设备不回显时，把按键直接显示在终端上；若设备本身会回显请关闭，避免重复字符")
        }
        .padding(.horizontal, 10)
        .frame(height: 28)
        .background(accent.opacity(0.08))
        .overlay(alignment: .top) {
            Rectangle().fill(TermFlowPalette.divider).frame(height: 1)
        }
    }

    private func hintDetail(serial: SerialSession, isPL2303: Bool) -> String {
        if probeTimedOut {
            return "已发送 CR，\(Int(diagnosticsSettings.responseTimeoutSeconds)) 秒内无任何字节返回；检查 TX/RX、GND、设备状态与波特率"
        }
        if isPL2303 {
            return "该设备使用 PL2303 芯片：部分老型号在 macOS 上能打开但数据不流动，建议回环自检或换 CH340/CP2102 验证"
        }
        return "检查 TX/RX 是否交叉、GND 是否连接、设备是否上电、波特率是否一致（\(serial.lineConfiguration.baudRate) bps）"
    }

    private func diagnosticsPanel(_ serial: SerialSession) -> some View {
        SerialDiagnosticsPanel(
            serial: serial,
            snapshot: deviceSnapshot,
            settings: $diagnosticsSettings,
            onRefresh: { Task { await refreshDeviceSnapshot() } },
            onSendProbe: { serial.sendProbe() }
        )
    }

    /// IOKit 查询放到后台；失败/无结果不影响串口本身（识别失败也不阻止手动输入路径）
    private func refreshDeviceSnapshot() async {
        guard let path = serial?.config.protoSettings.serialPath,
              !path.trimmingCharacters(in: .whitespaces).isEmpty else {
            deviceSnapshot = nil
            return
        }
        let result = await Task.detached(priority: .utility) {
            SerialDeviceInspector.inspect(path: path)
        }.value
        guard !Task.isCancelled else { return }
        deviceSnapshot = result
    }

    // MARK: - 连接过程（v0.33.3）

    private func updateConnectOverlay(for phase: RawConnectionPhase) {
        let holding = holdOverlayUntil.map { Date() < $0 } ?? false
        let visible: Bool
        switch phase {
        case .connecting, .failed: visible = true
        case .connected: visible = holding
        case .idle, .closed: visible = false
        }
        withAnimation(.easeInOut(duration: 0.15)) {
            showConnectOverlay = visible
        }
    }

    private var connectFailure: String? {
        if case .failed(let message) = session.connectionPhase { return message }
        return nil
    }

    private var connectTitle: String {
        session.config.proto == .serial ? "正在连接串口" : "正在连接 Telnet"
    }

    private var connectTarget: String {
        if let serial = session as? SerialSession {
            return "\(serial.config.protoSettings.serialPath) · \(serial.config.protoSettings.baudRate) bps"
        }
        return "\(session.config.host):\(session.config.port)"
    }

    private var connectStages: [String] {
        session.config.proto == .serial
            ? ["打开串口设备", "应用串口参数", "等待设备输出"]
            : ["建立 TCP 连接", "Telnet 选项协商", "等待首屏输出"]
    }

    private var connectOverlay: some View {
        ConnectionProgressOverlay(
            icon: session.config.proto == .serial ? "cable.connector" : "network",
            title: connectTitle,
            target: connectTarget,
            stages: connectStages,
            activeStage: session.connectStage,
            startedAt: session.connectStartedAt,
            logs: session.connectLog,
            failure: connectFailure,
            isCompleted: session.connectionPhase == .connected,
            onCancel: { session.disconnect() },
            onRetry: { session.reconnect() }
        )
    }

    private var statusColor: SwiftUI.Color {
        switch session.statusText {
        case "已连接": return TermFlowPalette.statusOK
        case "连接中…", "打开串口…": return TermFlowPalette.statusWarn
        case "已断开": return TermFlowPalette.textTertiary
        default:
            return session.statusText.hasPrefix("失败") ? TermFlowPalette.statusError : TermFlowPalette.textTertiary
        }
    }
}

// MARK: - SwiftTerm 桥

struct RawTerminalSurface<Session: RawTerminalSession>: NSViewRepresentable {
    let session: Session
    @ObservedObject var settings: TerminalSettings
    let theme: TerminalTheme
    /// v0.32.0：补全控制器（门控在 makeNSView 接线时判定）
    let suggestionController: SuggestionController
    /// v0.33.9：本地回显（仅串口可选；设备不回显时按键仍可见）
    var localEcho: Bool = false

    func makeCoordinator() -> Coordinator {
        Coordinator(session: session, suggestionController: suggestionController)
    }

    func makeNSView(context: Context) -> TerminalView {
        // v0.33.0：标签切换复用同一 Surface（保留 VT 网格/滚动历史）；拆卸后仍持续
        // 接收输出，切回时原位接管——与 SSH TerminalSurfaceRegistry 同语义。
        let acquired = RawSurfaceRegistry.shared.acquire(sessionID: session.id, session: session) {
            var options = TerminalOptions.default
            options.cursorStyle = CursorStyle(tagName: settings.swiftTermCursorStyle()) ?? .blinkBlock
            options.scrollback = settings.scrollbackLines
            return TermFlowTerminalView(frame: .zero, font: settings.font, options: options)
        }
        let view = acquired.view
        context.coordinator.view = view
        context.coordinator.localEcho = localEcho
        view.terminalDelegate = context.coordinator
        applyAppearance(to: view)
        // v0.32.0 Phase B 门控接线：仅 network.* 环境挂载补全（Phase A 结论可靠）；
        // 未挂载时 suggestionController 置 nil——keyDown 100% 直通，零补全开销。
        // 门控只看环境（连接状态由 refresh 的适配器 isConnected 守卫负责）
        view.suggestionController = RawSuggestionController.isEligible(config: session.config)
            ? suggestionController : nil
        if RawSuggestionController.isEligible(config: session.config) {
            suggestionController.attach(view: view, rawSession: session)
        }
        session.attachOutputSink { [weak view, weak suggestionController] bytes in
            view?.feed(byteArray: bytes[...])
            // 补全判活打点：传包大小（小包=击键回显不重置空闲计时，大包=命令输出）
            suggestionController?.noteOutput(byteCount: bytes.count)
        }
        if acquired.reused { view.requestRedraw() }
        return view
    }

    func updateNSView(_ view: TerminalView, context: Context) {
        context.coordinator.localEcho = localEcho
        applyAppearance(to: view)
    }

    static func dismantleNSView(_ view: TerminalView, coordinator: Coordinator) {
        coordinator.view = nil
        // 不摘输出订阅：Surface 进入 detached 池后继续接收输出以保持屏幕内容，
        // 关闭标签时由 AppState.close → RawSurfaceRegistry.purge 统一释放。
        RawSurfaceRegistry.shared.markDetached(sessionID: coordinator.session.id)
    }

    private func applyAppearance(to view: TerminalView) {
        let font = NSFont(name: settings.fontName, size: settings.fontSize)
            ?? NSFont.monospacedSystemFont(ofSize: settings.fontSize, weight: .regular)
        view.font = font
        view.installColors(theme.ansi.map {
            SwiftTerm.Color(red8: UInt16($0.r), green8: UInt16($0.g), blue8: UInt16($0.b))
        })
        view.nativeBackgroundColor = theme.nsBackgroundColor
        view.nativeForegroundColor = theme.nsForegroundColor
        view.caretColor = theme.nsCursorColor
        view.caretTextColor = theme.nsCursorTextColor
        view.selectedTextBackgroundColor = theme.nsSelectionColor
        view.selectedTextForegroundColor = theme.nsSelectionForegroundColor
        view.lineSpacing = max(0.9, min(1.8, settings.lineHeight))
        view.linkHighlightMode = .hover
        view.requestRedraw()
    }

    @MainActor
    final class Coordinator: NSObject, TerminalViewDelegate {
        weak var view: TerminalView?
        let session: Session
        /// v0.32.0：buffer 变化 → 补全刷新（与 RealTerminalSurface 同模式）
        let suggestionController: SuggestionController
        /// v0.33.9：本地回显开关（仅串口由宿主传入 true）
        var localEcho = false

        init(session: Session, suggestionController: SuggestionController) {
            self.session = session
            self.suggestionController = suggestionController
        }

        nonisolated func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
            Task { @MainActor in
                self.session.resize(cols: newCols, rows: newRows)
            }
        }

        nonisolated func setTerminalTitle(source: TerminalView, title: String) {}

        nonisolated func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}

        nonisolated func send(source: TerminalView, data: ArraySlice<UInt8>) {
            let bytes = Array(data)
            Task { @MainActor in
                // 本地回显：先把按键画到屏幕，再写串口（顺序与真实终端一致）
                if self.localEcho {
                    self.view?.feed(byteArray: bytes[...])
                }
                self.session.send(bytes)
            }
        }

        nonisolated func scrolled(source: TerminalView, position: Double) {}

        nonisolated func rangeChanged(source: TerminalView, startY: Int, endY: Int) {
            // v0.32.0：输出/回显驱动补全刷新（网络设备回显路径）
            Task { @MainActor in
                self.suggestionController.refresh()
            }
        }
    }
}

// MARK: - Raw Surface 复用登记表（v0.33.0）
//
// Telnet/串口标签切换时保活 SwiftTerm NSView：VT 网格、滚动历史与备用屏状态
// 随视图存续；每个会话只保留一块 Surface，关闭标签时由 AppState.close 统一 purge。

@MainActor
final class RawSurfaceRegistry {

    static let shared = RawSurfaceRegistry()

    private final class Record {
        let view: TermFlowTerminalView
        weak var session: (any RawTerminalSession)?
        var isAttached: Bool

        init(view: TermFlowTerminalView, session: any RawTerminalSession, isAttached: Bool) {
            self.view = view
            self.session = session
            self.isAttached = isAttached
        }
    }

    private var records: [UUID: Record] = [:]

    private init() {}

    func acquire(sessionID: UUID,
                 session: any RawTerminalSession,
                 build: () -> TermFlowTerminalView) -> (view: TermFlowTerminalView, reused: Bool) {
        prune()
        if let record = records[sessionID] {
            record.session = session
            record.isAttached = true
            record.view.removeFromSuperview()
            return (record.view, true)
        }
        let view = build()
        records[sessionID] = Record(view: view, session: session, isAttached: true)
        return (view, false)
    }

    /// 会话当前登记的 Surface 视图（v0.37.0：全局 ⌘K 面板读取输入行 / 回焦用）
    func surfaceViews(for sessionID: UUID) -> [TermFlowTerminalView] {
        records.values.filter { $0.session?.id == sessionID }.map(\.view)
    }

    func markDetached(sessionID: UUID) {
        records[sessionID]?.isAttached = false
    }

    func purge(sessionID: UUID) {
        records.removeValue(forKey: sessionID)
    }

    /// 会话已释放 → 惰性清理登记（其输出订阅已随会话消失）
    private func prune() {
        records = records.filter { $0.value.session != nil }
    }
}
