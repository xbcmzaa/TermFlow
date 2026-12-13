import Foundation

/// ProxyCommand 的解析结果与执行策略（TF-OPS-WORKBENCH-02 §6.3）。
///
/// 旧实现把所有 ProxyCommand 一律交给 `/bin/sh -c`，并把 `%h` 用单引号拼接进命令字符串。
/// 只要模板里存在引号/换行/命令替换，主机名的转义就可能被绕过。这里改为两条明确路径：
///
/// - `.argv`：模板不含 Shell 语法 → 按 POSIX 规则切分为参数数组，逐个参数替换 `%h` / `%p`，
///   用 `/usr/bin/env` 直接 exec。用户输入永远是一个独立 argv 元素，不存在命令拼接。
/// - `.shell`：模板确实使用了管道/重定向/变量/通配符 → 只能交给 `/bin/sh -c`，
///   此时 `%h` 做单引号转义、子进程环境被裁剪为最小集合，并在 UI 上明确提示该模板需要 Shell。
enum ProxyCommandSpec: Equatable, Sendable {

    /// 不含 Shell 语法：`argv[0]` 为程序名，其余为参数。
    case argv([String])

    /// 含 Shell 语法：需经 `/bin/sh -c`，参数已按模板展开。
    case shell(String)

    /// 需要 Shell 解释的字符（引号内的同名字符不算）。
    private static let shellMetacharacters: Set<Character> = [
        "|", "&", ";", "<", ">", "$", "`", "(", ")", "*", "?", "[", "]", "{", "}", "~", "#", "\n",
    ]

    // MARK: - 解析

    /// 解析模板。
    /// - Parameters:
    ///   - template: 用户配置的 ProxyCommand 模板（`%h` / `%p` 占位）。
    ///   - host: 已解析的目标主机（由调用方保证不含 NUL/CR/LF）。
    ///   - port: 目标端口。
    static func parse(template: String, host: String, port: Int) throws -> ProxyCommandSpec {
        let trimmed = template.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw SSHProxyError.commandFailed("ProxyCommand 为空")
        }
        guard !template.unicodeScalars.contains(where: { $0.value == 0 }) else {
            throw SSHProxyError.commandFailed("ProxyCommand 含非法字符")
        }

        if containsShellSyntax(template) {
            return .shell(expandForShell(template, host: host, port: port))
        }

        let tokens = try tokenize(template)
        guard !tokens.isEmpty else {
            throw SSHProxyError.commandFailed("ProxyCommand 无法解析为可执行命令")
        }
        let argv = tokens.map { substituteToken($0, host: host, port: port) }
        guard !argv[0].isEmpty else {
            throw SSHProxyError.commandFailed("ProxyCommand 程序名为空")
        }
        return .argv(argv)
    }

    /// 模板是否包含未加引号的 Shell 元字符。
    static func containsShellSyntax(_ template: String) -> Bool {
        var quote: Character?
        var escaped = false
        for character in template {
            if escaped {
                escaped = false
                continue
            }
            switch quote {
            case "'":
                if character == "'" { quote = nil }
                continue
            case "\"":
                if character == "\"" { quote = nil }
                if character == "\\" { escaped = true }
                continue
            default:
                break
            }
            if character == "\\" {
                escaped = true
                continue
            }
            if character == "'" || character == "\"" {
                quote = character
                continue
            }
            if shellMetacharacters.contains(character) { return true }
        }
        return false
    }

    /// POSIX 风格切分：空白分隔，支持单引号（原样）、双引号（支持 `\"` `\\` `\$` `\``）、反斜杠转义。
    static func tokenize(_ template: String) throws -> [String] {
        var tokens: [String] = []
        var current = ""
        var hasCurrent = false
        var index = template.startIndex

        func flush() {
            if hasCurrent {
                tokens.append(current)
                current = ""
                hasCurrent = false
            }
        }

        while index < template.endIndex {
            let character = template[index]
            switch character {
            case " ", "\t":
                flush()
                index = template.index(after: index)

            case "'":
                hasCurrent = true
                index = template.index(after: index)
                var closed = false
                while index < template.endIndex {
                    let inner = template[index]
                    index = template.index(after: index)
                    if inner == "'" { closed = true; break }
                    current.append(inner)
                }
                if !closed { throw SSHProxyError.commandFailed("ProxyCommand 单引号未闭合") }

            case "\"":
                hasCurrent = true
                index = template.index(after: index)
                var closed = false
                while index < template.endIndex {
                    let inner = template[index]
                    index = template.index(after: index)
                    if inner == "\"" { closed = true; break }
                    if inner == "\\", index < template.endIndex {
                        let next = template[index]
                        if ["\"", "\\", "$", "`"].contains(next) {
                            current.append(next)
                            index = template.index(after: index)
                            continue
                        }
                    }
                    current.append(inner)
                }
                if !closed { throw SSHProxyError.commandFailed("ProxyCommand 双引号未闭合") }

            case "\\":
                index = template.index(after: index)
                guard index < template.endIndex else {
                    throw SSHProxyError.commandFailed("ProxyCommand 以反斜杠结尾")
                }
                current.append(template[index])
                hasCurrent = true
                index = template.index(after: index)

            default:
                current.append(character)
                hasCurrent = true
                index = template.index(after: index)
            }
        }
        flush()
        return tokens
    }

    // MARK: - 占位符展开

    /// 单个参数内的 `%h` / `%p` 替换：单次扫描，替换结果不会被再次解释。
    static func substituteToken(_ token: String, host: String, port: Int) -> String {
        var result = ""
        result.reserveCapacity(token.count + host.count)
        var index = token.startIndex
        while index < token.endIndex {
            let character = token[index]
            if character == "%" {
                let next = token.index(after: index)
                if next < token.endIndex {
                    switch token[next] {
                    case "h":
                        result += host
                        index = token.index(after: next)
                        continue
                    case "p":
                        result += String(port)
                        index = token.index(after: next)
                        continue
                    default:
                        break
                    }
                }
            }
            result.append(character)
            index = token.index(after: index)
        }
        return result
    }

    /// Shell 路径：`%h` 单引号转义，`%p` 为纯数字。
    static func expandForShell(_ template: String, host: String, port: Int) -> String {
        var result = ""
        result.reserveCapacity(template.count + host.count)
        var index = template.startIndex
        while index < template.endIndex {
            let character = template[index]
            if character == "%" {
                let next = template.index(after: index)
                if next < template.endIndex {
                    switch template[next] {
                    case "h":
                        result += shellQuote(host)
                        index = template.index(after: next)
                        continue
                    case "p":
                        result += String(port)
                        index = template.index(after: next)
                        continue
                    default:
                        break
                    }
                }
            }
            result.append(character)
            index = template.index(after: index)
        }
        return result
    }

    static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    // MARK: - 子进程环境

    /// 裁剪后的子进程环境：只保留可执行文件查找、HOME 与 SSH Agent socket。
    /// 不继承用户终端里的任意变量（避免把含凭据的变量带进代理进程）。
    static func restrictedEnvironment() -> [String: String] {
        var environment: [String: String] = [
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin:/usr/local/bin:/opt/homebrew/bin",
            "HOME": NSHomeDirectory(),
            "LANG": "en_US.UTF-8",
        ]
        if let agent = ProcessInfo.processInfo.environment["SSH_AUTH_SOCK"], !agent.isEmpty {
            environment["SSH_AUTH_SOCK"] = agent
        }
        return environment
    }
}
