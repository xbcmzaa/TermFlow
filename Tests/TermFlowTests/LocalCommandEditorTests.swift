import XCTest
@testable import TermFlow

// MARK: - 本地多行编辑器
//
// 纯本地能力：Shift+Enter 换行、Enter 整段提交，不依赖远端 Shell Integration。
// 原 SSH 命令块 / OSC 133 相关测试已随能力移除（TF-SSH-REMOVE-SHELL-INTEGRATION）。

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
