import Foundation
import Combine

// MARK: - 命令块引擎（每个 Shell 一个，TF-SSH-COMMAND-BLOCKS）
//
// 输入：
//  - 远端输出字节（OSC 133 / 7 解析命令边界）
//  - 用户输入字节（重建本地提交的命令文本；不依赖回显）
// 输出：
//  - 有界命令块快照（纯文本输出，剥离 ANSI）
//
// 关键约束：
//  - 只观察字节流，不修改输出、不接管 Shell、不写 PTY
//  - 没有 Shell Integration 时不产生任何块（不伪造退出码/边界）
//  - 交互式程序（备用屏）期间停止建块
//  - 重连后新一轮输出不会归入旧块

@MainActor
final class CommandBlockEngine: ObservableObject {

    struct Limits: Equatable, Sendable {
        var maxBlocks: Int = 300
        var maxBlockOutputBytes: Int = 1 << 20
        var maxTotalOutputBytes: Int = 12 << 20
        var maxPendingInputBytes: Int = 64 << 10
        var publishInterval: TimeInterval = 0.25

        static let `default` = Limits()
    }

    /// 所属 Shell ID（TerminalSession.id）；由会话在初始化时注入
    var shellID: UUID = UUID()

    @Published private(set) var blocks: [CommandBlock] = []
    /// 是否看到过 OSC 133：为 false 时命令块视图只能提示“未接入 Shell Integration”
    @Published private(set) var integrationActive = false
    @Published private(set) var isAlternateScreen = false
    /// Shell 处于可输入状态（提示符/输入开始后为 true，提交或执行中为 false）
    @Published private(set) var promptReady = false
    /// 当前运行中的块（备用屏/交互式程序期间可能为 nil 但仍属未知状态）
    @Published private(set) var runningBlockID: UUID?

    private let limits: Limits
    private let parser = ShellIntegrationStreamParser()
    private var accumulator = TerminalPlainTextAccumulator()

    private var storedBlocks: [CommandBlock] = []
    private var currentIndex: Int?
    private var sessionEpoch = 0

    /// 本地输入重建（按最后一次换行切分为一次提交）
    private var pendingInput: [UInt8] = []
    private var submittedCommand: String?
    /// 输入是否可如实重建：一旦出现方向键等转义序列，放弃本次命令文本
    /// （宁可没有命令块，也不展示错误的命令内容）
    private var inputReconstructionReliable = true
    /// 0=正常；1=刚读到 ESC；2=正在跳过 CSI（等待 final byte）
    private var inputEscapeState = 0
    /// OSC 7 报告的当前目录（块开始时快照，执行中变化也会更新当前块）
    private var knownWorkingDirectory: String?

    private var publishTask: Task<Void, Never>?

    init(limits: Limits = .default) {
        self.limits = limits
    }

    var isCommandRunning: Bool { currentIndex != nil }

    // MARK: - 生命周期

    /// 新建连接（含重连）：开启新一轮，保留历史块，但旧块的 running 状态必须收尾
    func beginConnection() {
        finishRunningIfNeeded(state: .interrupted)
        sessionEpoch += 1
        isAlternateScreen = false
        promptReady = false
        pendingInput.removeAll()
        submittedCommand = nil
        inputReconstructionReliable = true
        inputEscapeState = 0
        knownWorkingDirectory = nil
        parser.reset()
        publishNow()
    }

    /// 会话断开：结束运行中的块，不把之后的新输出归入旧块
    func markDisconnected() {
        finishRunningIfNeeded(state: .interrupted)
        promptReady = false
        isAlternateScreen = false
        publishNow()
    }

    /// 会话彻底关闭/资源释放：停止节流任务（块数据随后由会话释放）
    func shutdown() {
        publishTask?.cancel()
        publishTask = nil
        markDisconnected()
    }

    // MARK: - 输入

    /// 用户输入字节（键盘、粘贴、快捷命令、本地编辑器提交）
    func noteUserInput(_ data: [UInt8]) {
        guard !isAlternateScreen, !data.isEmpty else { return }

        var body = data[...]
        var terminated = false
        if body.last == 0x0A {
            body = body.dropLast()
            if body.last == 0x0D { body = body.dropLast() }
            terminated = true
        } else if body.last == 0x0D {
            body = body.dropLast()
            terminated = true
        }

        for byte in body {
            if inputEscapeState == 1 {
                inputEscapeState = byte == UInt8(ascii: "[") ? 2 : 0
                continue
            }
            if inputEscapeState == 2 {
                if byte >= 0x40, byte <= 0x7E { inputEscapeState = 0 }
                continue
            }
            switch byte {
            case 0x1B:
                // 方向键/功能键：无法可靠还原 readline 编辑结果
                inputEscapeState = 1
                inputReconstructionReliable = false
            case 0x08, 0x7F:
                removeLastPendingCharacter()
            case 0x15, 0x03, 0x0C:
                pendingInput.removeAll(keepingCapacity: true)
            case 0x0A:
                // 多行编辑/粘贴的内部换行是命令内容，必须原样保留
                guard pendingInput.count < limits.maxPendingInputBytes else { break }
                pendingInput.append(byte)
            case 0x00...0x1F:
                // 其余控制字节（Ctrl 组合等）不参与文本重建；不猜测其编辑结果
                break
            default:
                guard pendingInput.count < limits.maxPendingInputBytes else { break }
                pendingInput.append(byte)
            }
        }

        if terminated {
            let text = String(decoding: pendingInput, as: UTF8.self)
            submittedCommand = inputReconstructionReliable ? text : nil
            pendingInput.removeAll(keepingCapacity: true)
            inputReconstructionReliable = true
            inputEscapeState = 0
            promptReady = false
        }
    }

    // MARK: - 输出

    func consume(_ data: [UInt8]) {
        guard !data.isEmpty else { return }

        var outputCursor: Int? = currentIndex != nil ? 0 : nil

        parser.consume(data[...]) { event, offset in
            let index = offset - data.startIndex
            switch event {
            case .shellIntegrationSeen:
                if !integrationActive {
                    integrationActive = true
                    schedulePublish(immediate: true)
                }
            case .promptStart, .inputStart:
                promptReady = true
                if currentIndex == nil {
                    schedulePublish()
                }
            case .commandStart:
                beginBlock()
                outputCursor = index
            case .commandFinished(let exitCode):
                if let start = outputCursor, start <= index {
                    appendOutput(data[start..<index])
                }
                finishBlock(exitCode: exitCode)
                outputCursor = nil
            case .workingDirectory(let path):
                updateWorkingDirectory(path)
            case .alternateScreen(let enabled):
                if enabled, let start = outputCursor {
                    appendOutput(data[start..<index])
                    outputCursor = nil
                }
                isAlternateScreen = enabled
                if enabled {
                    // 交互式程序：安全降级，不再把后续输出拆成命令块
                    finishRunningIfNeeded(state: .unknown)
                    promptReady = false
                }
                schedulePublish(immediate: true)
            }
        }

        if let start = outputCursor, start < data.count {
            appendOutput(data[start..<data.count])
            schedulePublish()
        }
    }

    // MARK: - 块构造

    private func beginBlock() {
        // 上一次块没有结束标记：先按 unknown 收尾，避免输出串块
        finishRunningIfNeeded(state: .unknown)

        let command = submittedCommand
        submittedCommand = nil

        // 没有本地输入重建结果时不建块：
        // 一是无法如实给出命令内容；二是部分 shell integration 会在提示符
        // 渲染时额外触发 C（无 D 配对），跳过可避免产生大量空块。
        guard let command, !command.isEmpty else {
            currentIndex = nil
            runningBlockID = nil
            return
        }

        accumulator.reset(maxBytes: limits.maxBlockOutputBytes)
        let block = CommandBlock(
            id: UUID(),
            shellID: shellID,
            sessionEpoch: sessionEpoch,
            command: command,
            workingDirectory: knownWorkingDirectory,
            startedAt: Date(),
            finishedAt: nil,
            exitCode: nil,
            executionState: .running,
            commandSource: .inputStream,
            output: "",
            outputTruncated: false
        )
        storedBlocks.append(block)
        currentIndex = storedBlocks.count - 1
        runningBlockID = block.id
        promptReady = false
        trimBlocksIfNeeded()
        publishNow()
    }

    private func finishBlock(exitCode: Int32?) {
        guard let index = currentIndex else { return }
        var block = storedBlocks[index]
        block.output = accumulator.text
        block.outputTruncated = accumulator.truncated
        block.finishedAt = Date()
        block.exitCode = exitCode
        if let code = exitCode {
            block.executionState = code == 0 ? .succeeded : .failed
        } else {
            block.executionState = .unknown
        }
        storedBlocks[index] = block
        currentIndex = nil
        runningBlockID = nil
        promptReady = true
        trimOutputBudget()
        publishNow()
    }

    private func finishRunningIfNeeded(state: CommandExecutionState) {
        guard let index = currentIndex else { return }
        var block = storedBlocks[index]
        block.output = accumulator.text
        block.outputTruncated = accumulator.truncated
        block.finishedAt = Date()
        block.executionState = state
        storedBlocks[index] = block
        currentIndex = nil
        runningBlockID = nil
        trimOutputBudget()
        schedulePublish(immediate: true)
    }

    private func appendOutput(_ slice: ArraySlice<UInt8>) {
        guard currentIndex != nil else { return }
        accumulator.consume(slice)
    }

    private func updateWorkingDirectory(_ path: String) {
        knownWorkingDirectory = path
        guard let index = currentIndex else { return }
        storedBlocks[index].workingDirectory = path
        schedulePublish()
    }

    // MARK: - 有界存储

    private func trimBlocksIfNeeded() {
        let excess = storedBlocks.count - limits.maxBlocks
        if excess > 0 {
            storedBlocks.removeFirst(excess)
            if let index = currentIndex {
                currentIndex = index - excess >= 0 ? index - excess : nil
            }
        }
        trimOutputBudget()
    }

    /// 总输出超限：从最旧块开始丢弃输出正文（保留命令/状态/路径），
    /// 原始输出仍可在终端 scrollback 中查看。
    private func trimOutputBudget() {
        var total = storedBlocks.reduce(0) { $0 + $1.output.utf8.count }
        guard total > limits.maxTotalOutputBytes else { return }
        for index in storedBlocks.indices {
            guard total > limits.maxTotalOutputBytes else { break }
            guard currentIndex != index else { continue }
            let size = storedBlocks[index].output.utf8.count
            guard size > 0 else { continue }
            storedBlocks[index].output = ""
            storedBlocks[index].outputTruncated = true
            total -= size
        }
    }

    // MARK: - 发布（节流）

    private func publishNow() {
        publishTask?.cancel()
        publishTask = nil
        if let index = currentIndex {
            storedBlocks[index].output = accumulator.text
            storedBlocks[index].outputTruncated = accumulator.truncated
        }
        blocks = storedBlocks
    }

    private func schedulePublish(immediate: Bool = false) {
        if immediate {
            publishNow()
            return
        }
        guard publishTask == nil else { return }
        let interval = limits.publishInterval
        publishTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(max(0.05, interval) * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            self.publishTask = nil
            self.publishNow()
        }
    }

    private func removeLastPendingCharacter() {
        guard let last = pendingInput.last else { return }
        var count = 1
        if last & 0b1000_0000 != 0 {
            while count < 4, pendingInput.count > count,
                  pendingInput[pendingInput.count - count] & 0b1100_0000 == 0b1000_0000 {
                count += 1
            }
        }
        pendingInput.removeLast(min(count, pendingInput.count))
    }
}

// MARK: - 测试辅助

#if DEBUG
extension CommandBlockEngine {
    /// 测试：直接注入块（不经过协议流）
    func debugAppendBlock(_ block: CommandBlock) {
        storedBlocks.append(block)
        trimBlocksIfNeeded()
        publishNow()
    }

    var debugStoredBlocks: [CommandBlock] { storedBlocks }
}
#endif
