import Foundation

// MARK: - 远端身份信号

/// 一次身份校验使用的远端信号。
/// `machineIDHash` 只能是本地 SHA-256；原始 `/etc/machine-id` 不进入该结构。
struct ServerIdentitySignals: Equatable, Sendable {
    /// 本次 SSH 握手实际收到的目标主机公钥指纹（SHA256:…）
    let hostKeyFingerprint: String?
    let hostKeyKeyType: String?
    /// machine-id 的本地 SHA-256；原始值不进入该结构
    let machineIDHash: String?
    let hostname: String?
    let systemName: String?
    let kernelRelease: String?
    let bootTime: String?

    init(hostKeyFingerprint: String? = nil,
         hostKeyKeyType: String? = nil,
         machineIDHash: String? = nil,
         hostname: String? = nil,
         systemName: String? = nil,
         kernelRelease: String? = nil,
         bootTime: String? = nil) {
        self.hostKeyFingerprint = hostKeyFingerprint
        self.hostKeyKeyType = hostKeyKeyType
        self.machineIDHash = machineIDHash
        self.hostname = hostname
        self.systemName = systemName
        self.kernelRelease = kernelRelease
        self.bootTime = bootTime
    }
}

extension AIProbeSnapshot {
    /// 探针快照 → 身份信号；Host Key 来自握手捕获，machine-id 只保留哈希。
    var identitySignals: ServerIdentitySignals {
        ServerIdentitySignals(
            hostKeyFingerprint: hostKeyFingerprint,
            hostKeyKeyType: hostKeyKeyType,
            machineIDHash: identity?.machineIDHash,
            hostname: identity?.hostname,
            systemName: identity?.systemName,
            kernelRelease: identity?.kernelRelease,
            bootTime: identity?.bootTime
        )
    }
}

// MARK: - 身份判定

enum ServerIdentityConfidence: String, Equatable, Sendable {
    /// Host Key 与 machine-id 哈希均可比对，辅助信息完整
    case strong
    /// 任一端缺失或辅助信息不完整，但至少有一项强信号
    case degraded
    /// Host Key 与 machine-id 同时缺失
    case low
}

enum ServerIdentityDegradedReason: String, Hashable, Sendable {
    case hostKeyUnavailable
    case machineIDUnavailable
    case auxiliaryIncomplete
    /// Host Key 与 machine-id 同时缺失
    case lowConfidence
}

enum ServerIdentityConflict: String, Equatable, Sendable {
    case hostKeyChanged
    case machineIDChanged
    case hostnameChanged
    case osChanged
    case kernelChanged
    case bootTimeChanged
    /// 本次握手指纹与已信任指纹不一致（附加时预检）
    case untrustedHostKey
}

enum ServerIdentityVerdict: Equatable, Sendable {
    case unbound
    case strong
    case degraded(Set<ServerIdentityDegradedReason>)
    case lowConfidence
    case conflict(ServerIdentityConflict)
}

// MARK: - 上下文绑定

/// `configID + runtimeSessionID + connectionInstanceID + 远端身份`。
/// 仅存在于内存；不写数据库、不写日志、不持久化。
struct ServerContextBinding: Equatable, Sendable {
    let conversationID: UUID
    let configID: UUID
    let runtimeSessionID: UUID
    /// 每次真正建立 SSH 连接生成的实例标识（同一 TerminalSession 重连会变化）
    let connectionInstanceID: UUID
    let displayName: String
    let host: String
    let username: String
    let port: Int
    let boundAt: Date
    let identityAtBind: ServerIdentitySignals
    var confidence: ServerIdentityConfidence
    var degradedReasons: Set<ServerIdentityDegradedReason>
    /// 绑定生命周期版本；任何失效都会递增
    var contextEpoch: UInt64
    /// Host Key 与 machine-id 同时缺失时的一次性风险确认（仅当前连接实例有效）
    var lowConfidenceConfirmed: Bool
    /// 首次上下文预览已被用户确认的绑定版本；失效/重新绑定后必须重新确认
    var previewConfirmedEpoch: UInt64?
    var invalidation: ServerContextInvalidation?
    var lastVerifiedAt: Date?
}

enum ServerContextInvalidation: Equatable, Sendable {
    /// 目标连接实例断开（含重连开始、标签关闭）
    case connectionLost
    /// 目标运行时连接已被新的连接实例替换（防御性状态）
    case targetConnectionChanged
    case identityConflict(ServerIdentityConflict)
}

enum ServerContextState: Equatable, Sendable {
    case unbound
    case active
    case identityDegraded(Set<ServerIdentityDegradedReason>)
    case identityConflict(ServerIdentityConflict)
    case disconnected
    case invalidated(ServerContextInvalidation)
}

// MARK: - 附加与组装

enum ServerContextAttachOutcome: Equatable, Sendable {
    case attached
    /// Host Key 与 machine-id 同时缺失，需要一次性身份风险确认后再附加
    case requiresLowConfidenceConfirmation
    case rejected(ServerContextAttachRejection)

    var isAttached: Bool {
        if case .attached = self { return true }
        return false
    }
}

enum ServerContextAttachRejection: Equatable, Sendable {
    /// 目标运行时 SSH 连接不存在（未连接/已断开/标签已关闭）
    case targetNotConnected
    case identityConflict(ServerIdentityConflict)
}

/// 上下文组装票据：发送/注入前必须校验；失效后不得继续组装或注入。
struct ServerContextAssemblyTicket: Equatable, Sendable {
    let conversationID: UUID
    let configID: UUID
    let runtimeSessionID: UUID
    let connectionInstanceID: UUID
    let contextEpoch: UInt64
}
