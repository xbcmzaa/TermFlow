import Foundation
import AppKit

// MARK: - 参数安全校验器（v0.31.0 / v0.31.1 目标环境差异化）
//
// 参数安全四层防线，主防线是类型白名单，特殊字符黑名单只作补充防御；
// 黑名单按替换目标的运行环境差异化（Shell 与网络设备 CLI 独立处理）：
// 1. 长度限制：按类型 5–256 字符，拒绝超长输入；
// 2. 控制字符拒绝：U+0000–U+001F、U+007F 一律拒绝（含换行/回车/Tab）；
// 3. 类型白名单：每种类型一条严格的接受正则，匹配成功才放行（IPv6 结构校验交
//    系统 inet_pton）；
// 4. 目标差异化黑防线（shell / networkCLI / mixed 三档）：
//    - shell（Linux 命令模板）：拒 Shell 元字符与通配符（; | & $ ` ( ) < > \\ " ' ? [ ]）；
//    - networkCLI（网络设备模板）：拒 CLI 特殊字符（? 在线帮助、% 语法、
//      通配与越权尝试：? ; | $ ` % * [ ]）；
//    - mixed（目标不明确/混合）：两者并集，最保守。
// 校验通过后按占位符替换生成最终命令（PresetCommand.render），不做任何二次 Shell 解释。

/// 参数替换目标的运行环境（决定黑防线档位；白名单与长度/控制字符检查全档共用）
enum ParameterGuardContext: String, Hashable, Sendable {
    case shell
    case networkCLI
    case mixed
}

enum CommandSanitizer {

    // MARK: 单参数校验

    /// 校验并返回安全值；不合法返回 nil。返回值与输入完全一致（只校验不改写），
/// 保证用户所见即所发。target 决定黑防线档位（Shell 与网络 CLI 独立处理）。
    static func sanitize(_ raw: String,
                         type: ParameterType,
                         target: ParameterGuardContext = .mixed) -> String? {
        // 第 2 层：控制字符拒绝（对空串：可空参数由调用方处理，非空才走这里）
        guard !raw.isEmpty else { return nil }
        guard !containsControlCharacters(raw) else { return nil }

        // 第 1 层：长度限制
        guard raw.count <= maxRawLength(type) else { return nil }

        // 第 3 层：类型白名单
        guard whitelistMatches(raw, type: type) else { return nil }

        // 第 4 层：目标差异化黑防线（见文件头说明；mixed 为并集最保守）
        switch target {
        case .shell:
            guard !containsShellMetacharacters(raw) else { return nil }
        case .networkCLI:
            guard !containsCLISpecialCharacters(raw) else { return nil }
        case .mixed:
            guard !containsShellMetacharacters(raw),
                  !containsCLISpecialCharacters(raw) else { return nil }
        }

        return raw
    }

    // MARK: 整条命令最终检查

    /// 占位符替换完成后的整体安全检查：模板由应用内置（可信），
    /// 参数已逐一校验；这里再确认整条命令无控制字符，杜绝组合注入。
    static func finalize(command: String, parameters: [CommandParameter]) -> String? {
        guard !containsControlCharacters(command) else { return nil }
        // 模板中的占位符必须全部被替换（不允许残留 {X} 进入终端）
        for parameter in parameters where parameter.isRequired {
            if command.contains(parameter.placeholder) { return nil }
        }
        return command
    }

    // MARK: 各层实现

    /// 控制字符：C0 控制区 + DEL。换行回车 Tab 也在其中，绝不进入命令。
    static func containsControlCharacters(_ value: String) -> Bool {
        value.unicodeScalars.contains { scalar in
            (scalar.value <= 0x1F) || scalar.value == 0x7F
        }
    }

    /// Shell 元字符与通配符：管道、命令分隔、命令替换、变量、重定向、引号、
/// 通配符（? [ ]）、续行。白名单正则已排除，这里按字符出现即拒绝（黑名单只兜底）。
/// 注意：目标为 .shell 时 % 不在拒绝集（bash 中孤立 % 无注入能力，仅在算术/参数展开内生效）。
    static func containsShellMetacharacters(_ value: String) -> Bool {
        let forbidden: Set<Character> = [";", "|", "&", "$", "`", "(", ")",
                                         "<", ">", "\\", "\"", "'", "?", "[", "]",
                                         "\n", "\r"]
        return value.contains { forbidden.contains($0) }
    }

    /// 网络设备 CLI 特殊字符：?（在线帮助，Cisco/华为体系下直接触发帮助分页）、
/// %（部分 CLI 语法特殊含义）、通配与越权尝试（* [ ]）、
/// 管道/命令分隔（部分 CLI 支持过滤管道）。目标为 .networkCLI 时启用。
    static func containsCLISpecialCharacters(_ value: String) -> Bool {
        let forbidden: Set<Character> = ["?", ";", "|", "$", "`", "%", "*", "[", "]",
                                         "\n", "\r"]
        return value.contains { forbidden.contains($0) }
    }

    private static func maxRawLength(_ type: ParameterType) -> Int {
        switch type {
        case .ip: return 45          // IPv6 最长 45 字符
        case .host: return 253        // DNS 主机名上限
        case .serviceName: return 64  // systemd 服务名上限
        case .path: return 256
        case .port: return 5
        case .text: return 128
        }
    }

    private static func whitelistMatches(_ value: String, type: ParameterType) -> Bool {
        switch type {
        case .ip:
            return isValidIPv4(value) || isValidIPv6(value)
        case .host:
            // RFC 1123 主机名：字母数字、点、连字符、下划线（内网惯例）
            guard let regex = try? NSRegularExpression(pattern: "^[A-Za-z0-9._-]{1,253}$") else { return false }
            return regex.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)) != nil
        case .serviceName:
            // systemd 服务名：字母数字、点、@、下划线、连字符
            guard let regex = try? NSRegularExpression(pattern: "^[A-Za-z0-9._@-]{1,64}$") else { return false }
            return regex.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)) != nil
        case .path:
            // POSIX 路径：以 / 或 ~ 开头；允许字母数字与安全标点；不含空格与引号
            guard let regex = try? NSRegularExpression(pattern: "^[~/][A-Za-z0-9._~:@%+=,/\\-]{0,255}$") else { return false }
            return regex.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)) != nil
        case .port:
            guard let number = Int(value), (1...65_535).contains(number) else { return false }
            return true
        case .text:
            // 通用文本：保守字符集（不含空格之外的复杂语法；空格允许但经双层黑名单约束）
            guard let regex = try? NSRegularExpression(pattern: "^[A-Za-z0-9._@%+=,\\-/ ]{1,128}$") else { return false }
            return regex.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)) != nil
        }
    }

    static func isValidIPv4(_ value: String) -> Bool {
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return false }
        for part in parts {
            guard let number = Int(part), (0...255).contains(number) else { return false }
            // 拒绝前导零（防八进制歧义）
            guard part.count == String(number).count else { return false }
        }
        return true
    }

    static func isValidIPv6(_ value: String) -> Bool {
        // 白名单正则先行：只允许十六进制、冒号、IPv4 尾段字符（前置于本函数的
        // 控制字符 / 长度 / 元字符防线已拦截其余风险）
        guard let regex = try? NSRegularExpression(pattern: "^[0-9A-Fa-f:.]{2,45}$") else { return false }
        guard regex.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)) != nil else {
            return false
        }
        // 结构校验交给系统 inet_pton（权威实现，正确处理 :: 缩写与 IPv4 映射尾段；
        // 手写分组解析对开头的 "::" 容易误判，故不自行拆组）
        var addr = in6_addr()
        return value.withCString { inet_pton(AF_INET6, $0, &addr) == 1 }
    }

    // MARK: Snippet（自定义命令）发送前的兜底校验
    //
    // 旧自定义命令内容是用户自己写的，语义是「点击即发送原文」，不做白名单拦截；
    // 但仍拒绝控制字符（历史数据或粘贴引入），防止跨行注入。

    static func isSafeToSend(_ content: String) -> Bool {
        !containsControlCharacters(content)
    }
}

// MARK: - 高风险命令二次确认（v0.31.0）
//
// 生产环境弹 NSAlert（显示命令内容与影响，不允许静默执行）；
// 测试可注入 handler 覆盖，避免单测卡在模态循环。

enum HighRiskConfirmation {

    @MainActor static var handler: ((_ command: String, _ riskLabel: String) -> Bool)? = nil

    /// 确认是否执行高风险命令；返回 false = 用户取消
    @MainActor static func confirm(command: String, riskLabel: String) -> Bool {
        if let handler {
            return handler(command, riskLabel)
        }
        let alert = NSAlert()
        alert.messageText = "确认执行高风险命令？"
        alert.informativeText = "将发送：\(command)\n\n该命令风险等级为「\(riskLabel)」，可能修改配置、删除数据或影响业务。"
        alert.alertStyle = .warning
        alert.addButton(withTitle: "确认执行")
        alert.addButton(withTitle: "取消")
        return alert.runModal() == .alertFirstButtonReturn
    }
}
