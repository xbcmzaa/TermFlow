import Foundation

// MARK: - TF-DIAGNOSTIC-LOGGING 统一诊断日志数据模型
//
// 设计原则：
// 1) 日志只承载排查所需的安全字段（模块 / 事件 / 级别 / 错误码 / 关联 ID / 计数 / 耗时）；
// 2) 敏感字段通过 `DiagnosticField.sensitivity` 显式标记，写入阶段即按策略处理；
// 3) 导出阶段再由 `DiagnosticLogRedactor` 做一次独立二次脱敏。

/// 日志级别。生产默认 INFO 及以上，DEBUG 默认关闭。
enum DiagnosticLevel: String, Codable, Sendable, CaseIterable, Comparable {
    case debug = "DEBUG"
    case info = "INFO"
    case notice = "NOTICE"
    case warning = "WARNING"
    case error = "ERROR"
    case critical = "CRITICAL"

    var rank: Int {
        switch self {
        case .debug: return 0
        case .info: return 1
        case .notice: return 2
        case .warning: return 3
        case .error: return 4
        case .critical: return 5
        }
    }

    static func < (lhs: DiagnosticLevel, rhs: DiagnosticLevel) -> Bool {
        lhs.rank < rhs.rank
    }
}

/// 日志模块。仅用于诊断归类，不包含任何用户数据。
enum DiagnosticModule: String, Codable, Sendable, CaseIterable {
    case app = "APP"
    case ssh = "SSH"
    case sftp = "SFTP"
    case rdp = "RDP"
    case vnc = "VNC"
    case transfer = "TRANSFER"
    case ai = "AI"
    case secretStore = "SECRET_STORE"
    case monitor = "MONITOR"
    case other = "OTHER"
}

/// 字段敏感性分类。结构化字段必须显式声明；默认按公开值处理。
enum DiagnosticSensitivity: String, Codable, Sendable {
    /// 开发者构造的安全常量（事件名、计数、耗时、布尔状态等）
    case publicValue
    /// 密码 / Token / API Key / 私钥等，写入即替换为 [REDACTED]
    case secret
    case email
    case ipAddress
    case hostName
    case userName
    case localPath
    case remotePath
    case fileName
    /// 自由文本，写入与导出时均执行强脱敏
    case freeText
}

/// 结构化字段。
struct DiagnosticField: Sendable, Equatable {
    let key: String
    let value: String
    let sensitivity: DiagnosticSensitivity

    init(_ key: String, _ value: String, sensitivity: DiagnosticSensitivity = .publicValue) {
        self.key = key
        self.value = value
        self.sensitivity = sensitivity
    }

    static func publicValue(_ key: String, _ value: String) -> DiagnosticField {
        DiagnosticField(key, value, sensitivity: .publicValue)
    }

    static func count(_ key: String, _ value: Int) -> DiagnosticField {
        DiagnosticField(key, String(value), sensitivity: .publicValue)
    }

    static func duration(_ key: String, milliseconds: Int) -> DiagnosticField {
        DiagnosticField(key, "\(milliseconds)ms", sensitivity: .publicValue)
    }

    static func secret(_ key: String, _ value: String) -> DiagnosticField {
        DiagnosticField(key, value, sensitivity: .secret)
    }

    static func email(_ key: String, _ value: String) -> DiagnosticField {
        DiagnosticField(key, value, sensitivity: .email)
    }

    static func ipAddress(_ key: String, _ value: String) -> DiagnosticField {
        DiagnosticField(key, value, sensitivity: .ipAddress)
    }

    static func hostName(_ key: String, _ value: String) -> DiagnosticField {
        DiagnosticField(key, value, sensitivity: .hostName)
    }

    static func userName(_ key: String, _ value: String) -> DiagnosticField {
        DiagnosticField(key, value, sensitivity: .userName)
    }

    static func localPath(_ key: String, _ value: String) -> DiagnosticField {
        DiagnosticField(key, value, sensitivity: .localPath)
    }

    static func remotePath(_ key: String, _ value: String) -> DiagnosticField {
        DiagnosticField(key, value, sensitivity: .remotePath)
    }

    static func fileName(_ key: String, _ value: String) -> DiagnosticField {
        DiagnosticField(key, value, sensitivity: .fileName)
    }

    static func freeText(_ key: String, _ value: String) -> DiagnosticField {
        DiagnosticField(key, value, sensitivity: .freeText)
    }
}

/// 一条待写入的诊断记录（内存态，写入前完成字段级脱敏）。
struct DiagnosticRecord: Sendable {
    let timestamp: Date
    let level: DiagnosticLevel
    let module: DiagnosticModule
    let event: String
    let message: String
    let errorCode: String?
    let correlationID: String
    let fields: [DiagnosticField]
}

/// 日志系统配置。
struct DiagnosticLogConfig: Sendable {
    var directoryURL: URL
    var minimumLevel: DiagnosticLevel
    /// 单文件上限（默认 5 MB）
    var maxFileSize: Int
    /// 日志目录总占用上限（默认 50 MB）
    var maxTotalSize: Int
    /// 保留天数（默认 7 天）
    var retentionDays: Int
    var appVersion: String
    var osVersion: String
    /// 是否为正式 App Bundle（测试/命令行环境下仅用于跳过应用级事件）
    var isAppBundle: Bool

    static let defaultCurrentFileName = "diagnostic-current.log"
    static let filePrefix = "diagnostic-"

    init(directoryURL: URL,
         minimumLevel: DiagnosticLevel = .info,
         maxFileSize: Int = 5 * 1024 * 1024,
         maxTotalSize: Int = 50 * 1024 * 1024,
         retentionDays: Int = 7,
         appVersion: String = DiagnosticLogConfig.readAppVersion(),
         osVersion: String = DiagnosticLogConfig.readOSVersion(),
         isAppBundle: Bool = DiagnosticLogConfig.readIsAppBundle()) {
        self.directoryURL = directoryURL
        self.minimumLevel = minimumLevel
        self.maxFileSize = maxFileSize
        self.maxTotalSize = maxTotalSize
        self.retentionDays = retentionDays
        self.appVersion = appVersion
        self.osVersion = osVersion
        self.isAppBundle = isAppBundle
    }

    /// 生产配置：`~/Library/Application Support/TermFlow/Logs/`。
    /// 非正式 App Bundle（单元测试、`swift run`）落到临时目录，避免污染真实日志。
    static func production() -> DiagnosticLogConfig {
        let environment = ProcessInfo.processInfo.environment
        let levelOverride = environment["TERMFLOW_DIAGNOSTIC_LOG_LEVEL"]
            .flatMap { DiagnosticLevel(rawValue: $0.uppercased()) }
        let isApp = readIsAppBundle()
        let base: URL
        if isApp {
            let support = FileManager.default.urls(for: .applicationSupportDirectory,
                                                   in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            base = support.appendingPathComponent("TermFlow/Logs", isDirectory: true)
        } else {
            base = FileManager.default.temporaryDirectory
                .appendingPathComponent("TermFlowDiagnostics-Tests/Logs", isDirectory: true)
        }
        return DiagnosticLogConfig(directoryURL: base,
                                   minimumLevel: levelOverride ?? .info,
                                   isAppBundle: isApp)
    }

    private static func readAppVersion() -> String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"
    }

    private static func readOSVersion() -> String {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        return "macOS \(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"
    }

    private static func readIsAppBundle() -> Bool {
        Bundle.main.bundleIdentifier == "com.termflow.mac"
    }
}

/// 日志目录统计。
struct DiagnosticLogStatistics: Sendable, Equatable {
    var fileCount: Int
    var totalBytes: Int64
    var directoryURL: URL

    static let empty = DiagnosticLogStatistics(fileCount: 0, totalBytes: 0,
                                               directoryURL: URL(fileURLWithPath: "/"))
}

/// 导出快照中的单个日志文件。
struct DiagnosticLogFileSnapshot: Sendable {
    let fileName: String
    let data: Data
}
