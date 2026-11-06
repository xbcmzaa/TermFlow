import AppKit
import SwiftUI
import RoyalVNCKit

// MARK: - 显示容器（Retina 感知）

/// 承载 VNCCAFramebufferView 的容器。
///
/// Retina 说明：
/// - RoyalVNCKit 的 framebuffer 视图按「1 远端像素 = 1 点」绘制（Metal layer 的 drawableSize 固定为远端分辨率）。
/// - 因此在「适应窗口」模式下，窗口尺寸若取 `远端分辨率 / backingScaleFactor`，内容正好 1 远端像素 ≈ 1 物理像素，
///   在 Retina 上即为原生清晰度；窗口再大则由内部 `scaleRatio` 限制为不放大（保持清晰、居中留边）。
/// - 「实际大小」模式保持 1 点 = 1 远端像素（传统语义，Retina 下为 2x 放大）。
final class VNCDisplayContainer: NSView {
    private(set) var framebufferView: VNCCAFramebufferView?
    private(set) var framebufferSize: CGSize = .zero
    var displayMode: String = "fit" {
        didSet { needsLayout = true }
    }

    override var isFlipped: Bool { true }

    func install(framebufferView view: VNCCAFramebufferView, size: CGSize) {
        framebufferView?.removeFromSuperview()
        framebufferSize = size
        self.framebufferView = view
        addSubview(view)
        needsLayout = true
        window?.makeFirstResponder(view)
    }

    func clear() {
        framebufferView?.removeFromSuperview()
        framebufferView = nil
        framebufferSize = .zero
    }

    func updateFramebufferSize(_ size: CGSize) {
        framebufferSize = size
        needsLayout = true
    }

    override func layout() {
        super.layout()
        guard let view = framebufferView, framebufferSize.width > 0, framebufferSize.height > 0 else { return }

        if displayMode == "actual" {
            // 实际大小：1 点 = 1 远端像素
            let w = framebufferSize.width
            let h = framebufferSize.height
            view.frame = CGRect(x: max(0, (bounds.width - w) / 2),
                                y: max(0, (bounds.height - h) / 2),
                                width: w, height: h)
        } else {
            // 适应窗口：填满容器，内部等比缩放
            view.frame = bounds
        }
        view.needsLayout = true
    }
}

// MARK: - SwiftUI 桥

struct VNCDisplayRepresentable: NSViewRepresentable {
    let container: VNCDisplayContainer

    func makeNSView(context: Context) -> VNCDisplayContainer { container }
    func updateNSView(_ view: VNCDisplayContainer, context: Context) {}
}

// MARK: - 会话模型

@MainActor
final class VNCWindowModel: NSObject, ObservableObject {
    enum Phase: Equatable {
        case connecting
        case connected
        case failed(String)
        case disconnected
    }

    @Published private(set) var phase: Phase = .connecting
    @Published private(set) var resolutionText: String = "—"

    let config: SessionConfig
    let displayContainer = VNCDisplayContainer()

    private var connection: VNCConnection?
    private var currentFramebuffer: VNCFramebuffer?
    private let password: String
    private let logger = VNCPrintLogger()

    init(config: SessionConfig, password: String) {
        self.config = config
        self.password = password
        displayContainer.displayMode = config.protoSettings.displayMode
        super.init()
    }

    var qualityLabel: String {
        switch config.protoSettings.quality {
        case "high": return "高质量"
        case "low": return "低带宽"
        default: return "均衡"
        }
    }

    var displayModeLabel: String {
        config.protoSettings.displayMode == "actual" ? "实际大小" : "适应窗口"
    }

    /// 建连（窗口 show 之后调用，确保 backingScaleFactor 可用）
    func start() {
        guard connection == nil else {
            connection?.connect()
            return
        }
        phase = .connecting

        let settings = VNCConnection.Settings(
            isDebugLoggingEnabled: false,
            hostname: config.host,
            port: UInt16(clamping: config.port == 0 ? 5900 : config.port),
            isShared: config.protoSettings.shared,
            isScalingEnabled: config.protoSettings.displayMode != "actual",
            useDisplayLink: false,
            inputMode: config.protoSettings.viewOnly ? .none : .forwardKeyboardShortcutsIfNotInUseLocally,
            isClipboardRedirectionEnabled: true,
            colorDepth: Self.colorDepth(for: config.protoSettings.quality),
            frameEncodings: Self.frameEncodings(for: config.protoSettings.quality)
        )

        let connection = VNCConnection(settings: settings, logger: logger)
        connection.delegate = self
        self.connection = connection
        connection.connect()
    }

    func stop() {
        connection?.disconnect()
        connection = nil
        displayContainer.clear()
    }

    func retry() {
        connection?.disconnect()
        connection = nil
        displayContainer.clear()
        start()
    }

    // MARK: 编码/色深映射

    private static func colorDepth(for quality: String) -> VNCConnection.Settings.ColorDepth {
        switch quality {
        case "high": return .depth24Bit
        case "low": return .depth8Bit
        default: return .depth16Bit
        }
    }

    private static func frameEncodings(for quality: String) -> [VNCFrameEncodingType] {
        switch quality {
        case "high":
            // 允许无损压缩优先
            return [.tight, .zrle, .zlib, .hextile]
        case "low":
            // 低带宽：压缩率优先
            return [.tight, .zlib]
        default:
            return VNCFrameEncodingType.defaultFrameEncodings
        }
    }

    fileprivate func installFramebuffer(_ framebuffer: VNCFramebuffer, connection: VNCConnection) {
        let size = framebuffer.cgSize
        if let existing = currentFramebuffer, existing === framebuffer,
           displayContainer.framebufferView != nil {
            displayContainer.updateFramebufferSize(size)
            resolutionText = "\(Int(size.width)) × \(Int(size.height))"
            return
        }
        currentFramebuffer = framebuffer
        let view = VNCCAFramebufferView(frame: .zero,
                                        framebuffer: framebuffer,
                                        connection: connection,
                                        connectionDelegate: self)
        displayContainer.displayMode = config.protoSettings.displayMode
        displayContainer.install(framebufferView: view, size: size)
        resolutionText = "\(Int(size.width)) × \(Int(size.height))"
        NotificationCenter.default.post(name: .vncFramebufferDidChange,
                                        object: self,
                                        userInfo: ["size": size])
    }

    fileprivate static func localizedError(_ raw: String) -> String {
        let lower = raw.lowercased()
        if lower.contains("authentication") || lower.contains("auth") {
            return "VNC 认证失败，请检查密码"
        }
        if lower.contains("connect") || lower.contains("refused") {
            return "无法连接到 VNC 服务器：\(raw)"
        }
        return raw
    }
}

// MARK: - VNCConnectionDelegate

extension VNCWindowModel: VNCConnectionDelegate {
    nonisolated func connection(_ connection: VNCConnection,
                               stateDidChange connectionState: VNCConnection.ConnectionState) {
        let status = connectionState.status
        let errorText = connectionState.error?.localizedDescription
        nonisolated(unsafe) let unsafeError = errorText
        Task { @MainActor [weak self] in
            guard let self else { return }
            switch status {
            case .connecting:
                self.phase = .connecting
            case .connected:
                self.phase = .connected
            case .disconnecting:
                break
            case .disconnected:
                if let text = unsafeError, !text.isEmpty {
                    self.phase = .failed(Self.localizedError(text))
                } else {
                    self.phase = .disconnected
                }
            }
        }
    }

    nonisolated func connection(_ connection: VNCConnection,
                               credentialFor authenticationType: VNCAuthenticationType,
                               completion: @escaping (VNCCredential?) -> Void) {
        nonisolated(unsafe) let password = password
        completion(VNCPasswordCredential(password: password))
    }

    nonisolated func connection(_ connection: VNCConnection,
                               didCreateFramebuffer framebuffer: VNCFramebuffer) {
        nonisolated(unsafe) let fb = framebuffer
        nonisolated(unsafe) let conn = connection
        Task { @MainActor [weak self] in
            self?.installFramebuffer(fb, connection: conn)
        }
    }

    nonisolated func connection(_ connection: VNCConnection,
                               didResizeFramebuffer framebuffer: VNCFramebuffer) {
        nonisolated(unsafe) let fb = framebuffer
        nonisolated(unsafe) let conn = connection
        Task { @MainActor [weak self] in
            self?.installFramebuffer(fb, connection: conn)
        }
    }

    nonisolated func connection(_ connection: VNCConnection,
                               didUpdateFramebuffer framebuffer: VNCFramebuffer,
                               x: UInt16, y: UInt16, width: UInt16, height: UInt16) {
        // 视图自身负责重绘（useDisplayLink = false 时在内部 requestRender）
    }

    nonisolated func connection(_ connection: VNCConnection, didUpdateCursor cursor: VNCCursor) {
        // 视图自身处理光标
    }
}

extension Notification.Name {
    static let vncFramebufferDidChange = Notification.Name("termflow.vnc.framebufferDidChange")
}

// MARK: - 窗口内容

struct VNCWindowContent: View {
    @ObservedObject var model: VNCWindowModel
    @ObservedObject private var settings = TerminalSettings.shared

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                Color.black
                VNCDisplayRepresentable(container: model.displayContainer)
                    .opacity(model.phase == .connected ? 1 : 0)

                if model.phase != .connected {
                    statusOverlay
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            statusBar
        }
        .background(Color.black)
        .preferredColorScheme(settings.colorScheme)
        .onAppear { model.start() }
        .onDisappear { model.stop() }
    }

    @ViewBuilder
    private var statusOverlay: some View {
        VStack(spacing: 12) {
            switch model.phase {
            case .connecting:
                ProgressView()
                    .controlSize(.small)
                Text("正在连接 \(model.config.host)…")
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.85))
            case .failed(let message):
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 26))
                    .foregroundStyle(TermFlowPalette.statusWarn)
                Text(message)
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.9))
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 420)
                Button("重新连接") { model.retry() }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
            case .disconnected:
                Image(systemName: "bolt.horizontal.circle")
                    .font(.system(size: 26))
                    .foregroundStyle(.white.opacity(0.6))
                Text("连接已断开")
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.8))
                Button("重新连接") { model.retry() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            case .connected:
                EmptyView()
            }
        }
        .padding(24)
    }

    private var statusBar: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(statusColor)
                .frame(width: 6, height: 6)
            Text(statusText)
                .font(.system(size: 10))
                .foregroundStyle(TermFlowPalette.textSecondary)
            Spacer()
            Text("\(model.config.host):\(model.config.port)")
                .font(.system(size: 10))
                .foregroundStyle(TermFlowPalette.textTertiary)
            Text("· \(model.resolutionText)")
                .font(.system(size: 10))
                .foregroundStyle(TermFlowPalette.textTertiary)
            Text("· \(model.displayModeLabel)")
                .font(.system(size: 10))
                .foregroundStyle(TermFlowPalette.textTertiary)
            Text("· \(model.qualityLabel)")
                .font(.system(size: 10))
                .foregroundStyle(TermFlowPalette.textTertiary)
        }
        .padding(.horizontal, 10)
        .frame(height: 24)
        .background(TermFlowPalette.bottomBarBackground)
        .overlay(alignment: .top) {
            Rectangle().fill(TermFlowPalette.divider).frame(height: 1)
        }
    }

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
}

// MARK: - 窗口控制器

@MainActor
final class VNCWindowController: NSWindowController, NSWindowDelegate {
    private let model: VNCWindowModel
    private let onClose: () -> Void
    private var framebufferObserver: NSObjectProtocol?
    private var didFitWindow = false

    init(model: VNCWindowModel, onClose: @escaping () -> Void) {
        self.model = model
        self.onClose = onClose

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1000, height: 640),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = model.config.displayName
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 520, height: 380)
        window.contentView = NSHostingView(rootView: VNCWindowContent(model: model))
        window.center()
        super.init(window: window)
        window.delegate = self
        window.setFrameAutosaveName("termflow.vnc.\(model.config.id.uuidString)")

        framebufferObserver = NotificationCenter.default.addObserver(
            forName: .vncFramebufferDidChange,
            object: model,
            queue: .main
        ) { [weak self] note in
            guard let size = note.userInfo?["size"] as? CGSize else { return }
            MainActor.assumeIsolated {
                self?.fitWindowIfNeeded(to: size)
            }
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// Retina 优先：窗口按「远端像素 / 屏幕缩放」定尺寸，令 1 远端像素 ≈ 1 物理像素。
    /// 只在首帧执行一次，之后尊重用户手动调整的窗口大小。
    private func fitWindowIfNeeded(to framebufferSize: CGSize) {
        guard !didFitWindow, let window,
              framebufferSize.width > 0, framebufferSize.height > 0 else { return }
        didFitWindow = true
        guard model.config.protoSettings.displayMode != "actual" else { return }

        let scale = window.backingScaleFactor > 0 ? window.backingScaleFactor : 2
        var width = framebufferSize.width / scale
        var height = framebufferSize.height / scale

        let minWidth: CGFloat = 760
        if width < minWidth {
            let k = minWidth / width
            width *= k
            height *= k
        }
        let maxWidth: CGFloat = 1500
        if width > maxWidth {
            let k = maxWidth / width
            width *= k
            height *= k
        }
        let visible = (window.screen ?? NSScreen.main)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let maxHeight = visible.height - 80
        if height > maxHeight {
            let k = maxHeight / height
            width *= k
            height *= k
        }

        let frame = NSRect(x: window.frame.midX - width / 2,
                           y: window.frame.midY - height / 2,
                           width: width, height: height + 24)
        window.setFrame(frame, display: true, animate: false)
    }

    isolated deinit {
        if let framebufferObserver {
            NotificationCenter.default.removeObserver(framebufferObserver)
        }
    }

    func windowWillClose(_ notification: Notification) {
        model.stop()
        onClose()
    }
}

// MARK: - 凭据输入

/// 非 SSH 协议（VNC / RDP）的密码输入框；取消返回 nil
enum SessionPasswordPrompt {
    @MainActor
    static func ask(title: String, message: String, confirmTitle: String) -> String? {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: confirmTitle)
        alert.addButton(withTitle: "取消")

        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.placeholderString = "密码"
        alert.accessoryView = field
        alert.window.initialFirstResponder = field

        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        return field.stringValue
    }
}