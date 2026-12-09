import XCTest
@testable import TermFlow

/// 调用本机 Windows App：只生成 `.rdp` 文本与临时文件，不真正启动外部应用。
final class RDPWindowsAppLauncherTests: XCTestCase {
    private func makeConfig(host: String = "192.0.2.10",
                            port: Int = 3389,
                            username: String = "alice",
                            domain: String = "CORP",
                            name: String = "Office PC") -> SessionConfig {
        var config = SessionConfig()
        config.proto = .rdp
        config.host = host
        config.port = port
        config.username = username
        config.protoSettings.domain = domain
        config.name = name
        return config
    }

    func testContentCarriesAddressUsernameAndDomain() {
        var config = makeConfig()
        config.protoSettings.domain = "CORP"
        let content = RDPWindowsAppLauncher.rdpContent(
            host: config.host, port: config.port, username: config.username,
            domain: config.protoSettings.domain,
            audioEnabled: true, clipboardEnabled: true)

        XCTAssertTrue(content.contains("full address:s:192.0.2.10:3389\r\n"))
        XCTAssertTrue(content.contains("username:s:CORP\\alice\r\n"))
        XCTAssertTrue(content.contains("domain:s:CORP\r\n"))
        XCTAssertTrue(content.contains("prompt for credentials:i:1\r\n"))
        XCTAssertTrue(content.contains("audiomode:i:0\r\n"))
        XCTAssertTrue(content.contains("redirectclipboard:i:1\r\n"))
    }

    func testContentOmitsEmptyUsernameAndDomain() {
        let content = RDPWindowsAppLauncher.rdpContent(
            host: "rdp.example.com", port: 3390, username: "",
            domain: "", audioEnabled: false, clipboardEnabled: false)

        XCTAssertFalse(content.contains("username:s:"))
        XCTAssertFalse(content.contains("domain:s:"))
        XCTAssertTrue(content.contains("audiomode:i:2\r\n"), "关闭音频应写 2")
        XCTAssertTrue(content.contains("redirectclipboard:i:0\r\n"))
    }

    func testIPv6HostIsBracketedAndInvalidPortFallsBack() {
        let content = RDPWindowsAppLauncher.rdpContent(
            host: "2001:db8::1", port: 0, username: "u", domain: "",
            audioEnabled: true, clipboardEnabled: true)
        XCTAssertTrue(content.contains("full address:s:[2001:db8::1]:3389\r\n"))

        let alreadyBracketed = RDPWindowsAppLauncher.rdpContent(
            host: "[2001:db8::2]", port: 3389, username: "u", domain: "",
            audioEnabled: true, clipboardEnabled: true)
        XCTAssertTrue(alreadyBracketed.contains("full address:s:[2001:db8::2]:3389\r\n"))
    }

    func testNewlinesCannotInjectExtraRdpSettings() {
        let content = RDPWindowsAppLauncher.rdpContent(
            host: "192.0.2.10\r\npassword 51:b:deadbeef",
            port: 3389,
            username: "alice\nusername:s:mallory",
            domain: "CORP\r\nfull address:s:elsewhere",
            audioEnabled: true, clipboardEnabled: true)

        let lines = content.components(separatedBy: "\r\n").filter { !$0.isEmpty }
        XCTAssertFalse(lines.contains(where: { $0.lowercased().hasPrefix("password") }),
                       "不得出现注入的 password 行")
        XCTAssertFalse(lines.contains(where: { $0.hasPrefix("username:s:mallory") }),
                       "注入内容不得另起一行")
        XCTAssertFalse(lines.contains(where: { $0.hasPrefix("full address:s:elsewhere") }),
                       "注入内容不得另起一行")
        XCTAssertEqual(lines.count, 10, "注入内容被压在同一行内，不应新增行")
    }

    func testContentNeverContainsPasswordValue() {
        let content = RDPWindowsAppLauncher.rdpContent(
            host: "192.0.2.10", port: 3389, username: "alice", domain: "",
            audioEnabled: true, clipboardEnabled: true)
        XCTAssertFalse(content.lowercased().contains("password"))
        XCTAssertTrue(content.hasSuffix("\r\n"))
        let withoutCRLF = content.replacingOccurrences(of: "\r\n", with: "")
        XCTAssertFalse(withoutCRLF.contains("\n"), "所有换行必须是 CRLF")
    }

    func testPrepareSessionWritesPrivateFileWithContent() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("TermFlowWindowsAppTests-\(UUID().uuidString)",
                                    isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let prepared = try RDPWindowsAppLauncher.prepareSession(
            config: makeConfig(name: "Office PC"),
            audioEnabled: true,
            clipboardEnabled: true,
            directory: directory)

        XCTAssertEqual(prepared.fileURL.pathExtension, "rdp")
        XCTAssertTrue(prepared.fileURL.lastPathComponent.hasPrefix("TermFlow-Office-PC-"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: prepared.fileURL.path))

        let attributes = try FileManager.default.attributesOfItem(
            atPath: prepared.fileURL.path)
        let permissions = (attributes[.posixPermissions] as? NSNumber)?.intValue ?? 0
        XCTAssertEqual(permissions & 0o777, 0o600, "临时凭据载体必须仅当前用户可读写")

        let content = try String(contentsOf: prepared.fileURL, encoding: .utf8)
        XCTAssertTrue(content.contains("full address:s:192.0.2.10:3389\r\n"))
        XCTAssertFalse(content.lowercased().contains("password"))
    }
}
