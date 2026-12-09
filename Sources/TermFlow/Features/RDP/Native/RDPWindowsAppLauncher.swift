import AppKit
import Foundation

/// 调用本机 Microsoft Windows App（原 Microsoft Remote Desktop）打开当前 RDP 会话。
///
/// 实现方式与 Netcatty 一致：生成标准 `.rdp` 文件（权限 0600）后交给系统 RDP 客户端。
/// `.rdp` 内含地址、用户名/域、音频与剪贴板设置，并设置
/// `prompt for credentials:i:1`。密码无法跨应用安全传递（Windows App 没有公开的
/// 预置凭据接口），因此首次连接由 Windows App 自己向用户询问一次。
enum RDPWindowsAppLauncher {
    static let bundleIdentifier = "com.microsoft.rdc.macos"
    static let appStoreURL = URL(
        string: "https://apps.apple.com/app/windows-app/id1295203466"
    )!

    struct PreparedSession {
        let fileURL: URL
    }

    /// 已安装的 Windows App / Microsoft Remote Desktop；未安装返回 nil。
    static func installedApplicationURL(fileManager: FileManager = .default) -> URL? {
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleIdentifier) {
            return url
        }
        let candidates = [
            "/Applications/Windows App.app",
            "/Applications/Microsoft Remote Desktop.app",
            NSHomeDirectory() + "/Applications/Windows App.app",
            NSHomeDirectory() + "/Applications/Microsoft Remote Desktop.app",
        ]
        return candidates.first(where: { fileManager.fileExists(atPath: $0) })
            .map { URL(fileURLWithPath: $0) }
    }

    /// 生成临时 `.rdp` 文件（0600）。不写入密码。
    static func prepareSession(config: SessionConfig,
                               audioEnabled: Bool,
                               clipboardEnabled: Bool,
                               directory: URL? = nil,
                               fileManager: FileManager = .default) throws -> PreparedSession {
        let content = rdpContent(
            host: config.host,
            port: config.port,
            username: config.username,
            domain: config.protoSettings.domain,
            audioEnabled: audioEnabled,
            clipboardEnabled: clipboardEnabled
        )
        let directory = directory ?? fileManager.temporaryDirectory
            .appendingPathComponent("TermFlow/RDP", isDirectory: true)
        try fileManager.createDirectory(at: directory,
                                        withIntermediateDirectories: true,
                                        attributes: [.posixPermissions: 0o700])

        let slug = sanitize(config.displayName)
            .replacingOccurrences(of: " ", with: "-")
            .replacingOccurrences(of: "/", with: "-")
            .prefix(48)
        let token = UUID().uuidString.prefix(8)
        let fileURL = directory
            .appendingPathComponent("TermFlow-\(slug.isEmpty ? "RDP" : slug)-\(token).rdp")
        try content.write(to: fileURL, atomically: true, encoding: .utf8)
        try fileManager.setAttributes([.posixPermissions: 0o600],
                                      ofItemAtPath: fileURL.path)
        return PreparedSession(fileURL: fileURL)
    }

    static func open(_ prepared: PreparedSession,
                     applicationURL: URL,
                     completion: @escaping (Error?) -> Void) {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.open([prepared.fileURL],
                                withApplicationAt: applicationURL,
                                configuration: configuration) { _, error in
            completion(error)
        }
    }

    /// 标准 Microsoft `.rdp` 内容（CRLF）。密码不落盘。
    static func rdpContent(host: String,
                           port: Int,
                           username: String,
                           domain: String,
                           audioEnabled: Bool,
                           clipboardEnabled: Bool) -> String {
        let cleanHost = sanitize(host)
        let hostPart = cleanHost.contains(":") && !cleanHost.hasPrefix("[")
            ? "[\(cleanHost)]"
            : cleanHost
        let resolvedPort = (1...65535).contains(port) ? port : 3389
        let address = "\(hostPart):\(resolvedPort)"

        let user = sanitize(username)
        let domainName = sanitize(domain)
        let qualifiedUser = domainName.isEmpty || user.isEmpty
            ? user
            : "\(domainName)\\\(user)"

        var lines = [
            "full address:s:\(address)",
            "prompt for credentials:i:1",
            "use redirection server name:i:1",
            "screen mode id:i:2",
            "dynamic resolution:i:1",
            "smart sizing:i:1",
            "audiomode:i:\(audioEnabled ? 0 : 2)",
            "redirectclipboard:i:\(clipboardEnabled ? 1 : 0)",
        ]
        if !qualifiedUser.isEmpty {
            lines.append("username:s:\(qualifiedUser)")
        }
        if !domainName.isEmpty {
            lines.append("domain:s:\(domainName)")
        }
        return lines.joined(separator: "\r\n") + "\r\n"
    }

    /// 去掉换行，避免 `.rdp` 行注入；保留正常显示名与路径字符。
    static func sanitize(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespaces)
    }
}
