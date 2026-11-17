import Foundation

// MARK: - 串口链路状态与零接收诊断（v0.34.0）
//
// 依据专项任务书 §5：
// - 连接状态拆分为 打开中 / 已打开 / 已配置 / 接收中 / 发送中 / 空闲 / 疑似通信异常 / 错误；
// - RX = 0 不得直接判定故障（被动设备可能永远不主动发数据），只在「明确发送测试后超时无回应」时提示异常；
// - 全程不因 RX 为 0 而断开连接。

enum SerialLinkState: Equatable, Sendable {
    case disconnected
    case opening
    case opened
    case configured
    case receiving
    case transmitting
    case idle
    case suspectedFailure(reason: String)
    case error(String)

    var label: String {
        switch self {
        case .disconnected: return "未连接"
        case .opening: return "正在打开"
        case .opened: return "已打开"
        case .configured: return "已打开并配置"
        case .receiving: return "接收中"
        case .transmitting: return "发送中"
        case .idle: return "空闲"
        case .suspectedFailure: return "疑似通信异常"
        case .error: return "错误"
        }
    }

    var isConnected: Bool {
        switch self {
        case .configured, .receiving, .transmitting, .idle, .suspectedFailure:
            return true
        default:
            return false
        }
    }

    var isFailure: Bool {
        switch self {
        case .suspectedFailure, .error: return true
        default: return false
        }
    }
}

/// 串口线路参数（诊断报告与 UI 共用，避免直接依赖 SessionConfig）
struct SerialLineConfiguration: Equatable, Sendable {
    var baudRate: Int
    var dataBits: Int
    var stopBits: Int
    var parity: String
    var flowControl: String

    var parityLabel: String {
        ["none": "无校验", "even": "偶校验", "odd": "奇校验"][parity] ?? parity
    }

    var flowControlLabel: String {
        ["none": "无流控", "hardware": "RTS/CTS", "software": "XON/XOFF"][flowControl] ?? flowControl
    }

    var summary: String {
        "\(baudRate) bps · \(dataBits) 数据位 · \(stopBits) 停止位 · \(parityLabel) · \(flowControlLabel)"
    }
}

/// 链路解析输入（纯值类型；便于对状态机做无硬件测试）
struct SerialLinkInput: Equatable, Sendable {
    enum SessionPhase: Equatable, Sendable {
        case idle
        case connecting
        case opened        // open() 成功、参数尚未应用
        case connected     // 参数已应用
        case failed(String)
        case closed
    }

    var phase: SessionPhase = .idle
    var openedAt: Date?
    var configuredAt: Date?
    var lastReceiveAt: Date?
    var lastTransmitAt: Date?
    var receivedBytes: Int = 0
    var transmittedBytes: Int = 0
    /// 明确的「发送测试」后开始等待回应；收到任意字节即清除
    var awaitingResponseSince: Date?
    var observationSeconds: TimeInterval = SerialDiagnosticsSettings.standard.observationSeconds
    var responseTimeoutSeconds: TimeInterval = SerialDiagnosticsSettings.standard.responseTimeoutSeconds
}

enum SerialLinkDiagnostics {

    /// 最近收发被视为「活动」的时间窗（状态栏无需频繁跳变）
    static let activityWindow: TimeInterval = 1.5

    static func resolve(_ input: SerialLinkInput, now: Date = Date()) -> SerialLinkState {
        switch input.phase {
        case .idle, .closed:
            return .disconnected
        case .failed(let message):
            return .error(message)
        case .connecting:
            return input.openedAt == nil ? .opening : .opened
        case .opened:
            return .opened
        case .connected:
            break
        }

        if let since = input.awaitingResponseSince,
           input.lastReceiveAt.map({ $0 < since }) ?? true,
           now.timeIntervalSince(since) >= input.responseTimeoutSeconds {
            let seconds = Int(input.responseTimeoutSeconds.rounded())
            return .suspectedFailure(reason: "发送测试后 \(seconds) 秒内未收到任何字节，目标设备可能未在输出、接线或参数不匹配。")
        }
        if let rx = input.lastReceiveAt, now.timeIntervalSince(rx) <= activityWindow {
            return .receiving
        }
        if let tx = input.lastTransmitAt, now.timeIntervalSince(tx) <= activityWindow {
            return .transmitting
        }
        if input.receivedBytes == 0 && input.transmittedBytes == 0 {
            return .configured
        }
        return .idle
    }

    /// 连接后持续无任何收发的时长（用于「观察窗口」提示；未连上为 nil）
    static func noActivityElapsed(_ input: SerialLinkInput, now: Date = Date()) -> TimeInterval? {
        guard input.phase == .connected,
              input.receivedBytes == 0,
              input.transmittedBytes == 0,
              let configuredAt = input.configuredAt else { return nil }
        return max(0, now.timeIntervalSince(configuredAt))
    }

    /// 是否到了「已连接但一直没有任何收发」的提示时机
    static func shouldWarnNoActivity(_ input: SerialLinkInput,
                                     settings: SerialDiagnosticsSettings,
                                     now: Date = Date()) -> Bool {
        guard settings.enabled else { return false }
        guard let elapsed = noActivityElapsed(input, now: now) else { return false }
        return elapsed >= settings.observationSeconds
    }

    /// 连接时长（从参数配置完成开始计）
    static func connectionDuration(_ input: SerialLinkInput, now: Date = Date()) -> TimeInterval? {
        guard let configuredAt = input.configuredAt else { return nil }
        return max(0, now.timeIntervalSince(configuredAt))
    }
}

// MARK: - 诊断设置（可调整；默认观察 15 秒、应答超时 5 秒）

struct SerialDiagnosticsSettings: Equatable, Sendable {
    var enabled: Bool
    var observationSeconds: TimeInterval
    var responseTimeoutSeconds: TimeInterval

    static let standard = SerialDiagnosticsSettings(enabled: true,
                                                    observationSeconds: 15,
                                                    responseTimeoutSeconds: 5)

    static let observationChoices: [TimeInterval] = [5, 15, 30, 60]
    static let responseTimeoutChoices: [TimeInterval] = [3, 5, 10, 20]

    private enum Keys {
        static let enabled = "termflow.serial.diagnostics.enabled"
        static let observation = "termflow.serial.diagnostics.observationSeconds"
        static let responseTimeout = "termflow.serial.diagnostics.responseTimeoutSeconds"
    }

    static func load(from defaults: UserDefaults = .standard) -> SerialDiagnosticsSettings {
        let standard = SerialDiagnosticsSettings.standard
        let observation = defaults.object(forKey: Keys.observation) as? Double ?? standard.observationSeconds
        let timeout = defaults.object(forKey: Keys.responseTimeout) as? Double ?? standard.responseTimeoutSeconds
        let enabled = defaults.object(forKey: Keys.enabled) as? Bool ?? standard.enabled
        return SerialDiagnosticsSettings(
            enabled: enabled,
            observationSeconds: Self.observationChoices.contains(observation) ? observation : standard.observationSeconds,
            responseTimeoutSeconds: Self.responseTimeoutChoices.contains(timeout) ? timeout : standard.responseTimeoutSeconds
        )
    }

    func save(to defaults: UserDefaults = .standard) {
        defaults.set(enabled, forKey: Keys.enabled)
        defaults.set(observationSeconds, forKey: Keys.observation)
        defaults.set(responseTimeoutSeconds, forKey: Keys.responseTimeout)
    }
}

// MARK: - 诊断报告（§7）

enum SerialDiagnosticReport {

    /// 结构化纯文本报告：不含串口数据内容、不含认证信息，序列号脱敏。
    static func render(device: SerialDeviceSnapshot?,
                       link: SerialLinkState,
                       input: SerialLinkInput,
                       configuration: SerialLineConfiguration,
                       assessment: SerialCompatibilityAssessment,
                       settings: SerialDiagnosticsSettings,
                       now: Date = Date(),
                       appVersion: String? = nil,
                       osVersion: String? = nil) -> String {
        let chip = device?.chip
            ?? SerialChipDatabase.identify(vid: nil, pid: nil, vendorName: nil, productName: nil)
        let version = appVersion ?? (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "开发构建"
        let os = osVersion ?? ProcessInfo.processInfo.operatingSystemVersionString
        let devicePath = (device?.path).flatMap { $0.isEmpty ? nil : $0 }

        func value(_ text: String?) -> String { text ?? "未知" }
        func hex(_ number: Int?) -> String {
            guard let number else { return "未知" }
            return String(format: "0x%04X", number)
        }
        func time(_ date: Date?) -> String {
            guard let date else { return "无" }
            return formatter.string(from: date)
        }

        var lines: [String] = []
        lines.append("TermFlow Serial Diagnostic Report")
        lines.append("")
        lines.append("System:")
        lines.append("- macOS Version: \(os)")
        lines.append("- TermFlow Version: \(version)")
        lines.append("")
        lines.append("USB Device:")
        lines.append("- Manufacturer: \(value(device?.vendorName))")
        lines.append("- Product: \(value(device?.productName))")
        lines.append("- Chip: \(chip.displayName)（\(chip.confidence.label)）")
        lines.append("- VID: \(hex(device?.usbVID))")
        lines.append("- PID: \(hex(device?.usbPID))")
        lines.append("- Serial Number: \(value(device?.maskedSerialNumber))")
        lines.append("- USB Interface: \(device?.interfaceNumber.map { "\($0)" } ?? "未知")")
        lines.append("")
        lines.append("Serial:")
        lines.append("- Device Path: \(value(devicePath))")
        lines.append("- Driver: \(value(device?.driverDisplayName))")
        lines.append("- Open Status: \(link.label)")
        lines.append("- Baud Rate: \(configuration.baudRate)")
        lines.append("- Data Bits: \(configuration.dataBits)")
        lines.append("- Stop Bits: \(configuration.stopBits)")
        lines.append("- Parity: \(configuration.parityLabel)")
        lines.append("- Flow Control: \(configuration.flowControlLabel)")
        lines.append("")
        lines.append("Communication:")
        lines.append("- TX Bytes: \(input.transmittedBytes)")
        lines.append("- RX Bytes: \(input.receivedBytes)")
        lines.append("- Last TX: \(time(input.lastTransmitAt))")
        lines.append("- Last RX: \(time(input.lastReceiveAt))")
        lines.append("- Connection Duration: \(durationText(SerialLinkDiagnostics.connectionDuration(input, now: now)))")
        lines.append("- Zero-Receive Observation: \(settings.enabled ? "\(Int(settings.observationSeconds))s" : "已关闭")")
        lines.append("- Response Timeout: \(Int(settings.responseTimeoutSeconds))s")
        lines.append("")
        lines.append("Diagnosis:")
        lines.append("- Compatibility Risk: \(assessment.risk.label)")
        lines.append("- Diagnostic Result: \(assessment.headline)")
        if let detail = device?.failureReason, !detail.isEmpty {
            lines.append("- Metadata Note: \(detail)")
        }
        lines.append("- Suggested Actions:")
        if assessment.actions.isEmpty {
            lines.append("  1. 无（数据链路已验证）")
        } else {
            for (index, action) in assessment.actions.enumerated() {
                lines.append("  \(index + 1). \(action)")
            }
        }
        lines.append("")
        lines.append("Note: 报告不包含串口收发内容、密码或认证信息；序列号已脱敏。")
        return lines.joined(separator: "\n")
    }

    private static func durationText(_ interval: TimeInterval?) -> String {
        guard let interval else { return "无" }
        let seconds = Int(interval.rounded())
        if seconds < 60 { return "\(seconds)s" }
        let minutes = seconds / 60
        if minutes < 60 { return "\(minutes)m \(seconds % 60)s" }
        return "\(minutes / 60)h \(minutes % 60)m"
    }

    private static let formatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter
    }()
}
