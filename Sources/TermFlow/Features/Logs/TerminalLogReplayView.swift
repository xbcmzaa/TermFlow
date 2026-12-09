import AppKit
import SwiftTerm
import SwiftUI

/// 只读日志回放视图：复用 SwiftTerm 渲染 ANSI，但忽略所有键盘输入。
struct TerminalLogReplayView: NSViewRepresentable {
    let data: Data
    @ObservedObject var settings: TerminalSettings
    let theme: TerminalTheme

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> TerminalView {
        var options = TerminalOptions.default
        options.termName = "xterm-256color"
        options.scrollback = 20_000
        options.cols = 100
        options.rows = 32
        let view = TerminalView(frame: .zero, font: settings.font, options: options)
        view.terminalDelegate = context.coordinator
        context.coordinator.view = view
        applyAppearance(to: view)
        context.coordinator.feed(data, into: view)
        return view
    }

    func updateNSView(_ view: TerminalView, context: Context) {
        applyAppearance(to: view)
        if context.coordinator.loadedByteCount != data.count {
            context.coordinator.feed(data, into: view)
        }
    }

    static func dismantleNSView(_ view: TerminalView, coordinator: Coordinator) {
        coordinator.view = nil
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
        private(set) var loadedByteCount = 0
        private var feedTask: Task<Void, Never>?

        func feed(_ data: Data, into view: TerminalView) {
            feedTask?.cancel()
            loadedByteCount = data.count
            guard !data.isEmpty else { return }
            feedTask = Task { @MainActor [weak view] in
                let chunkSize = 64 * 1024
                var offset = 0
                while offset < data.count {
                    guard !Task.isCancelled, let view else { return }
                    let end = min(offset + chunkSize, data.count)
                    let bytes = [UInt8](data[offset..<end])
                    view.feed(byteArray: bytes[...])
                    offset = end
                    await Task.yield()
                }
            }
        }

        nonisolated func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {}
        nonisolated func setTerminalTitle(source: TerminalView, title: String) {}
        nonisolated func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
        nonisolated func send(source: TerminalView, data: ArraySlice<UInt8>) {}
        nonisolated func scrolled(source: TerminalView, position: Double) {}
        nonisolated func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
    }
}
