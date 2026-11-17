import Foundation
import CryptoKit

// MARK: - AI 输出敏感信息处理（第一批安全修复 · 第三部分）
//
// 统一入口：任何「落库 / 回传模型 / UI 展示」的远端命令输出，都必须先经过这里。
// 原则：
// - 只遮蔽敏感值，保留字段名与结构（JSON/YAML/INI/环境变量行仍可读）；
// - 同一敏感值在所有输出中使用同一个确定性标记 ‹已脱敏:xxxxxx›（SHA256 前 6 位），
//   因此 stdout / stderr / 多次工具调用之间可对应阅读，但无法反推原值；
// - 不记录、不缓存原始值；函数是纯函数，不做任何持久化；
// - 输出被截断时（transport 已达到上限），先丢弃可能被切断的最后一行，避免半截密钥逃逸。
enum AISensitiveInfoMasker {

    /// 遮蔽标记前缀/后缀（UI 与测试共用）
    static let markerPrefix = "‹已脱敏:"
    static let markerSuffix = "›"

    /// 对一段远端输出做脱敏。`truncated` 为 true 时先丢弃可能被切断的尾部行。
    static func masked(_ text: String, truncated: Bool = false) -> String {
        guard !text.isEmpty else { return text }
        var work = text
        if truncated { work = droppingUnsafeTail(work) }
        for rule in rules {
            work = apply(rule, to: work)
        }
        return work
    }

    /// 单个敏感值的确定性标记（不暴露长度、不暴露内容）。
    static func marker(for secret: String) -> String {
        let digest = SHA256.hash(data: Data(secret.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return markerPrefix + String(hex.prefix(6)) + markerSuffix
    }

    /// 审计事件 metadata 等结构化文本用同一套规则，防止二次泄露。
    static func maskedMetadata(_ text: String) -> String {
        masked(text)
    }

    /// 统一落库/导出入口（Phase 9 最终补测）：
    /// 先用输出规则（含截断尾行保守丢弃），再用命令参数规则（-p 密码、--token 等），
    /// 确保「同一份文本」在任务记录、审计、CSV/JSON 导出中覆盖一致。
    static func persisted(_ text: String, truncated: Bool = false) -> String {
        guard !text.isEmpty else { return text }
        let outputMasked = masked(text, truncated: truncated)
        return AICommandSecretMasker.masked(outputMasked)
    }

    // MARK: - 规则

    private struct Rule {
        let regex: NSRegularExpression
        /// 需要替换的捕获组；nil 表示整个匹配替换
        let group: Int?
        let usesLineBreaks: Bool

        init(_ pattern: String, group: Int?, lineBreaks: Bool = false) {
            // 规则为静态常量，编译失败视为编码错误；退化为不匹配的空表达式以免崩溃
            self.regex = (try? NSRegularExpression(pattern: pattern,
                                                   options: lineBreaks ? [.dotMatchesLineSeparators] : []))
                ?? (try! NSRegularExpression(pattern: "(?!)"))
            self.group = group
            self.usesLineBreaks = lineBreaks
        }
    }

    private static let rules: [Rule] = [
        // 1. 私钥块（OpenSSH / PEM / RSA / EC…）：整块替换
        Rule(#"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----[\s\S]*?-----END [A-Z0-9 ]*PRIVATE KEY-----"#,
             group: nil, lineBreaks: true),
        // 2. 含认证信息的 URL：scheme://user:密码@host
        Rule(#"(?i)\b([a-z][a-z0-9+.\-]*://[^\s/@:]+:)([^\s/@]+)(@)"#, group: 2),
        // 3. Authorization 头（含 Bearer 的完整值）
        Rule(#"(?i)\b(authorization\s*[:=]\s*)([^\r\n]+)"#, group: 2),
        // 4. 裸 Bearer Token
        Rule(#"(?i)\b(bearer\s+)([A-Za-z0-9._~+/=\-]{8,})"#, group: 2),
        // 5. Cookie / Set-Cookie / Session
        Rule(#"(?i)\b((?:set-)?cookie\s*[:=]\s*)([^\r\n]+)"#, group: 2),
        // 6. key = value / key: value（API Key、Token、密码、私钥、云密钥等）
        //    分别处理双引号 / 单引号 / 裸值三种写法，保证 JSON/YAML 的引号结构不被破坏
        Rule(#"(?i)\b([a-z0-9_.\-]*(?:api[_-]?key|apikey|access[_-]?key|secret[_-]?key|secret|token|password|passwd|pwd|passphrase|credential|private[_-]?key|client[_-]?secret)[a-z0-9_.\-]*)["']?\s*[:=]\s*"([^"]*)""#,
             group: 2),
        Rule(#"(?i)\b([a-z0-9_.\-]*(?:api[_-]?key|apikey|access[_-]?key|secret[_-]?key|secret|token|password|passwd|pwd|passphrase|credential|private[_-]?key|client[_-]?secret)[a-z0-9_.\-]*)["']?\s*[:=]\s*'([^']*)'"#,
             group: 2),
        Rule(#"(?i)\b([a-z0-9_.\-]*(?:api[_-]?key|apikey|access[_-]?key|secret[_-]?key|secret|token|password|passwd|pwd|passphrase|credential|private[_-]?key|client[_-]?secret)[a-z0-9_.\-]*)["']?\s*[:=]\s*([^\s,;&"']+)"#,
             group: 2),
        // 7. 常见平台 Token 形态（无字段名时兜底）
        Rule(#"\b(sk-[A-Za-z0-9_\-]{16,})"#, group: 1),
        Rule(#"\b(AKIA[0-9A-Z]{16})\b"#, group: 1),
        Rule(#"\b(gh[pousr]_[A-Za-z0-9]{20,})\b"#, group: 1),
        Rule(#"\b(xox[baprs]-[A-Za-z0-9\-]{10,})\b"#, group: 1),
        Rule(#"\b(eyJ[A-Za-z0-9_\-]{8,}\.[A-Za-z0-9_\-]{8,}\.[A-Za-z0-9_\-]{8,})\b"#, group: 1),
        // 8. sudo 密码提示后的输入（例如脚本里 echo 出来的密码变量）
        Rule(#"(?i)\b(sudo\s+-S\s+(?:-p\s+\S+\s+)?)(\S+)"#, group: 2),
        // 9. 网络设备配置的空格分隔密钥形态（v0.31.1 命令中心核查补充：
        //    show running-config / display current-configuration 输出典型形态，
        //    与规则 6 的 key=value 形态互补）：
        //    Cisco 系：enable secret [level] <hash>、username <name> password <value>
        //    Huawei/H3C 系：password simple/cipher <value>
        Rule(#"(?i)\b(enable\s+secret(?:\s+[0-9])?)\s+(\S+)"#, group: 2),
        Rule(#"(?i)\b(username\s+\S+\s+password)\s+(\S+)"#, group: 2),
        Rule(#"(?i)\b(password\s+(?:simple|cipher|md5|sha(?:256)?))\s+(\S+)"#, group: 2),
        // 10. SNMP 团体字（Cisco snmp-server community / 华为 snmp-agent community，
        //     含读写权限团体字；值遮蔽、字段名保留）
        Rule(#"(?i)\b((?:snmp-server|snmp-agent)?\s*community)\s+(\S+)"#, group: 2),
    ]

    /// 从后往前替换，避免匹配区间位移。
    private static func apply(_ rule: Rule, to text: String) -> String {
        let full = NSRange(text.startIndex..<text.endIndex, in: text)
        let matches = rule.regex.matches(in: text, options: [], range: full)
        guard !matches.isEmpty else { return text }
        var result = text
        for match in matches.reversed() {
            let target: NSRange
            if let group = rule.group {
                guard group < match.numberOfRanges else { continue }
                target = match.range(at: group)
            } else {
                target = match.range
            }
            guard target.location != NSNotFound,
                  let range = Range(target, in: result) else { continue }
            let secret = String(result[range])
            // 已经是脱敏标记时不重复处理
            if secret.hasPrefix(markerPrefix) { continue }
            result.replaceSubrange(range, with: marker(for: secret))
        }
        return result
    }

    /// 截断输出的保守处理：丢弃最后一行（可能被切断，半截密钥无法被规则识别）。
    private static func droppingUnsafeTail(_ text: String) -> String {
        guard let lastBreak = text.lastIndex(of: "\n") else { return "" }
        return String(text[..<lastBreak])
    }
}
