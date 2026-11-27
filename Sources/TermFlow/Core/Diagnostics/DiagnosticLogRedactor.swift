import Foundation

// MARK: - TF-DIAGNOSTIC-LOGGING 独立脱敏器
//
// 双层策略：
// 1) 写入阶段：`valueForWrite` 按结构化敏感性立即处理（敏感值不落盘）；
// 2) 导出阶段：`redactLine` 对每条 JSONL 再次做字段校验 + 文本清刷，
//    解析失败 / 字段不合法 / 无法确认安全的行直接丢弃，绝不回退原文。
//
// 匿名映射仅存在于单个 `DiagnosticLogRedactor` 实例内（即单次导出范围），
// 不持久化、不跨导出复用，避免成为跨用户追踪标识。

final class DiagnosticLogRedactor {

    // MARK: - 单次导出范围内的匿名映射

    private var mappings: [String: String] = [:]
    private var counters: [String: Int] = [:]
    private let lock = NSLock()

    init() {}

    /// 开始一次新的导出：清空匿名映射。
    func reset() {
        lock.lock()
        defer { lock.unlock() }
        mappings.removeAll()
        counters.removeAll()
    }

    private func anonymize(_ value: String, prefix: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "[\(prefix.uppercased())]" }
        lock.lock()
        defer { lock.unlock() }
        let key = "\(prefix)|\(trimmed)"
        if let existing = mappings[key] { return existing }
        let next = (counters[prefix] ?? 0) + 1
        counters[prefix] = next
        let label = "\(prefix)-\(next)"
        mappings[key] = label
        return label
    }

    // MARK: - 写入阶段：结构化字段策略

    /// 写入前按敏感性处理字段值；返回 nil 表示该字段应被删除。
    static func valueForWrite(_ field: DiagnosticField) -> String? {
        switch field.sensitivity {
        case .publicValue:
            return sanitizeText(field.value)
        case .secret:
            return "[REDACTED]"
        case .email:
            return "[EMAIL]"
        case .ipAddress:
            return "[IP]"
        case .hostName:
            return "[HOST]"
        case .userName:
            return "[USER]"
        case .localPath, .remotePath:
            return "[PATH]"
        case .fileName:
            return "[FILE]"
        case .freeText:
            return sanitizeText(field.value)
        }
    }

    /// 写入前对消息正文做安全清刷（开发者常量为主，仍做兜底）。
    static func sanitizeText(_ text: String) -> String {
        applyPatterns(text, replacements: writeTimePatterns)
    }

    // MARK: - 导出阶段：JSONL 行级脱敏

    /// 对单行 JSONL 执行导出脱敏；返回 nil 表示必须丢弃该行。
    func redactLine(_ line: String) -> String? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard let data = trimmed.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data),
              let dictionary = object as? [String: Any] else {
            return nil
        }
        guard let redacted = redactObject(dictionary),
              let output = try? JSONSerialization.data(withJSONObject: redacted,
                                                       options: [.sortedKeys]),
              let text = String(data: output, encoding: .utf8) else {
            return nil
        }
        return text
    }

    private func redactObject(_ object: [String: Any]) -> [String: Any]? {
        guard let timestamp = object["timestamp"] as? String, !timestamp.isEmpty,
              let levelRaw = object["level"] as? String,
              let moduleRaw = object["module"] as? String,
              let eventRaw = object["event"] as? String,
              let message = object["message"] as? String,
              let correlationID = object["correlation_id"] as? String else {
            return nil
        }
        // 级别与模块只接受枚举内的值；非法值说明该行不可信 → 丢弃
        guard DiagnosticLevel(rawValue: levelRaw) != nil else { return nil }
        let module = DiagnosticModule(rawValue: moduleRaw)?.rawValue ?? "OTHER"
        let event = Self.isSafeToken(eventRaw) ? eventRaw : "[REDACTED_EVENT]"
        let correlation = Self.isSafeCorrelationID(correlationID) ? correlationID : "[REDACTED]"
        let appVersion = Self.sanitizeVersion(object["app_version"] as? String)
        let osVersion = Self.sanitizeVersion(object["os_version"] as? String)

        var output: [String: Any] = [
            "timestamp": Self.sanitizeTimestamp(timestamp),
            "level": levelRaw,
            "module": module,
            "event": event,
            "message": redactText(message, key: "message"),
            "correlation_id": correlation,
            "app_version": appVersion,
            "os_version": osVersion,
        ]
        if let errorCode = object["error_code"] as? String {
            output["error_code"] = Self.isSafeToken(errorCode) ? errorCode : "[REDACTED]"
        }
        if let fields = object["fields"] as? [String: Any] {
            var redactedFields: [String: String] = [:]
            for (key, value) in fields {
                guard Self.isSafeToken(key), let stringValue = value as? String else { continue }
                redactedFields[key] = redactText(stringValue, key: key)
            }
            if !redactedFields.isEmpty {
                output["fields"] = redactedFields
            }
        }
        return output
    }

    private static func isSafeToken(_ value: String) -> Bool {
        guard (1...64).contains(value.count) else { return false }
        return value.range(of: "^[a-z0-9_]+$", options: .regularExpression) != nil
    }

    private static func isSafeCorrelationID(_ value: String) -> Bool {
        value.range(of: "^c-[0-9a-fA-F-]{36}$", options: .regularExpression) != nil
    }

    private static func sanitizeTimestamp(_ value: String) -> String {
        // ISO8601 或以数字/连字符/冒号/T/Z/+ 组成的固定格式，否则替换
        let allowed = CharacterSet(charactersIn: "0123456789-:T.Z+")
        return value.unicodeScalars.allSatisfy { allowed.contains($0) } ? value : "[REDACTED]"
    }

    private static func sanitizeVersion(_ value: String?) -> String {
        guard let value, !value.isEmpty else { return "[REDACTED]" }
        let allowed = CharacterSet(charactersIn: "0123456789. ()abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ")
        return value.unicodeScalars.allSatisfy { allowed.contains($0) } ? value : "[REDACTED]"
    }

    // MARK: - 导出阶段：字段值策略

    /// 对单个字段值执行导出脱敏。
    /// - `key` 为字段名时先按字段语义强制处理（敏感键 / 主机 / 用户 / 路径 / 文件名），
    ///   再叠加文本正则清刷。
    func redactText(_ text: String, key: String?) -> String {
        if let key {
            let normalized = key.lowercased().replacingOccurrences(of: "-", with: "_")
            if Self.secretKeys.contains(normalized) {
                return "[REDACTED]"
            }
            if Self.hostKeys.contains(normalized) {
                return anonymize(text, prefix: "host")
            }
            if Self.userKeys.contains(normalized) {
                return anonymize(text, prefix: "user")
            }
            if Self.pathKeys.contains(normalized) {
                return anonymize(text, prefix: "path")
            }
            if Self.fileKeys.contains(normalized) {
                return anonymize(text, prefix: "file")
            }
        }
        return Self.applyPatterns(text, replacements: Self.exportPatterns)
    }

    // MARK: - 敏感键集合

    private static let secretKeys: Set<String> = [
        "password", "passwd", "passphrase", "pwd", "secret", "token",
        "access_token", "refresh_token", "id_token", "api_key", "apikey",
        "authorization", "auth", "auth_key", "private_key", "client_secret",
        "credential", "credentials", "cookie", "session_key", "bearer",
        "ssh_password", "ssh_key", "api_token", "oauth_token", "github_token",
    ]

    private static let hostKeys: Set<String> = [
        "host", "hostname", "server", "server_name", "server_host", "address",
        "endpoint", "remote_host", "target_host", "ip", "ip_address",
    ]

    private static let userKeys: Set<String> = [
        "user", "username", "user_name", "account", "login", "owner", "uid",
    ]

    private static let pathKeys: Set<String> = [
        "path", "local_path", "remote_path", "directory", "dir", "target",
        "destination", "source", "cwd", "working_directory",
    ]

    private static let fileKeys: Set<String> = [
        "file", "filename", "file_name", "name", "display_name",
    ]

    // MARK: - 正则规则

    private struct ReplacementRule {
        let regex: NSRegularExpression
        let template: String

        init?(_ pattern: String, _ template: String, options: NSRegularExpression.Options = []) {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: options) else {
                return nil
            }
            self.regex = regex
            self.template = template
        }
    }

    /// 写入阶段规则：先用最保守的规则拦截明确的凭据与路径。
    private static let writeTimePatterns: [ReplacementRule] = [
        ReplacementRule("-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----[\\s\\S]*?-----END [A-Z0-9 ]*PRIVATE KEY-----",
                        "[REDACTED_PRIVATE_KEY]"),
        ReplacementRule("(?i)\\b(password|passwd|passphrase|pwd|token|access[_-]?token|refresh[_-]?token|api[_-]?key|apikey|secret|client[_-]?secret|authorization|auth[_-]?key|private[_-]?key|credential|cookie)\\b\\s*[:=]\\s*(\"[^\"]*\"|'[^']*'|[^\\s,;]+)",
                        "$1=[REDACTED]"),
        ReplacementRule("(?i)\\bBearer\\s+[A-Za-z0-9._~+/=-]{8,}", "Bearer [REDACTED]"),
        ReplacementRule("\\beyJ[A-Za-z0-9_-]{10,}\\.[A-Za-z0-9_-]{10,}\\.[A-Za-z0-9_-]{10,}\\b",
                        "[REDACTED_TOKEN]"),
        ReplacementRule("\\b(?:gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,})\\b",
                        "[REDACTED_TOKEN]"),
        ReplacementRule("\\bsk-[A-Za-z0-9_-]{16,}\\b", "[REDACTED_TOKEN]"),
        ReplacementRule("\\bAKIA[0-9A-Z]{16}\\b", "[REDACTED_TOKEN]"),
        ReplacementRule("\\b[0-9a-fA-F]{40,}\\b", "[REDACTED_TOKEN]"),
        ReplacementRule("\\b[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\\.[A-Za-z]{2,}\\b", "[EMAIL]"),
        ReplacementRule("\\b(?:\\d{1,3}\\.){3}\\d{1,3}\\b", "[IP]"),
        ReplacementRule("\\b(?:[0-9A-Fa-f]{1,4}:){7}[0-9A-Fa-f]{1,4}\\b", "[IP]"),
        ReplacementRule("\\b(?:[0-9A-Fa-f]{1,4}:){1,7}:(?:[0-9A-Fa-f]{1,4}(?::[0-9A-Fa-f]{1,4}){0,6})?\\b",
                        "[IP]"),
        ReplacementRule("/Users/[^\\s\"'()\\[\\],;]+", "[LOCAL_PATH]"),
        ReplacementRule("/home/[^\\s\"'()\\[\\],;]+", "[LOCAL_PATH]"),
        ReplacementRule("/root/[^\\s\"'()\\[\\],;]+", "[LOCAL_PATH]"),
        ReplacementRule("/var/folders/[^\\s\"'()\\[\\],;]+", "[LOCAL_PATH]"),
        ReplacementRule("~[A-Za-z0-9._/-]*", "[LOCAL_PATH]"),
        ReplacementRule("[A-Za-z]:\\\\Users\\\\[^\\s\"'()\\[\\],;]+", "[LOCAL_PATH]"),
        ReplacementRule("\\b[A-Za-z0-9._-]+@[A-Za-z0-9][A-Za-z0-9.-]*\\b", "[USER]@[HOST]"),
    ].compactMap { $0 }

    /// 导出阶段规则：在写入阶段已脱敏的基础上再兜底一次。
    private static let exportPatterns: [ReplacementRule] = [
        ReplacementRule("-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----[\\s\\S]*?-----END [A-Z0-9 ]*PRIVATE KEY-----",
                        "[REDACTED_PRIVATE_KEY]"),
        ReplacementRule("(?i)\\b(password|passwd|passphrase|pwd|token|access[_-]?token|refresh[_-]?token|api[_-]?key|apikey|secret|client[_-]?secret|authorization|auth[_-]?key|private[_-]?key|credential|cookie)\\b\\s*[:=]\\s*(\"[^\"]*\"|'[^']*'|[^\\s,;]+)",
                        "$1=[REDACTED]"),
        ReplacementRule("(?i)\\bBearer\\s+[A-Za-z0-9._~+/=-]{8,}", "Bearer [REDACTED]"),
        ReplacementRule("\\beyJ[A-Za-z0-9_-]{10,}\\.[A-Za-z0-9_-]{10,}\\.[A-Za-z0-9_-]{10,}\\b",
                        "[REDACTED_TOKEN]"),
        ReplacementRule("\\b(?:gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,})\\b",
                        "[REDACTED_TOKEN]"),
        ReplacementRule("\\bsk-[A-Za-z0-9_-]{16,}\\b", "[REDACTED_TOKEN]"),
        ReplacementRule("\\bAKIA[0-9A-Z]{16}\\b", "[REDACTED_TOKEN]"),
        ReplacementRule("\\b[0-9a-fA-F]{40,}\\b", "[REDACTED_TOKEN]"),
        ReplacementRule("\\b[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\\.[A-Za-z]{2,}\\b", "[EMAIL]"),
        ReplacementRule("\\b(?:\\d{1,3}\\.){3}\\d{1,3}\\b", "[IP]"),
        ReplacementRule("\\b(?:[0-9A-Fa-f]{1,4}:){7}[0-9A-Fa-f]{1,4}\\b", "[IP]"),
        ReplacementRule("\\b(?:[0-9A-Fa-f]{1,4}:){1,7}:(?:[0-9A-Fa-f]{1,4}(?::[0-9A-Fa-f]{1,4}){0,6})?\\b",
                        "[IP]"),
        ReplacementRule("/Users/[^\\s\"'()\\[\\],;]+", "[LOCAL_PATH]"),
        ReplacementRule("/home/[^\\s\"'()\\[\\],;]+", "[LOCAL_PATH]"),
        ReplacementRule("/root/[^\\s\"'()\\[\\],;]+", "[LOCAL_PATH]"),
        ReplacementRule("/var/folders/[^\\s\"'()\\[\\],;]+", "[LOCAL_PATH]"),
        ReplacementRule("~[A-Za-z0-9._/-]*", "[LOCAL_PATH]"),
        ReplacementRule("[A-Za-z]:\\\\Users\\\\[^\\s\"'()\\[\\],;]+", "[LOCAL_PATH]"),
        ReplacementRule("\\b[A-Za-z0-9._-]+@[A-Za-z0-9][A-Za-z0-9.-]*\\b", "[USER]@[HOST]"),
        ReplacementRule("(?i)\\b(user|username|account|login)\\s*[:=]\\s*[^\\s,;]+", "$1=[USER]"),
    ].compactMap { $0 }

    private static func applyPatterns(_ text: String,
                                      replacements: [ReplacementRule]) -> String {
        var result = text
        for rule in replacements {
            result = rule.regex.stringByReplacingMatches(
                in: result,
                options: [],
                range: NSRange(result.startIndex..<result.endIndex, in: result),
                withTemplate: rule.template
            )
        }
        return result
    }
}
