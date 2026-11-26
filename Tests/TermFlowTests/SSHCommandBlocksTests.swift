import XCTest
@testable import TermFlow

// MARK: - OSC 133 / OSC 7 解析

final class ShellIntegrationStreamParserTests: XCTestCase {

    private func osc(_ body: String) -> [UInt8] {
        Array(("\u{1B}]" + body + "\u{07}").utf8)
    }

    func testParsesAllOSC133Boundaries() {
        let parser = ShellIntegrationStreamParser()
        var events: [ShellIntegrationEvent] = []
        let stream = osc("133;D;0") + osc("133;A") + osc("133;B") + osc("133;C") + osc("133;D;2")
        parser.consume(stream[...]) { event, _ in events.append(event) }

        XCTAssertTrue(events.contains(.promptStart))
        XCTAssertTrue(events.contains(.inputStart))
        XCTAssertTrue(events.contains(.commandStart))
        XCTAssertTrue(events.contains(.commandFinished(exitCode: 0)))
        XCTAssertTrue(events.contains(.commandFinished(exitCode: 2)))
    }

    func testSequenceSplitAcrossChunks() {
        let parser = ShellIntegrationStreamParser()
        var events: [ShellIntegrationEvent] = []
        parser.consume(Array("\u{1B}]133;".utf8)[...]) { event, _ in events.append(event) }
        XCTAssertTrue(events.isEmpty)
        parser.consume(Array("C\u{07}".utf8)[...]) { event, _ in events.append(event) }
        XCTAssertEqual(events, [.shellIntegrationSeen, .commandStart])
    }

    func testESCBackslashTerminatedOSC() {
        let parser = ShellIntegrationStreamParser()
        var events: [ShellIntegrationEvent] = []
        parser.consume(Array("\u{1B}]133;D;7\u{1B}\\".utf8)[...]) { event, _ in events.append(event) }
        XCTAssertTrue(events.contains(.commandFinished(exitCode: 7)))
    }

    func testParsesOSC7WorkingDirectory() {
        let parser = ShellIntegrationStreamParser()
        var events: [ShellIntegrationEvent] = []
        parser.consume(osc("7;file://host/var/log")[...]) { event, _ in events.append(event) }
        XCTAssertEqual(events, [.workingDirectory("/var/log")])
        XCTAssertEqual(ShellIntegrationStreamParser.fileURLPath("file://h/a%20b"), "/a b")
    }

    func testAlternateScreenModes() {
        let parser = ShellIntegrationStreamParser()
        var events: [ShellIntegrationEvent] = []
        parser.consume(Array("\u{1B}[?1049h".utf8)[...]) { event, _ in events.append(event) }
        parser.consume(Array("\u{1B}[?1049l".utf8)[...]) { event, _ in events.append(event) }
        XCTAssertEqual(events, [.alternateScreen(true), .alternateScreen(false)])
    }

    func testOversizedOSCIsDiscardedWithoutBreakingFollowingOutput() {
        let parser = ShellIntegrationStreamParser()
        var events: [ShellIntegrationEvent] = []
        parser.consume(osc(String(repeating: "x", count: 5000))[...]) { event, _ in events.append(event) }
        parser.consume(osc("133;D;0")[...]) { event, _ in events.append(event) }
        XCTAssertTrue(events.contains(.commandFinished(exitCode: 0)))
    }
}

// MARK: - 纯文本累加器

final class TerminalPlainTextAccumulatorTests: XCTestCase {

    func testStripsANSIAndKeepsNewlines() {
        var acc = TerminalPlainTextAccumulator()
        acc.consume(Array("a\u{1B}[31mb\u{1B}[0m\r\nc".utf8)[...])
        XCTAssertEqual(acc.text, "ab\nc")
    }

    func testCarriageReturnOverwritesCurrentLine() {
        var acc = TerminalPlainTextAccumulator()
        acc.consume(Array("progress 10%\rprogress 90%".utf8)[...])
        XCTAssertEqual(acc.text, "progress 90%")
    }

    func testCRLFSplitAcrossChunksIsStillNewline() {
        var acc = TerminalPlainTextAccumulator()
        acc.consume(Array("line1\r".utf8)[...])
        acc.consume(Array("\nline2".utf8)[...])
        XCTAssertEqual(acc.text, "line1\nline2")
    }
}

// MARK: - 命令块引擎

@MainActor
final class CommandBlockEngineTests: XCTestCase {

    private func osc(_ body: String) -> [UInt8] {
        Array(("\u{1B}]" + body + "\u{07}").utf8)
    }

    /// 一个完整命令：提示符 → 输入 → C → 输出 → D
    private func completeCommand(engine: CommandBlockEngine,
                                 input: String,
                                 echo: String,
                                 output: String,
                                 exitCode: Int32,
                                 cwd: String = "/tmp") {
        engine.noteUserInput(Array((input + "\r").utf8))
        var stream: [UInt8] = []
        stream += osc("133;A")
        stream += osc("7;file://host\(cwd)")
        stream += osc("133;B")
        stream += Array(echo.utf8)
        stream += osc("133;C")
        stream += Array(output.utf8)
        stream += osc("133;D;\(exitCode)")
        engine.consume(stream)
    }

    func testNoShellIntegrationProducesNoBlocks() {
        let engine = CommandBlockEngine()
        engine.noteUserInput(Array("ls\r".utf8))
        engine.consume(Array("total 0\r\n".utf8))
        XCTAssertFalse(engine.integrationActive)
        XCTAssertTrue(engine.blocks.isEmpty)
    }

    func testSuccessfulCommandCapturesCommandOutputCwdAndExitCode() {
        let engine = CommandBlockEngine()
        completeCommand(engine: engine, input: "grep -i error syslog", echo: "grep -i error syslog\r\n",
                        output: "error: x\r\n", exitCode: 0)
        XCTAssertEqual(engine.blocks.count, 1)
        let block = engine.blocks[0]
        XCTAssertEqual(block.command, "grep -i error syslog")
        XCTAssertEqual(block.commandSource, .inputStream)
        XCTAssertEqual(block.workingDirectory, "/tmp")
        XCTAssertEqual(block.exitCode, 0)
        XCTAssertEqual(block.executionState, .succeeded)
        XCTAssertEqual(block.output, "error: x\n")
        XCTAssertNil(engine.runningBlockID)
        XCTAssertTrue(engine.integrationActive)
    }

    func testNonZeroExitIsFailed() {
        let engine = CommandBlockEngine()
        completeCommand(engine: engine, input: "false", echo: "false\r\n", output: "", exitCode: 1)
        XCTAssertEqual(engine.blocks.first?.executionState, .failed)
        XCTAssertEqual(engine.blocks.first?.exitCode, 1)
    }

    func testMissingExitCodeIsUnknownNotAssumedSuccess() {
        let engine = CommandBlockEngine()
        engine.noteUserInput(Array("cmd\r".utf8))
        engine.consume(osc("133;C"))
        engine.consume(osc("133;D"))
        XCTAssertEqual(engine.blocks.first?.executionState, .unknown)
        XCTAssertNil(engine.blocks.first?.exitCode)
    }

    func testMultilineEditorPayloadIsSubmittedAsOneCommandText() {
        let engine = CommandBlockEngine()
        let text = "for i in {1..2}; do\necho $i\ndone"
        engine.noteUserInput(Array((text + "\n").utf8))
        engine.consume(osc("133;C") + osc("133;D;0"))
        XCTAssertEqual(engine.blocks.first?.command, text, "内部换行必须原样保留，且不拆分")
        XCTAssertEqual(engine.blocks.first?.commandSource, .inputStream)
    }

    func testUTF8CommandIsCaptured() {
        let engine = CommandBlockEngine()
        engine.noteUserInput(Array("echo 你好\r".utf8))
        engine.consume(osc("133;C") + osc("133;D;0"))
        XCTAssertEqual(engine.blocks.first?.command, "echo 你好")
    }

    func testRunningBlockWithoutFinishIsClosedOnNextCommandStart() {
        let engine = CommandBlockEngine()
        engine.noteUserInput(Array("first\r".utf8))
        engine.consume(osc("133;C") + Array("partial".utf8))
        engine.noteUserInput(Array("second\r".utf8))
        engine.consume(osc("133;C") + osc("133;D;0"))
        XCTAssertEqual(engine.blocks.count, 2)
        XCTAssertEqual(engine.blocks[0].executionState, .unknown)
        XCTAssertEqual(engine.blocks[0].output, "partial")
        XCTAssertEqual(engine.blocks[1].executionState, .succeeded)
    }

    func testCommandStartWithoutCapturedInputDoesNotCreateBogusBlock() {
        // 部分 shell integration 会在提示符渲染时额外触发 C；没有输入重建时不应产生空块
        let engine = CommandBlockEngine()
        engine.consume(osc("133;C"))
        engine.consume(osc("133;D;0"))
        XCTAssertTrue(engine.blocks.isEmpty)
    }

    func testHistoryRecallArrowSkipsBlockInsteadOfShowingWrongCommand() {
        let engine = CommandBlockEngine()
        // ↑ 键（ESC [ A）+ Enter：无法可靠还原远端 readline 结果
        engine.noteUserInput(Array("\u{1B}[A\r".utf8))
        engine.consume(osc("133;C") + osc("133;D;0"))
        XCTAssertTrue(engine.blocks.isEmpty)
    }

    func testAlternateScreenStopsBlockCreationAndMarksUnknown() {
        let engine = CommandBlockEngine()
        engine.noteUserInput(Array("vim\r".utf8))
        engine.consume(osc("133;C"))
        engine.consume(Array("\u{1B}[?1049h".utf8))
        XCTAssertTrue(engine.isAlternateScreen)
        XCTAssertEqual(engine.blocks.first?.executionState, .unknown)
        engine.consume(Array("vim ui output\r\n".utf8))
        XCTAssertEqual(engine.blocks.count, 1, "交互式程序内部输出不得拆成命令块")
        engine.consume(Array("\u{1B}[?1049l".utf8))
        XCTAssertFalse(engine.isAlternateScreen)
    }

    func testReconnectDoesNotAttachNewOutputToOldBlock() {
        let engine = CommandBlockEngine()
        engine.noteUserInput(Array("long\r".utf8))
        engine.consume(osc("133;C") + Array("old".utf8))
        engine.beginConnection()
        XCTAssertEqual(engine.blocks.first?.executionState, .interrupted)
        engine.consume(Array("stray output\r\n".utf8))
        XCTAssertEqual(engine.blocks.count, 1)
        XCTAssertEqual(engine.blocks.first?.output, "old")
    }

    func testDisconnectFinalizesRunningBlock() {
        let engine = CommandBlockEngine()
        engine.noteUserInput(Array("sleep 10\r".utf8))
        engine.consume(osc("133;C") + Array("".utf8))
        engine.markDisconnected()
        XCTAssertEqual(engine.blocks.first?.executionState, .interrupted)
        XCTAssertNil(engine.runningBlockID)
    }

    func testBlockCountIsBounded() {
        let engine = CommandBlockEngine(limits: .init(maxBlocks: 2))
        for index in 0..<5 {
            completeCommand(engine: engine, input: "cmd\(index)", echo: "cmd\(index)\r\n",
                            output: "", exitCode: 0)
        }
        XCTAssertEqual(engine.blocks.count, 2)
        XCTAssertEqual(engine.blocks.last?.command, "cmd4")
    }
}

// MARK: - 折叠策略

final class CommandBlockFoldPolicyTests: XCTestCase {

    private func block(state: CommandExecutionState, outputLines: Int = 0) -> CommandBlock {
        CommandBlock(
            id: UUID(), shellID: UUID(), sessionEpoch: 0,
            command: "cmd", workingDirectory: "/tmp",
            startedAt: Date(), finishedAt: state == .running ? nil : Date(),
            exitCode: state == .succeeded ? 0 : nil,
            executionState: state, commandSource: .inputStream,
            output: String(repeating: "line\n", count: outputLines),
            outputTruncated: false
        )
    }

    func testRunningBlockIsAlwaysExpanded() {
        let policy = CommandBlockFoldPolicy.default
        let running = block(state: .running)
        XCTAssertTrue(CommandBlockFoldResolver.isBlockExpanded(
            block: running, index: 0, totalCount: 10, override: .automatic, policy: policy))
        XCTAssertTrue(CommandBlockFoldResolver.isOutputExpanded(
            block: running, override: .automatic, policy: policy))
    }

    func testRecentCommandsStayExpanded() {
        let policy = CommandBlockFoldPolicy.default
        let old = block(state: .succeeded)
        XCTAssertFalse(CommandBlockFoldResolver.isBlockExpanded(
            block: old, index: 0, totalCount: 10, override: .automatic, policy: policy))
        XCTAssertTrue(CommandBlockFoldResolver.isBlockExpanded(
            block: old, index: 9, totalCount: 10, override: .automatic, policy: policy))
    }

    func testManualOverrideWinsOverAutomatic() {
        let policy = CommandBlockFoldPolicy.default
        let old = block(state: .succeeded)
        XCTAssertTrue(CommandBlockFoldResolver.isBlockExpanded(
            block: old, index: 0, totalCount: 10, override: .expanded, policy: policy))
        let latest = block(state: .succeeded)
        XCTAssertFalse(CommandBlockFoldResolver.isBlockExpanded(
            block: latest, index: 9, totalCount: 10, override: .collapsed, policy: policy))
    }

    func testLongOutputIsAutoCollapsed() {
        let policy = CommandBlockFoldPolicy.default
        let short = block(state: .succeeded, outputLines: 3)
        let long = block(state: .succeeded, outputLines: 100)
        XCTAssertTrue(CommandBlockFoldResolver.isOutputExpanded(
            block: short, override: .automatic, policy: policy))
        XCTAssertFalse(CommandBlockFoldResolver.isOutputExpanded(
            block: long, override: .automatic, policy: policy))
        XCTAssertTrue(CommandBlockFoldResolver.isOutputExpanded(
            block: long, override: .expanded, policy: policy))
    }

    @MainActor
    func testToggleFlow() {
        let controller = CommandBlockFoldController()
        let latest = block(state: .succeeded)
        XCTAssertTrue(controller.blockIsExpanded(latest, index: 0, totalCount: 1))
        controller.toggleBlock(latest, index: 0, totalCount: 1)
        XCTAssertFalse(controller.blockIsExpanded(latest, index: 0, totalCount: 1))
        controller.toggleBlock(latest, index: 0, totalCount: 1)
        XCTAssertTrue(controller.blockIsExpanded(latest, index: 0, totalCount: 1))
    }
}

// MARK: - 本地多行编辑器

@MainActor
final class LocalCommandEditorModelTests: XCTestCase {

    func testShiftEnterNewlineIsPreservedInPayload() {
        let model = LocalCommandEditorModel()
        model.text = "cd /var/log\ngrep -i \"error\" syslog"
        model.noteTextChanged()
        let payload = model.submissionPayload!
        XCTAssertEqual(String(decoding: payload, as: UTF8.self),
                       "cd /var/log\ngrep -i \"error\" syslog\n")
    }

    func testTrailingNewlineIsNotDoubled() {
        let model = LocalCommandEditorModel()
        model.text = "echo hi\n"
        let payload = model.submissionPayload!
        XCTAssertEqual(String(decoding: payload, as: UTF8.self), "echo hi\n")
    }

    func testEmptySubmitSendsSingleNewline() {
        let model = LocalCommandEditorModel()
        XCTAssertEqual(model.submissionPayload, [0x0A])
    }

    func testSubmitSendsOnceClearsTextAndRemembersHistory() {
        let model = LocalCommandEditorModel()
        model.text = "ls -la"
        var sent: [[UInt8]] = []
        XCTAssertTrue(model.submit(isConnected: true) { sent.append($0) })
        XCTAssertEqual(sent.count, 1)
        XCTAssertEqual(model.text, "")
        XCTAssertEqual(model.history, ["ls -la"])
    }

    func testSubmitFailureKeepsText() {
        let model = LocalCommandEditorModel()
        model.text = "rm -rf /tmp/x"
        XCTAssertFalse(model.submit(isConnected: false) { _ in
            XCTFail("未连接时不应写入通道")
        })
        XCTAssertEqual(model.text, "rm -rf /tmp/x")
        XCTAssertNotNil(model.errorMessage)
        model.noteTextChanged()
        XCTAssertNil(model.errorMessage)
    }

    func testHistoryNavigation() {
        let model = LocalCommandEditorModel()
        model.text = "echo one"
        model.submit(isConnected: true) { _ in }
        model.text = "echo two"
        model.submit(isConnected: true) { _ in }
        model.recallPrevious()
        XCTAssertEqual(model.text, "echo two")
        model.recallPrevious()
        XCTAssertEqual(model.text, "echo one")
        model.recallNext()
        XCTAssertEqual(model.text, "echo two")
        model.recallNext()
        XCTAssertEqual(model.text, "")
    }

    func testCompletionCandidateComesFromHistory() {
        let model = LocalCommandEditorModel()
        model.text = "git status"
        model.submit(isConnected: true) { _ in }
        model.text = "git"
        XCTAssertEqual(model.historyCompletionCandidate(), "git status")
    }

    func testQuickCommandInsertGoesIntoEditorText() {
        let model = LocalCommandEditorModel()
        model.insert("tail -n 100 ")
        model.insert("syslog")
        XCTAssertEqual(model.text, "tail -n 100 syslog")
        XCTAssertEqual(model.state, .editing)
    }
}
