import SwiftUI
import AppKit
import SwiftTerm

/// Telnet / 串口通用终端窗口内容（SwiftTerm + 底部状态条）
struct RawTerminalHostView<Session: RawTerminalSession & ObservableObject>: View {
    @ObservedObject var session: Session
    @ObservedObject private var settings = TerminalSettings.shared

    private var theme: TerminalTheme {
        settings.effectiveTheme(
            serverThemeID: "",
            sessionOverrideID: session.config.themeID.isEmpty ? nil : session.config.themeID
        )
    }

    var body: some View {
        VStack(spacing: 0) {
            RawTerminalSurface(session: session, settings: settings, theme: theme)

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
                if session.config.proto == .serial {
                    Text("· \(session.config.protoSettings.baudRate) bps")
                        .font(.system(size: 10))
                        .foregroundStyle(TermFlowPalette.textTertiary)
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
        .preferredColorScheme(settings.colorScheme)
        .onAppear { session.start() }
        .onDisappear { session.disconnect() }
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

    func makeCoordinator() -> Coordinator {
        Coordinator(session: session)
    }

    func makeNSView(context: Context) -> TerminalView {
        var options = TerminalOptions.default
        options.cursorStyle = CursorStyle(tagName: settings.swiftTermCursorStyle()) ?? .blinkBlock
        options.scrollback = settings.scrollbackLines   // v0.28.14：设置「终端 › 滚动」回滚行数
        let view = TermFlowTerminalView(frame: .zero, font: settings.font, options: options)
        context.coordinator.view = view
        view.terminalDelegate = context.coordinator
        applyAppearance(to: view)
        session.attachOutputSink { [weak view] bytes in
            view?.feed(byteArray: bytes[...])
        }
        return view
    }

    func updateNSView(_ view: TerminalView, context: Context) {
        applyAppearance(to: view)
    }

    static func dismantleNSView(_ view: TerminalView, coordinator: Coordinator) {
        coordinator.view = nil
        coordinator.session.detachOutputSink()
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
        view.selectedTextBackgroundColor = theme.nsSelectionColor
        view.selectedTextForegroundColor = theme.nsForegroundColor
        view.lineSpacing = max(0.9, min(1.8, settings.lineHeight))
        view.linkHighlightMode = .hover
        view.requestRedraw()
    }

    @MainActor
    final class Coordinator: NSObject, TerminalViewDelegate {
        weak var view: TerminalView?
        let session: Session

        init(session: Session) {
            self.session = session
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
                self.session.send(bytes)
            }
        }

        nonisolated func scrolled(source: TerminalView, position: Double) {}

        nonisolated func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
    }
}

// MARK: - 窗口控制器

@MainActor
final class RawSessionWindowController: NSWindowController, NSWindowDelegate {
    private let onClose: () -> Void

    init<Content: View>(title: String,
                        size: CGSize = CGSize(width: 1000, height: 680),
                        @ViewBuilder content: () -> Content,
                        onClose: @escaping () -> Void) {
        self.onClose = onClose
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = title
        window.titlebarAppearsTransparent = false
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 720, height: 480)
        window.contentView = NSHostingView(rootView: content())
        window.center()
        super.init(window: window)
        window.delegate = self
        window.setFrameAutosaveName("termflow.raw.\(title)")
        window.makeKeyAndOrderFront(nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func windowWillClose(_ notification: Notification) {
        onClose()
    }
}
