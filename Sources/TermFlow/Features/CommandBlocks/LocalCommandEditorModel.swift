import Foundation
import Combine

// MARK: - 本地多行命令编辑器模型（纯本地能力，不依赖远端 Shell Integration）
//
// 输入先在本地完成，按 Enter 时一次性提交整段文本给 SSH 通道；
// 不由客户端拆分命令、不添加 bash -c 包装、不修改换行。

@MainActor
final class LocalCommandEditorModel: ObservableObject {

    enum State: Equatable {
        case idle
        case editing
        case submitting
        case submitted
        case error(String)
    }

    @Published var text: String = ""
    @Published private(set) var state: State = .idle
    @Published private(set) var history: [String] = []

    /// 历史容量（有界）
    var historyLimit: Int = 200

    private var historyCursor: Int?
    /// 正在浏览历史时保存的草稿，按 Down 回到末尾时恢复
    private var draftBeforeHistory: String?

    // MARK: 状态

    func noteTextChanged() {
        guard state != .submitting else { return }
        if case .error = state {
            state = text.isEmpty ? .idle : .editing
        } else {
            state = text.isEmpty ? .idle : .editing
        }
        historyCursor = nil
        draftBeforeHistory = nil
    }

    var errorMessage: String? {
        if case .error(let message) = state { return message }
        return nil
    }

    // MARK: 提交

    /// 原样保留内部换行；仅在末尾缺少换行时补一个提交符。
    var submissionPayload: [UInt8]? {
        if text.isEmpty { return [0x0A] }
        if text.hasSuffix("\n") { return Array(text.utf8) }
        return Array((text + "\n").utf8)
    }

    /// 提交成功返回 true；失败保留文本和编辑状态。
    @discardableResult
    func submit(isConnected: Bool, send: ([UInt8]) -> Void) -> Bool {
        guard isConnected else {
            state = .error("当前会话未连接，命令已保留")
            return false
        }
        guard let payload = submissionPayload else {
            state = .error("没有可提交的内容")
            return false
        }
        state = .submitting
        send(payload)
        rememberSubmitted(text)
        text = ""
        historyCursor = nil
        draftBeforeHistory = nil
        state = .submitted
        return true
    }

    /// 提交被上层拒绝（例如通道已断开）时保留内容
    func markSubmissionFailed(_ message: String) {
        state = .error(message)
    }

    func acknowledgeSubmitted() {
        if state == .submitted { state = text.isEmpty ? .idle : .editing }
    }

    func cancel() {
        text = ""
        state = .idle
        historyCursor = nil
        draftBeforeHistory = nil
    }

    // MARK: 插入（快捷命令 / 补全）

    /// 在末尾插入内容（用于快捷命令插入编辑器，而不是绕过编辑器写远端）
    func insert(_ value: String) {
        guard !value.isEmpty else { return }
        text += value
        state = .editing
        historyCursor = nil
        draftBeforeHistory = nil
    }

    // MARK: 历史导航（本地历史，不冒充远端 readline 历史）

    func recallPrevious() {
        guard !history.isEmpty else { return }
        if historyCursor == nil {
            draftBeforeHistory = text
            historyCursor = history.count - 1
        } else if let cursor = historyCursor, cursor > 0 {
            historyCursor = cursor - 1
        } else {
            return
        }
        if let cursor = historyCursor {
            text = history[cursor]
            state = .editing
        }
    }

    func recallNext() {
        guard let cursor = historyCursor else { return }
        if cursor < history.count - 1 {
            historyCursor = cursor + 1
            text = history[historyCursor!]
        } else {
            historyCursor = nil
            text = draftBeforeHistory ?? ""
            draftBeforeHistory = nil
        }
        state = text.isEmpty ? .idle : .editing
    }

    // MARK: 补全（只从本地历史做前缀补全，不假装远端补全）

    /// 返回可替换当前文本的候选；nil 表示没有依据。
    func historyCompletionCandidate() -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        for candidate in history.reversed() where candidate.hasPrefix(trimmed) && candidate != text {
            return candidate
        }
        return nil
    }

    // MARK: 私有

    private func rememberSubmitted(_ value: String) {
        let command = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !command.isEmpty else { return }
        if history.last != value {
            history.append(value)
        }
        if history.count > historyLimit {
            history.removeFirst(history.count - historyLimit)
        }
    }
}
