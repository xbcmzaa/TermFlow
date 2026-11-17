import Foundation

/// Phase 6 第二阶段：只读探针字段组。
/// 仅允许主机身份与 systemctl 失败服务查询，不包含日志、配置文件、环境变量或凭据。
enum ProbeFieldGroup: String, CaseIterable, Sendable {
    case identity
    case failedUnits
}

enum AIProbeError: Error, Equatable, Sendable {
    case connectionTimeout
    case commandTimeout
    case connectionFailed
    case authenticationFailed
    case hostKeyRejected
    case missingCredential
    case invalidConfiguration
    case rateLimited(retryAfter: TimeInterval)
    case invalidOutput
    case commandFailed
}

struct ProbeHostIdentity: Equatable, Sendable {
    let hostname: String?
    let systemName: String?
    let kernelRelease: String?
    let arch: String?
    let bootTime: String?
    /// 仅本地 SHA-256；原始 machine-id 不进入结果、日志或数据库
    let machineIDHash: String?
}

enum ProbeFailedUnitsStatus: String, Equatable, Sendable {
    case available
    case unsupported
    case permissionDenied
    case failed
    case timeout
}

struct ProbeFailedUnitsResult: Equatable, Sendable {
    let status: ProbeFailedUnitsStatus
    let units: [String]
    let message: String?
}

/// 探针结果来源。独立探针结果与监控采集严格分离，不写回 MonitorSession 基线。
enum ProbeResultSource: String, Equatable, Sendable {
    case independentProbe = "independent_probe"
}

struct AIProbeSnapshot: Equatable, Sendable {
    let configID: UUID
    /// 本次请求覆盖的字段组（含失败组）
    let groups: Set<ProbeFieldGroup>
    /// 固定为独立探针来源；不参与监控差分基线
    let source: ProbeResultSource = .independentProbe
    let identity: ProbeHostIdentity?
    let failedUnits: ProbeFailedUnitsResult?
    let errors: [ProbeFieldGroup: AIProbeError]
    /// 各字段组各自的采集完成时刻；失败组没有时间
    let groupCapturedAt: [ProbeFieldGroup: Date]
    let duration: TimeInterval
    let truncated: Bool
    /// 本次独立 SSH 握手实际收到的目标主机公钥指纹（SHA256:…）
    /// 来源是 `TOFUHostKeyValidator` 的握手挑战，不是配置、地址或历史缓存。
    let hostKeyFingerprint: String?
    let hostKeyKeyType: String?

    var hasData: Bool {
        identity != nil || failedUnits != nil
    }
}

struct AIProbeRequest: Sendable {
    let configID: UUID
    let groups: Set<ProbeFieldGroup>
    let config: SessionConfig
    let credentials: TerminalSession.Credentials
    let hostKeyDecider: @Sendable (HostKeyChallenge) async -> Bool
    let jumpPlan: SSHJumpPlan
    let connectTimeout: TimeInterval
    let commandTimeout: TimeInterval
    let outputLimit: Int
}

struct AIProbeRawOutcome: Sendable {
    var outputs: [ProbeFieldGroup: String] = [:]
    var errors: [ProbeFieldGroup: AIProbeError] = [:]
    var capturedAt: [ProbeFieldGroup: Date] = [:]
    var duration: TimeInterval = 0
    var truncated = false
    /// 握手阶段捕获的目标主机公钥指纹（与字段组无关）
    var hostKeyFingerprint: String?
    var hostKeyKeyType: String?
}

protocol AIProbeTransport: Sendable {
    /// 只执行 request.groups 对应的固定命令；失败按组返回，不抛出到调用方。
    func fetch(_ request: AIProbeRequest) async -> AIProbeRawOutcome
}
