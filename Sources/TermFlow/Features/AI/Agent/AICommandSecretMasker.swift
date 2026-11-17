import Foundation

// MARK: - 命令安全表示层（Phase 9A）
//
// 目标：把「实际执行命令」与「审批展示 / 数据库持久化内容」彻底分开。
// - 执行始终使用 `AIToolCommandPlan.command` 原文，绝不把脱敏标记当作参数下发；
// - 展示与落库使用 `AIToolCommandPlan.displayText`（本类型的输出），保留命令结构；
// - 本类型是纯函数，不记录、不缓存原始命令。
//
// 局限（如实）：这是基于常见命令行传参形式的规则匹配，无法覆盖所有第三方工具；
// 未识别出来的敏感参数不会被「假装脱敏」，审批界面会显示识别到的隐藏数量，
// 未识别到的凭据仍可能随命令进入任务记录（见 Phase 9 实施报告「已知风险」）。

struct AICommandMaskResult: Equatable, Sendable {
    /// 脱敏后的安全文本
    let text: String
    /// 识别并遮蔽的敏感参数数量
    let hiddenCount: Int

    var hasHiddenSecrets: Bool { hiddenCount > 0 }
}

enum AICommandSecretMasker {

    /// 命令参数遮蔽标记（与输出脱敏标记区分：命令标记表示「这里原本有一个凭据」）
    static let placeholder = "<已隐藏凭据>"

    /// 生成安全展示/持久化命令文本。
    static func mask(_ command: String) -> AICommandMaskResult {
        guard !command.isEmpty else { return AICommandMaskResult(text: command, hiddenCount: 0) }
        var work = command
        var count = 0
        for rule in commandRules {
            let outcome = apply(rule, to: work)
            work = outcome.0
            count += outcome.1
        }
        // 兜底：输出侧同一套规则（平台 Token / JWT / key=value / URL 认证等）
        let generic = AISensitiveInfoMasker.masked(work)
        if generic != work {
            count += 1
            work = generic
        }
        return AICommandMaskResult(text: work, hiddenCount: count)
    }

    /// 便捷入口：只需要安全文本时使用。
    static func masked(_ command: String) -> String {
        mask(command).text
    }

    // MARK: 规则

    private struct Rule {
        let regex: NSRegularExpression
        /// 需要替换的捕获组
        let group: Int

        init(_ pattern: String, group: Int) {
            self.regex = (try? NSRegularExpression(pattern: pattern)) ?? (try! NSRegularExpression(pattern: "(?!)"))
            self.group = group
        }
    }

    private static let commandRules: [Rule] = [
        // MySQL 系列短参数：mysql -u root -pMyPassword database
        Rule(#"(?i)(\b(?:mysql|mysqladmin|mysqldump|mariadb)\b[^\n]*?\s-p)([^\s'"]+)"#,
             group: 2),
        // --password=xxx / --password xxx / --token=xxx / --api-key=xxx ...
        Rule(#"(?i)(--(?:password|passwd|pwd|token|api-key|apikey|access-key|access-token|auth-token|secret|secret-key|client-secret|private-key)(?:=|\s+))("[^"]*"|'[^']*'|[^\s;]+)"#,
             group: 2),
        // 环境变量形式：PASSWORD=xxx / TOKEN=xxx（命令前后均可）
        Rule(#"(?i)(\b(?:password|passwd|pwd|token|api_key|apikey|access_key|access_token|auth_token|secret|secret_key|client_secret|private_key)=)("[^"]*"|'[^']*'|[^\s;]+)"#,
             group: 2),
        // Authorization: Bearer/Basic/Token xxx
        Rule(#"(?i)(authorization\s*[:=]\s*(?:bearer|basic|token)\s+)("[^"]*"|'[^']*'|[^\s"'\\]+)"#,
             group: 2),
        // 裸 Bearer Token（命令行中的 curl -H 等）
        Rule(#"(?i)(\bbearer\s+)([A-Za-z0-9._~+/=\-]{8,})"#,
             group: 2),
        // Cookie / Set-Cookie 头
        Rule(#"(?i)((?:set-)?cookie\s*[:=]\s*)("[^"]*"|'[^']*'|[^\r\n]+)"#,
             group: 2),
        // curl -u user:password
        Rule(#"(?i)(\bcurl\b[^\n]*?\s(?:-u|--user)\s+)([^\s:]+:[^\s]+)"#,
             group: 2),
        // URL 中的认证信息：scheme://user:pass@host
        Rule(#"(?i)\b([a-z][a-z0-9+.\-]*://[^\s/@:]+:)([^\s/@]+)(@)"#,
             group: 2),
        // echo 'password' | sudo -S ...
        Rule(#"(?i)(\becho\s+)(['"])([^'"]+)\2(\s*\|\s*sudo\s+-S)"#,
             group: 3),
        // sshpass -p xxx / docker login -p xxx（仅这些命令上下文，避免误伤 ssh -p 端口）
        Rule(#"(?i)(\b(?:sshpass|docker\s+login)\b[^\n]*?\s-p\s*)([^\s]+)"#,
             group: 2),
        // sudo -S 后直接跟密码（无管道）
        Rule(#"(?i)(\bsudo\b[^\n]*?\s-S\s+(?:-p\s+\S+\s+)?)([^\s;]+)"#,
             group: 2)
    ]

    /// 从后往前替换，避免匹配区间位移；返回替换后的文本与命中数。
    private static func apply(_ rule: Rule, to text: String) -> (String, Int) {
        let full = NSRange(text.startIndex..<text.endIndex, in: text)
        let matches = rule.regex.matches(in: text, options: [], range: full)
        guard !matches.isEmpty else { return (text, 0) }
        var result = text
        var count = 0
        for match in matches.reversed() {
            guard rule.group < match.numberOfRanges else { continue }
            let target = match.range(at: rule.group)
            guard target.location != NSNotFound,
                  let range = Range(target, in: result) else { continue }
            let value = String(result[range])
            if value == placeholder || value.hasPrefix(AISensitiveInfoMasker.markerPrefix) {
                continue
            }
            result.replaceSubrange(range, with: placeholder)
            count += 1
        }
        return (result, count)
    }
}
