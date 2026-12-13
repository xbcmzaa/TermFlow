import Foundation

// MARK: - TF-OPS-01 / Phase 1：统一资源模型
//
// 设计约束（docs/audit/TF_OPS_01_ARCHITECTURE.md）：
// - 资源之间只保存稳定 UUID 引用，不复制凭据内容；
// - 私钥/密码/代理认证只存 SecretStore（由 secretAccount 指向）；
// - 旧 SessionConfig.auth/keyPath 与旧 forwardsJSON 继续可读，本模型不删除旧路径；
// - 运行实例不在这里建模：运行时 ID 使用 TerminalSession.id，见 PortForwardManager / MonitorCoordinator。

// MARK: - 枚举

/// Identity 的认证类型。
/// - `key`：引用 SSH Key；`password`：引用 Credential；
/// - `agent`：系统 SSH Agent（能力需探测）；`certificate`：SSH 证书（能力需探测）。
enum OpsIdentityAuthType: String, Codable, CaseIterable, Hashable, Sendable {
    case password
    case key
    case agent
    case certificate

    var label: String {
        switch self {
        case .password: return "密码"
        case .key: return "SSH Key"
        case .agent: return "SSH Agent"
        case .certificate: return "SSH 证书"
        }
    }
}

/// SSH Key 算法。RSA 的认证支持取决于当前 SSH 栈能力，见 `SSHCapabilityProbe`。
enum OpsSSHKeyAlgorithm: String, Codable, CaseIterable, Hashable, Sendable {
    case ed25519
    case ecdsaP256
    case ecdsaP384
    case ecdsaP521
    case rsa2048
    case rsa4096

    var label: String {
        switch self {
        case .ed25519: return "ED25519"
        case .ecdsaP256: return "ECDSA P-256"
        case .ecdsaP384: return "ECDSA P-384"
        case .ecdsaP521: return "ECDSA P-521"
        case .rsa2048: return "RSA 2048"
        case .rsa4096: return "RSA 4096"
        }
    }

    var isRSA: Bool {
        self == .rsa2048 || self == .rsa4096
    }

    /// Citadel 0.12 认证支持范围：Ed25519 / ECDSA；RSA 仅 SHA-1，现代服务器默认拒绝。
    var isSupportedBySSHEngine: Bool { !isRSA }

    /// 传给系统 ssh-keygen 的密钥类型。
    var keygenType: String {
        switch self {
        case .ed25519: return "ed25519"
        case .ecdsaP256, .ecdsaP384, .ecdsaP521: return "ecdsa"
        case .rsa2048, .rsa4096: return "rsa"
        }
    }

    /// ssh-keygen 位数（Ed25519 不需要）。
    var keygenBits: Int? {
        switch self {
        case .ed25519: return nil
        case .ecdsaP256: return 256
        case .ecdsaP384: return 384
        case .ecdsaP521: return 521
        case .rsa2048: return 2048
        case .rsa4096: return 4096
        }
    }
}

/// SSH Key 来源。
enum OpsSSHKeySource: String, Codable, CaseIterable, Hashable, Sendable {
    case generated
    case importedFile
    case importedPaste

    var label: String {
        switch self {
        case .generated: return "应用生成"
        case .importedFile: return "导入文件"
        case .importedPaste: return "粘贴导入"
        }
    }
}

/// 凭据类型。所有凭据内容都存 SecretStore，不进入 SQLite。
enum OpsCredentialKind: String, Codable, CaseIterable, Hashable, Sendable {
    case sshPassword
    case proxyPassword
    case rdpPassword

    var label: String {
        switch self {
        case .sshPassword: return "SSH 密码"
        case .proxyPassword: return "代理认证"
        case .rdpPassword: return "RDP 密码"
        }
    }
}

/// 代理类型。
enum OpsProxyKind: String, Codable, CaseIterable, Hashable, Sendable {
    case http
    case socks5
    case command

    var label: String {
        switch self {
        case .http: return "HTTP"
        case .socks5: return "SOCKS5"
        case .command: return "ProxyCommand"
        }
    }

    /// 是否需要 host/port。
    var requiresHostPort: Bool { self != .command }
}

/// 端口转发类型。
enum OpsForwardKind: String, Codable, CaseIterable, Hashable, Sendable {
    case local
    case remote
    case dynamic

    var label: String {
        switch self {
        case .local: return "本地转发 -L"
        case .remote: return "远程转发 -R"
        case .dynamic: return "动态转发 -D"
        }
    }

    /// 是否需要远端 host/port。
    var requiresRemoteEndpoint: Bool { self != .dynamic }
}

/// 监控面板布局。
enum OpsMonitorPanelLayout: String, Codable, CaseIterable, Hashable, Sendable {
    case list
    case chart
    case compare

    var label: String {
        switch self {
        case .list: return "列表"
        case .chart: return "图表"
        case .compare: return "多主机对比"
        }
    }
}

// MARK: - Identity

struct OpsIdentity: Codable, Identifiable, Hashable, Sendable {
    var id: UUID = UUID()
    var name: String = ""
    var username: String = ""
    var authType: OpsIdentityAuthType = .password
    var keyID: UUID?
    var credentialID: UUID?
    var certificateID: UUID?
    /// `none` = 未启用；`agent` = 使用 ssh-agent 签名（TF-OPS-WORKBENCH-02 §5.2）。
    var agentMode: String = "none"
    /// 选中的 ssh-agent 身份（公钥 wire blob 的 base64；不含私钥）。
    var agentIdentity: String = ""
    var createdAt: Date = Date()
    var updatedAt: Date = Date()

    /// 认证方式展示文案。
    var authLabel: String {
        switch authType {
        case .password: return "密码认证"
        case .key: return "SSH Key 认证"
        case .agent: return "SSH Agent"
        case .certificate: return "SSH Certificate"
        }
    }

    /// 配置完整性检查：返回面向用户的缺失项（空数组 = 完整）。
    /// - Parameter requiringCredentialReference: 密码认证是否必须已引用凭据。
    ///   身份编辑器里「直接输入密码」时凭据在保存瞬间才创建，传 `false` 跳过该项。
    func validationIssues(requiringCredentialReference: Bool = true) -> [String] {
        var issues: [String] = []
        if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            issues.append("缺少身份名称")
        }
        if username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            issues.append("缺少用户名")
        }
        switch authType {
        case .password:
            if requiringCredentialReference && credentialID == nil {
                issues.append("密码认证缺少凭据引用")
            }
        case .key:
            if keyID == nil { issues.append("SSH Key 认证缺少密钥引用") }
        case .agent:
            if agentMode == "none" { issues.append("SSH Agent 未启用") }
            if agentIdentity.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                issues.append("SSH Agent 未选择身份")
            }
        case .certificate:
            if certificateID == nil { issues.append("证书认证缺少证书引用") }
            if keyID == nil { issues.append("证书认证缺少私钥引用") }
        }
        return issues
    }
}

// MARK: - SSH Key（元数据；私钥在 SecretStore）

struct OpsSSHKey: Codable, Identifiable, Hashable, Sendable {
    var id: UUID = UUID()
    var name: String = ""
    var algorithm: OpsSSHKeyAlgorithm = .ed25519
    /// OpenSSH 公钥文本（可公开）。
    var publicKey: String = ""
    /// `SHA256:...` 指纹。
    var fingerprintSHA256: String = ""
    var comment: String = ""
    /// SecretStore 账号，例如 `workbench.sshkey:<uuid>`。
    var secretAccount: String = ""
    /// 口令是否存在（只存布尔，不存口令）。
    var hasPassphrase: Bool = false
    /// 托管私钥文件路径（仅在需要文件路径的旧链路上使用）。
    var managedFilePath: String?
    var source: OpsSSHKeySource = .generated
    var createdAt: Date = Date()
    var updatedAt: Date = Date()

    static func secretAccount(for id: UUID) -> String {
        "workbench.sshkey:\(id.uuidString)"
    }

    static func passphraseAccount(for id: UUID) -> String {
        "workbench.sshkey.passphrase:\(id.uuidString)"
    }
}

// MARK: - Credential（内容在 SecretStore）

struct OpsCredential: Codable, Identifiable, Hashable, Sendable {
    var id: UUID = UUID()
    var name: String = ""
    var kind: OpsCredentialKind = .sshPassword
    /// 可选：代理/RDP 用户名（SSH 密码的用户名在 Identity 上）。
    var username: String?
    /// SecretStore 账号，例如 `workbench.credential:<uuid>`。
    var secretAccount: String = ""
    var createdAt: Date = Date()
    var updatedAt: Date = Date()

    static func secretAccount(for id: UUID) -> String {
        "workbench.credential:\(id.uuidString)"
    }
}

// MARK: - SSH Certificate（元数据；证书本身可公开）

/// TF-OPS-WORKBENCH-02 §5.3：OpenSSH 用户证书。
///
/// 证书是**公开**信息（由 CA 对用户公钥签名得到），因此原文与元数据都存 SQLite；
/// 私钥仍然走 `OpsSSHKey`（受管文件 + Vault 口令）。
struct OpsSSHCertificate: Codable, Identifiable, Hashable, Sendable {
    var id: UUID = UUID()
    var name: String = ""
    /// 证书原文：`ssh-ed25519-cert-v01@openssh.com AAAA... [comment]`。
    var certificateText: String = ""
    /// 导入来源路径（仅展示，不参与认证）。
    var publicCertPath: String = ""
    /// 证书类型，如 `ssh-ed25519-cert-v01@openssh.com`。
    var keyType: String = ""
    /// 证书内层公钥算法，如 `ssh-ed25519`。
    var baseAlgorithm: String = ""
    /// CA 写入的 Key ID。
    var keyID: String = ""
    /// 允许的主体（空 = 不限）。
    var principals: [String] = []
    /// 生效时间；nil 表示解析时缺失。
    var validAfter: Date?
    /// 失效时间；nil 表示解析时缺失。
    var validBefore: Date?
    /// CA 公钥指纹（用户可据此核对签发方）。
    var caFingerprintSHA256: String = ""
    /// 证书内公钥指纹（与所选私钥的公钥指纹一致才算匹配）。
    var publicKeyFingerprintSHA256: String = ""
    var createdAt: Date = Date()
    var updatedAt: Date = Date()

    func isExpired(now: Date = Date()) -> Bool {
        guard let validBefore else { return false }
        return validBefore <= now
    }

    func isNotYetValid(now: Date = Date()) -> Bool {
        guard let validAfter else { return false }
        return validAfter > now
    }

    /// 面向用户的可用性问题（空数组 = 可用）。
    func issues(now: Date = Date()) -> [String] {
        var issues: [String] = []
        if certificateText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            issues.append("缺少证书内容")
        }
        if isNotYetValid(now: now) { issues.append("证书尚未生效") }
        if isExpired(now: now) { issues.append("证书已过期") }
        return issues
    }
}

// MARK: - Proxy Profile

struct OpsProxyProfile: Codable, Identifiable, Hashable, Sendable {
    var id: UUID = UUID()
    var name: String = ""
    var kind: OpsProxyKind = .socks5
    var host: String = ""
    var port: Int = 1080
    /// 展示用用户名；密码只存 Credential。
    var username: String = ""
    var credentialID: UUID?
    /// ProxyCommand 模板，`%h` / `%p` 占位。
    var command: String = ""
    var enabled: Bool = true
    var createdAt: Date = Date()
    var updatedAt: Date = Date()

    func validationIssues() -> [String] {
        var issues: [String] = []
        if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            issues.append("缺少代理名称")
        }
        switch kind {
        case .http, .socks5:
            if host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                issues.append("缺少代理地址")
            }
            if !(1...65535).contains(port) {
                issues.append("代理端口非法（1-65535）")
            }
        case .command:
            if command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                issues.append("缺少 ProxyCommand")
            } else if !command.contains("%h") || !command.contains("%p") {
                issues.append("ProxyCommand 必须包含 %h 与 %p")
            }
        }
        return issues
    }
}

// MARK: - Port Forward Rule

struct OpsForwardRule: Codable, Identifiable, Hashable, Sendable {
    var id: UUID = UUID()
    var name: String = ""
    var kind: OpsForwardKind = .local
    /// 规则所属主机配置（SessionConfig.id）。
    var sessionID: UUID
    var localHost: String = "127.0.0.1"
    var localPort: Int = 0
    var remoteHost: String = ""
    var remotePort: Int = 0
    var autoStart: Bool = false
    var autoResume: Bool = false
    var enabled: Bool = true
    /// TF-OPS-WORKBENCH-02 §7.4：`-D` 的 SOCKS5 用户名密码认证（仅动态转发生效）。
    var socksAuthEnabled: Bool = false
    /// SOCKS5 用户名（明文无害；密码只存 Credential）。
    var socksUsername: String = ""
    /// 密码所在的 `OpsCredential`（SecretStore 存储，数据库只存引用）。
    var socksCredentialID: UUID?
    var createdAt: Date = Date()
    var updatedAt: Date = Date()

    /// 监听地址是否只在本机回环（安全默认）。
    var isLoopbackBind: Bool {
        let value = localHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return value.isEmpty || value == "127.0.0.1" || value == "localhost" || value == "::1"
    }

    func validationIssues() -> [String] {
        var issues: [String] = []
        if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            issues.append("缺少规则名称")
        }
        if !(1...65535).contains(localPort) {
            issues.append("本地端口非法（1-65535）")
        }
        if kind == .dynamic {
            // -D 只需要本地监听地址/端口；认证信息在启用时必须完整。
            if socksAuthEnabled {
                if socksUsername.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    issues.append("SOCKS5 认证缺少用户名")
                }
                if socksCredentialID == nil {
                    issues.append("SOCKS5 认证缺少密码凭据")
                }
            }
            return issues
        }
        if remoteHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            issues.append("缺少远端主机")
        }
        if !(1...65535).contains(remotePort) {
            issues.append("远端端口非法（1-65535）")
        }
        return issues
    }

    /// 从旧 `ForwardRule`（只有 -L 三字段）桥接为运行时规则（不落库，除非用户确认迁移）。
    static func legacy(_ rule: ForwardRule, sessionID: UUID, index: Int) -> OpsForwardRule {
        OpsForwardRule(
            id: rule.id,
            name: "本地转发 \(rule.localPort)",
            kind: .local,
            sessionID: sessionID,
            localHost: "127.0.0.1",
            localPort: rule.localPort,
            remoteHost: rule.remoteHost,
            remotePort: rule.remotePort,
            autoStart: false,
            autoResume: false,
            enabled: true
        )
    }
}

// MARK: - Monitor Panel

struct OpsMonitorPanel: Codable, Identifiable, Hashable, Sendable {
    var id: UUID = UUID()
    var name: String = ""
    var refreshInterval: TimeInterval = 5
    var layout: OpsMonitorPanelLayout = .list
    /// 选中指标 rawValue 列表；空 = 默认指标集。
    var metrics: [String] = []
    var createdAt: Date = Date()
    var updatedAt: Date = Date()
}

/// 监控面板与主机的关联（多对多）。
struct OpsMonitorPanelHost: Codable, Hashable, Sendable {
    var panelID: UUID
    var sessionID: UUID
    var sortOrder: Int = 0
}

// MARK: - Note

struct OpsNote: Codable, Identifiable, Hashable, Sendable {
    var id: UUID = UUID()
    var title: String = ""
    var bodyMarkdown: String = ""
    var group: String = ""
    var createdAt: Date = Date()
    var updatedAt: Date = Date()

    /// 从正文首个一级/二级标题推导标题（无标题时用首行）。
    var derivedTitle: String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        for line in bodyMarkdown.split(separator: "\n", omittingEmptySubsequences: false) {
            let text = line.trimmingCharacters(in: .whitespaces)
            if text.hasPrefix("#") {
                let heading = text.drop(while: { $0 == "#" }).trimmingCharacters(in: .whitespaces)
                if !heading.isEmpty { return heading }
            }
        }
        let first = bodyMarkdown.split(separator: "\n").first.map(String.init) ?? ""
        return first.isEmpty ? "未命名笔记" : first
    }
}

/// 笔记与主机的关联；主机删除后笔记保留，关联可清理或标记失效。
struct OpsNoteHost: Codable, Hashable, Sendable {
    var noteID: UUID
    var sessionID: UUID
}
