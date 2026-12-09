import XCTest
@testable import TermFlow

/// 右侧本地终端：入口顺序与 shell 启动参数。
@MainActor
final class RightSidebarTerminalTests: XCTestCase {
    func testTerminalPageIsBelowAssistant() throws {
        let pages = RightSidebarPage.allCases
        let monitor = try XCTUnwrap(pages.firstIndex(of: .monitor))
        let assistant = try XCTUnwrap(pages.firstIndex(of: .assistant))
        let terminal = try XCTUnwrap(pages.firstIndex(of: .terminal))
        XCTAssertLessThan(monitor, assistant)
        XCTAssertLessThan(assistant, terminal, "终端入口应排在 AI 下面")
        XCTAssertEqual(RightSidebarPage.terminal.railLabel, "终端")
        XCTAssertEqual(RightSidebarPage.terminal.railIcon, "terminal")
    }

    func testLoginShellArgumentsFollowNetcattyRules() {
        XCTAssertEqual(LocalShell(name: "Zsh", path: "/bin/zsh").loginArguments, ["-l"])
        XCTAssertEqual(LocalShell(name: "Bash", path: "/bin/bash").loginArguments, ["-l"])
        XCTAssertEqual(LocalShell(name: "Fish", path: "/opt/homebrew/bin/fish").loginArguments, ["-l"])
        XCTAssertEqual(LocalShell(name: "sh", path: "/bin/sh").loginArguments, [])
        XCTAssertEqual(LocalShell(name: "Nu", path: "/opt/homebrew/bin/nu").loginArguments, [])
    }

    func testShellDisplayNames() {
        XCTAssertEqual(LocalShell.displayName(for: "/bin/zsh"), "Zsh")
        XCTAssertEqual(LocalShell.displayName(for: "/usr/local/bin/bash"), "Bash")
        XCTAssertEqual(LocalShell.displayName(for: "/opt/homebrew/bin/fish"), "Fish")
    }

    func testDefaultShellIsExecutable() {
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: LocalShell.defaultShell().path))
    }
}
