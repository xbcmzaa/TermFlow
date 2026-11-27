import SwiftUI
import AppKit

// MARK: - 本地命令编辑器（纯本地能力，不依赖远端 Shell Integration）

/// NSTextView 子类：只改写与命令提交相关的按键，其余（选择、复制、粘贴、
/// 输入法、光标移动、撤销）全部沿用 AppKit 原生行为。
final class CommandEditorTextView: NSTextView {

    var onSubmit: (() -> Void)?
    var onCancel: (() -> Void)?
    var onInterrupt: (() -> Void)?
    var onEndOfFile: (() -> Void)?
    var onClearScreen: (() -> Void)?
    var onHistoryPrevious: (() -> Void)?
    var onHistoryNext: (() -> Void)?
    /// 返回 true 表示本地补全已处理
    var onTab: (() -> Bool)?

    private var isComposing: Bool { hasMarkedText() }

    override func keyDown(with event: NSEvent) {
        // 输入法组合期间：Enter 只提交候选，不执行命令
        if isComposing {
            super.keyDown(with: event)
            return
        }

        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)

        switch event.keyCode {
        case 36, 76: // Return / 小键盘 Enter
            if flags.contains(.shift) {
                insertNewline(nil)
                return
            }
            if flags.contains(.command) || flags.contains(.option) || flags.contains(.control) {
                super.keyDown(with: event)
                return
            }
            onSubmit?()
            return
        case 53: // Esc
            onCancel?()
            return
        case 48: // Tab
            if onTab?() == true { return }
            return
        case 115: // Home
            if flags.contains(.shift) {
                super.keyDown(with: event)
            } else {
                moveToBeginningOfLine(nil)
            }
            return
        case 119: // End
            if flags.contains(.shift) {
                super.keyDown(with: event)
            } else {
                moveToEndOfLine(nil)
            }
            return
        case 126: // ↑
            if shouldUseHistory(for: event) {
                onHistoryPrevious?()
                return
            }
        case 125: // ↓
            if shouldUseHistory(for: event) {
                onHistoryNext?()
                return
            }
        default:
            break
        }

        if flags.contains(.control), let key = event.charactersIgnoringModifiers?.lowercased() {
            switch key {
            case "c":
                onInterrupt?()
                return
            case "d":
                onEndOfFile?()
                return
            case "l":
                onClearScreen?()
                return
            default:
                break
            }
        }

        super.keyDown(with: event)
    }

    /// 单行文本时上下键用于本地历史；多行时保留正常光标移动
    private func shouldUseHistory(for event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard !flags.contains(.shift), !flags.contains(.command), !flags.contains(.option) else {
            return false
        }
        return !string.contains("\n")
    }
}

// MARK: - NSViewRepresentable

struct CommandEditorTextViewRepresentable: NSViewRepresentable {

    @ObservedObject var model: LocalCommandEditorModel
    let textColor: NSColor
    let backgroundColor: NSColor
    let onSubmit: () -> Void
    let onCancel: () -> Void
    let onInterrupt: () -> Void
    let onEndOfFile: () -> Void
    let onClearScreen: () -> Void
    let onHistoryPrevious: () -> Void
    let onHistoryNext: () -> Void
    let onTab: () -> Bool

    func makeCoordinator() -> Coordinator {
        Coordinator(model: model)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder

        let textView = CommandEditorTextView()
        textView.isRichText = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.allowsUndo = true
        textView.font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        textView.textColor = textColor
        textView.backgroundColor = backgroundColor
        textView.drawsBackground = true
        textView.textContainerInset = NSSize(width: 8, height: 6)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        textView.delegate = context.coordinator
        textView.string = model.text

        textView.onSubmit = onSubmit
        textView.onCancel = onCancel
        textView.onInterrupt = onInterrupt
        textView.onEndOfFile = onEndOfFile
        textView.onClearScreen = onClearScreen
        textView.onHistoryPrevious = onHistoryPrevious
        textView.onHistoryNext = onHistoryNext
        textView.onTab = onTab

        context.coordinator.textView = textView
        scrollView.documentView = textView

        DispatchQueue.main.async {
            textView.window?.makeFirstResponder(textView)
        }
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let textView = context.coordinator.textView else { return }
        textView.onSubmit = onSubmit
        textView.onCancel = onCancel
        textView.onInterrupt = onInterrupt
        textView.onEndOfFile = onEndOfFile
        textView.onClearScreen = onClearScreen
        textView.onHistoryPrevious = onHistoryPrevious
        textView.onHistoryNext = onHistoryNext
        textView.onTab = onTab

        if textView.string != model.text {
            context.coordinator.isApplyingModelText = true
            let selected = textView.selectedRange()
            textView.string = model.text
            let length = (model.text as NSString).length
            textView.setSelectedRange(NSRange(location: min(selected.location, length), length: 0))
            context.coordinator.isApplyingModelText = false
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        let model: LocalCommandEditorModel
        weak var textView: CommandEditorTextView?
        /// 程序化回写文本时不要污染历史导航游标
        var isApplyingModelText = false

        init(model: LocalCommandEditorModel) {
            self.model = model
        }

        func textDidChange(_ notification: Notification) {
            guard !isApplyingModelText, let textView else { return }
            model.text = textView.string
            model.noteTextChanged()
        }
    }
}

// MARK: - 编辑器条（SwiftUI）

struct CommandEditorBar: View {

    @ObservedObject var model: LocalCommandEditorModel
    let theme: TerminalTheme
    let isConnected: Bool
    /// 原样写入 SSH 通道的字节（已包含提交换行）
    let send: ([UInt8]) -> Void
    let onInterrupt: () -> Void
    let onEndOfFile: () -> Void
    let onClearScreen: () -> Void
    /// 提交后把键盘焦点还给终端：没有可靠的命令结束信号时，
    /// sudo 密码、嵌套 SSH、交互程序等 prompt 必须直接收到后续按键。
    let onSubmitted: () -> Void

    private var statusText: String {
        switch model.state {
        case .idle: return "等待输入"
        case .editing: return "编辑中"
        case .submitting: return "提交中…"
        case .submitted: return "已提交"
        case .error(let message): return message
        }
    }

    private var statusColor: Color {
        switch model.state {
        case .error: return TermFlowPalette.statusError
        case .submitted: return TermFlowPalette.statusOK
        case .submitting: return TermFlowPalette.statusWarn
        default: return TermFlowPalette.textTertiary
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "text.append")
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.accent)
                Text("命令编辑")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(TermFlowPalette.textPrimary)
                Text(statusText)
                    .font(.system(size: 9.5))
                    .foregroundStyle(statusColor)
                    .lineLimit(1)
                Spacer(minLength: 6)
                Text("Enter 执行 · ⇧Enter 换行 · ↑↓ 历史 · Esc 关闭")
                    .font(.system(size: 9))
                    .foregroundStyle(TermFlowPalette.textTertiary)
            }
            .padding(.horizontal, 10)
            .frame(height: 22)

            CommandEditorTextViewRepresentable(
                model: model,
                textColor: theme.nsForegroundColor,
                backgroundColor: theme.nsBackgroundColor,
                onSubmit: { submit() },
                onCancel: { model.cancel() },
                onInterrupt: onInterrupt,
                onEndOfFile: onEndOfFile,
                onClearScreen: onClearScreen,
                onHistoryPrevious: { model.recallPrevious() },
                onHistoryNext: { model.recallNext() },
                onTab: { applyCompletion() }
            )
            .frame(height: 64)

            Rectangle()
                .fill(TermFlowPalette.divider)
                .frame(height: 1)
        }
        .background(Color(nsColor: theme.nsBackgroundColor))
        .overlay(alignment: .top) {
            Rectangle().fill(TermFlowPalette.divider).frame(height: 1)
        }
    }

    private func submit() {
        guard model.submit(isConnected: isConnected, send: { bytes in send(bytes) }) else { return }
        // 提交后立即交还键盘焦点，避免远端 prompt（sudo 密码/嵌套 SSH 等）收不到输入；
        // 需要继续本地编辑时点击编辑器即可重新获得焦点。
        onSubmitted()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
            model.acknowledgeSubmitted()
        }
    }

    private func applyCompletion() -> Bool {
        guard let candidate = model.historyCompletionCandidate() else { return false }
        model.text = candidate
        model.noteTextChanged()
        return true
    }
}
