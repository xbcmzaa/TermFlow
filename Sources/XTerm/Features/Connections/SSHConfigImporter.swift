import Foundation

/// ~/.ssh/config 导入器（OpenSSH 常用子集：Host/HostName/Port/User/IdentityFile）
enum SSHConfigImporter {

    struct ParsedHost: Equatable {
        /// Host 别名（显示名）
        let alias: String
        /// 实际地址（HostName；缺省时用别名）
        let host: String
        let port: Int
        let username: String
        let identityFile: String?
    }

    /// 解析 config 文本（宽容解析：忽略不认识的指令、注释、通配 Host）
    static func parse(_ text: String) -> [ParsedHost] {
        var results: [ParsedHost] = []
        var currentNames: [String] = []
        var hostName: String?
        var port: Int?
        var username: String?
        var identityFile: String?

        func flush() {
            defer {
                hostName = nil; port = nil; username = nil; identityFile = nil
            }
            for name in currentNames where !name.contains("*") && !name.contains("?") && !name.contains("!") {
                results.append(ParsedHost(
                    alias: name,
                    host: hostName ?? name,
                    port: port ?? 22,
                    username: username ?? NSUserName(),
                    identityFile: identityFile
                ))
            }
        }

        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: false) {
            var line = rawLine.trimmingCharacters(in: .whitespaces)
            if let hashIndex = line.firstIndex(of: "#") {
                line = String(line[line.startIndex..<hashIndex]).trimmingCharacters(in: .whitespaces)
            }
            guard !line.isEmpty else { continue }

            let parts = line.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
            guard let key = parts.first?.lowercased(), parts.count >= 2 else { continue }

            switch key {
            case "host":
                flush()
                currentNames = parts.dropFirst().map { $0.trimmingCharacters(in: .whitespaces) }
            case "hostname":
                if currentNames.isEmpty { continue }
                hostName = parts.dropFirst().joined(separator: " ")
            case "port":
                if currentNames.isEmpty { continue }
                port = Int(parts[1])
            case "user":
                if currentNames.isEmpty { continue }
                username = parts.dropFirst().joined(separator: " ")
            case "identityfile":
                if currentNames.isEmpty { continue }
                identityFile = parts.dropFirst().joined(separator: " ")
            default:
                continue  // 其余指令（Include/ProxyJump/ForwardAgent 等）暂不展开
            }
        }
        flush()
        return results
    }

    /// 从文件导入到会话库，返回新导入条数（已存在同 host+port+username 的跳过）
    @MainActor
    @discardableResult
    static func importFromFile(at url: URL, into store: SessionStore) throws -> Int {
        let text = try String(contentsOf: url, encoding: .utf8)
        let parsed = parse(text)
        var imported = 0
        for item in parsed {
            let exists = store.sessions.contains {
                $0.host == item.host && $0.port == item.port && $0.username == item.username
            }
            guard !exists else { continue }

            var config = SessionConfig()
            config.name = item.alias
            config.host = item.host
            config.port = item.port
            config.username = item.username
            config.group = "SSH Config"
            if let keyPath = item.identityFile {
                config.auth = .key
                config.keyPath = (keyPath as NSString).expandingTildeInPath
            }
            store.upsert(config)
            imported += 1
        }
        return imported
    }
}
