import AppKit
import SwiftTerm
import SwiftUI

/// 本机终端 SwiftTerm 宿主：由 SwiftTerm 的 `LocalProcessTerminalView` 直接
/// forkpty + exec 用户 shell（不经过 SSH 内核，也不使用 `Process` 管道）。
struct LocalTerminalPane: NSViewRepresentable {
    @ObservedObject var tab: LocalTerminalTab
    @ObservedObject var settings: TerminalSettings
    let theme: TerminalTheme

    func makeCoordinator() -> Coordinator {
        Coordinator(tab: tab)
    }

    func makeNSView(context: Context) -> LocalProcessTerminalView {
        var options = TerminalOptions.default
        options.termName = "xterm-256color"
        options.cursorStyle = CursorStyle(tagName: settings.swiftTermCursorStyle()) ?? .blinkBlock
        options.scrollback = settings.scrollbackLines
        options.cols = 80
        options.rows = 24

        let view = LocalProcessTerminalView(frame: .zero,
                                           font: settings.font,
                                           options: options)
        context.coordinator.view = view
        view.processDelegate = context.coordinator
        applyAppearance(to: view)

        view.startProcess(executable: tab.shell.path,
                          args: tab.shell.loginArguments,
                          environment: Self.shellEnvironment(for: tab.shell),
                          currentDirectory: tab.cwd)
        context.coordinator.startSessionLogging(observing: view)
        return view
    }

    func updateNSView(_ view: LocalProcessTerminalView, context: Context) {
        applyAppearance(to: view)
    }

    static func dismantleNSView(_ view: LocalProcessTerminalView, coordinator: Coordinator) {
        coordinator.finishSessionLogging(finalView: view)
        coordinator.view = nil
        // 标签关闭/重启：确保子进程随 PTY 一起结束，避免留下孤儿 shell。
        view.terminate()
    }

    private func applyAppearance(to view: LocalProcessTerminalView) {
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

    /// 与 Netcatty 对齐：继承当前进程环境，补 TERM/COLORTERM/SHELL 与 UTF-8 locale，
    /// 删除仅对父进程有意义的 ARGV0。
    static func shellEnvironment(for shell: LocalShell) -> [String] {
        var env = ProcessInfo.processInfo.environment
        env["TERM"] = "xterm-256color"
        env["COLORTERM"] = "truecolor"
        env["TERM_PROGRAM"] = "TermFlow"
        env["SHELL"] = shell.path
        env.removeValue(forKey: "ARGV0")
        if env["LC_ALL"] == nil, env["LC_CTYPE"] == nil, env["LANG"] == nil {
            env["LANG"] = "en_US.UTF-8"
        }
        return env.map { "\($0.key)=\($0.value)" }.sorted()
    }

    @MainActor
    final class Coordinator: NSObject, LocalProcessTerminalViewDelegate {
        weak var view: LocalProcessTerminalView?
        let tab: LocalTerminalTab
        private var logRecorder: LocalTerminalLogRecorder?
        private var logTimer: Timer?

        init(tab: LocalTerminalTab) {
            self.tab = tab
        }

        func startSessionLogging(observing view: LocalProcessTerminalView) {
            self.view = view
            guard logRecorder == nil,
                  let recorder = LocalTerminalLogRecorder(tab: tab) else { return }
            logRecorder = recorder
            // 输出批到达时（解析线程）打标记；空闲时定时器跳过整缓冲抓取，
            // 避免每秒对全部滚动历史做一次分配与比较。
            let flag = recorder.activity
            view.setProcessOutputHandler { flag.mark() }
            let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, let view = self.view, let recorder = self.logRecorder else { return }
                    if recorder.consumeOutputFlag() {
                        recorder.captureHistory(view)
                    }
                }
            }
            RunLoop.main.add(timer, forMode: .common)
            logTimer = timer
        }

        func finishSessionLogging(finalView: TerminalView?) {
            logTimer?.invalidate()
            logTimer = nil
            logRecorder?.finish(finalView: finalView)
            logRecorder = nil
        }

        nonisolated func sizeChanged(source: LocalProcessTerminalView, newCols: Int, newRows: Int) {
            // LocalProcessTerminalView 内部已把尺寸同步给 PTY；这里只保留协议实现。
        }

        nonisolated func setTerminalTitle(source: LocalProcessTerminalView, title: String) {
            Task { @MainActor in
                self.tab.title = title
            }
        }

        nonisolated func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {
            guard let directory, !directory.isEmpty else { return }
            Task { @MainActor in
                self.tab.cwd = directory
            }
        }

        nonisolated func processTerminated(source: TerminalView, exitCode: Int32?) {
            Task { @MainActor in
                self.tab.phase = .exited(exitCode)
                self.finishSessionLogging(finalView: self.view)
            }
        }

        nonisolated func processFailedToStart(source: TerminalView, error: LocalProcessError) {
            Task { @MainActor in
                self.tab.phase = .failed(error.localizedDescription)
                self.finishSessionLogging(finalView: self.view)
            }
        }
    }
}

/// 跨线程的输出活动标记：解析线程置位，主线程消费。
private final class LocalTerminalOutputFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var dirty = true

    func mark() {
        lock.lock(); dirty = true; lock.unlock()
    }

    /// 消费一次：有新输出返回 true 并清零，否则返回 false。
    func consume() -> Bool {
        lock.lock(); defer { lock.unlock() }
        let value = dirty
        dirty = false
        return value
    }
}

/// 本机终端会话日志：按稳定滚动历史增量落盘，结束时补最后一屏。
/// 与 SSH 日志共用 `.log` + sidecar 格式，日志页可直接回放，协议标记为「本地」。
@MainActor
private final class LocalTerminalLogRecorder {
    let url: URL
    nonisolated let activity = LocalTerminalOutputFlag()
    private let logger: SessionTextLogger
    private var lastText = ""
    private var writtenBytes = 0
    private var truncated = false
    private var finished = false
    private let maxBytes = 4 * 1024 * 1024

    /// 是否有新输出待抓取（消费式）。
    func consumeOutputFlag() -> Bool { activity.consume() }

    init?(tab: LocalTerminalTab) {
        guard TerminalSettings.shared.localTerminalLoggingEnabled else { return nil }
        let title = "本机 · \(tab.shell.name)"
        let url = ConnectionLogStore.shared.newLogURL(kind: .local,
                                                      displayName: title,
                                                      sessionID: tab.id,
                                                      ext: "log")
        guard (try? ConnectionLogStore.shared.ensureDirectory(url.deletingLastPathComponent())) != nil,
              let logger = try? SessionTextLogger(url: url) else { return nil }
        self.url = url
        self.logger = logger
        ConnectionLogStore.shared.registerActive(url)
        ConnectionLogArchive.writeLocalSessionMetadata(for: url, title: title, startedAt: Date())
    }

    /// 定时抓取稳定历史（去掉正在输入的提示符行），只追加新增内容。
    func captureHistory(_ view: TerminalView) {
        guard !finished, !truncated else { return }
        let stable = Self.stableHistory(from: view.getBufferAsData(kind: .normal,
                                                                   encoding: .utf8))
        guard !stable.isEmpty, stable != lastText else { return }
        appendDelta(to: stable)
        lastText = stable
    }

    func finish(finalView: TerminalView?) {
        guard !finished else { return }
        if let finalView {
            // 结束时用当前活动屏：全屏程序（vim/top）的最终画面也能回放
            let full = Self.normalized(finalView.getBufferAsData(kind: .active,
                                                                 encoding: .utf8))
            if !full.isEmpty, full != lastText {
                if full.hasPrefix(lastText) {
                    append(String(full.dropFirst(lastText.count)))
                } else {
                    append(Self.snapshotSeparator + full)
                }
            }
        }
        finished = true
        let url = self.url
        ConnectionLogStore.shared.unregisterActive(url)
        logger.finish {
            ConnectionLogArchive.finalizeSessionMetadata(for: url, endedAt: Date())
        }
    }

    private func appendDelta(to text: String) {
        if lastText.isEmpty {
            append(text)
        } else if text.hasPrefix(lastText) {
            append(String(text.dropFirst(lastText.count)))
        } else {
            // 清屏/重排导致历史不连续：插入可读分隔后重画一屏，后续继续增量
            append(Self.snapshotSeparator + text)
        }
    }

    private static let snapshotSeparator = "\n\n──── 画面更新 ────\n"

    private func append(_ text: String) {
        guard !text.isEmpty, !truncated else { return }
        let bytes = Array(text.utf8)
        guard writtenBytes + bytes.count <= maxBytes else {
            truncated = true
            logger.append(Array("\r\n[日志达到大小上限，后续输出不再记录]\r\n".utf8))
            return
        }
        writtenBytes += bytes.count
        logger.append(bytes)
    }

    /// 去掉尾部的实时提示符行与空白行，得到稳定的历史文本。
    private static func stableHistory(from data: Data) -> String {
        var lines = normalized(data).components(separatedBy: "\n")
        while let last = lines.last,
              last.trimmingCharacters(in: .whitespaces).isEmpty {
            lines.removeLast()
        }
        if !lines.isEmpty { lines.removeLast() }
        return lines.joined(separator: "\n")
    }

    private static func normalized(_ data: Data) -> String {
        String(decoding: data, as: UTF8.self)
            .replacingOccurrences(of: "\u{0000}", with: "")
    }
}
