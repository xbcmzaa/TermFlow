import SwiftTerm
import XCTest
@testable import TermFlow

/// 验证本机 PTY 路径可用：SwiftTerm LocalProcess 通过 forkpty 执行本机 shell，
/// 与右侧面板使用的是同一套 LocalProcessTerminalView 后端。
final class LocalTerminalIntegrationTests: XCTestCase {
    private final class OutputDelegate: NSObject, LocalProcessDelegate {
        private let lock = NSLock()
        private var buffer = Data()
        let expectation: XCTestExpectation

        init(expectation: XCTestExpectation) {
            self.expectation = expectation
        }

        var text: String {
            lock.lock(); defer { lock.unlock() }
            return String(decoding: buffer, as: UTF8.self)
        }

        func dataReceived(slice: ArraySlice<UInt8>) {
            lock.lock()
            buffer.append(contentsOf: slice)
            let matched = String(decoding: buffer, as: UTF8.self).contains("tf-local-ok")
            lock.unlock()
            if matched { expectation.fulfill() }
        }

        func processTerminated(_ source: LocalProcess, exitCode: Int32?) {}

        func getWindowSize() -> winsize {
            var size = winsize()
            size.ws_col = 80
            size.ws_row = 24
            return size
        }
    }

    @MainActor
    func testLocalShellRunsCommandThroughPTY() {
        let expectation = expectation(description: "local shell output")
        let delegate = OutputDelegate(expectation: expectation)
        let process = LocalProcess(delegate: delegate, dispatchQueue: .main)
        let shell = LocalShell.defaultShell()
        process.startProcess(executable: shell.path,
                             args: shell.loginArguments + ["-c", "printf 'tf-local-ok'"],
                             environment: LocalTerminalPane.shellEnvironment(for: shell),
                             currentDirectory: FileManager.default.temporaryDirectory.path)
        wait(for: [expectation], timeout: 10)
        XCTAssertTrue(delegate.text.contains("tf-local-ok"))
        process.terminate()
    }
}
