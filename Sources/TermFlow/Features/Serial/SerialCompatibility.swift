import Foundation

// MARK: - USB 转串口芯片识别（v0.34.0）
//
// 设计约束（专项任务书 §3）：
// - 只按 VID/PID 识别，绝不用「设备名/产品名」猜测芯片型号；
// - VID/PID 无法区分 PL2303 的具体版本（HXA/HXD/TA/克隆片），必须如实标注可信度；
// - 识别失败不得影响手动输入串口路径。

/// 芯片厂商（只覆盖脉宽表内厂商，其余统一 unknown）
enum SerialChipVendor: String, Sendable, CaseIterable {
    case prolific
    case ftdi
    case siliconLabs
    case wch
    case unknown

    var displayName: String {
        switch self {
        case .prolific: return "Prolific"
        case .ftdi: return "FTDI"
        case .siliconLabs: return "Silicon Labs"
        case .wch: return "WCH (沁恒)"
        case .unknown: return "未知厂商"
        }
    }
}

/// 识别可信度——决定 UI 能用多肯定的措辞
enum SerialChipConfidence: String, Sendable {
    /// VID/PID 唯一对应一个具体型号
    case confirmed
    /// 只能确认到厂商/系列，具体型号无法从 USB 标识区分
    case family
    /// 无可用标识
    case unknown

    var label: String {
        switch self {
        case .confirmed: return "已确认型号"
        case .family: return "仅确认系列"
        case .unknown: return "无法确定"
        }
    }
}

struct SerialChipIdentity: Equatable, Sendable {
    let vendor: SerialChipVendor
    /// 厂商名（优先 USB 描述符字符串，其次识别表）
    let vendorName: String
    /// 型号/系列名；无法确定时为 nil
    let modelName: String?
    let confidence: SerialChipConfidence
    /// 可信度说明（为什么无法确定 / 需要注意什么）
    let detail: String?

    /// 展示用名称，如 "Prolific PL2303 系列"、"WCH CH340"
    var displayName: String {
        if let modelName { return "\(vendorName) \(modelName)" }
        return vendorName
    }

    /// PL2303 家族（已知存在 macOS 兼容性风险，需实测后才能判定正常）
    var isPL2303Family: Bool {
        vendor == .prolific && (modelName?.contains("PL2303") ?? false)
    }
}

enum SerialChipDatabase {

    /// VID/PID → 芯片身份。传入 USB 描述符字符串仅用于厂商名回退，不参与型号判断。
    static func identify(vid: Int?,
                         pid: Int?,
                         vendorName usbVendorName: String?,
                         productName usbProductName: String?) -> SerialChipIdentity {
        guard let vid, let pid else {
            return SerialChipIdentity(
                vendor: .unknown,
                vendorName: usbVendorName ?? "未知厂商",
                modelName: nil,
                confidence: .unknown,
                detail: usbProductName.map { "仅拿到 USB 描述「\($0)」，缺少 VID/PID，无法确定芯片型号" }
                    ?? "未获取到 USB 标识（可能是主板内置串口或虚拟串口）"
            )
        }

        let vendor = vendor(forVID: vid)
        let entry = table[Key(vid: vid, pid: pid)]
        let vendorLabel = usbVendorName ?? entry?.vendorName ?? vendor.displayName
        guard let entry else {
            return SerialChipIdentity(
                vendor: vendor,
                vendorName: vendorLabel,
                modelName: nil,
                confidence: .unknown,
                detail: String(format: "VID 0x%04X / PID 0x%04X 不在已知识别表中，型号无法确定", vid, pid)
            )
        }
        return SerialChipIdentity(
            vendor: entry.vendor,
            vendorName: vendorLabel,
            modelName: entry.model,
            confidence: entry.confidence,
            detail: entry.detail
        )
    }

    private struct Key: Hashable {
        let vid: Int
        let pid: Int
    }

    private struct Entry {
        let vendor: SerialChipVendor
        let vendorName: String
        let model: String
        let confidence: SerialChipConfidence
        let detail: String?
    }

    private static func vendor(forVID vid: Int) -> SerialChipVendor {
        switch vid {
        case 0x067B: return .prolific
        case 0x0403: return .ftdi
        case 0x10C4: return .siliconLabs
        case 0x1A86: return .wch
        default: return .unknown
        }
    }

    /// 识别表：只收录能确认的 VID/PID 组合，未收录一律 unknown（不猜）。
    private static let table: [Key: Entry] = [
        // Prolific
        Key(vid: 0x067B, pid: 0x2303): Entry(
            vendor: .prolific, vendorName: "Prolific", model: "PL2303 系列",
            confidence: .family,
            detail: "PL2303 的 HXA/HXD/TA 及兼容芯片共用同一 USB 标识，无法据此判断具体版本或是否克隆片"
        ),
        Key(vid: 0x067B, pid: 0x23D3): Entry(
            vendor: .prolific, vendorName: "Prolific", model: "PL2303GC",
            confidence: .confirmed, detail: nil
        ),
        // FTDI
        Key(vid: 0x0403, pid: 0x6001): Entry(
            vendor: .ftdi, vendorName: "FTDI", model: "FT232R",
            confidence: .confirmed, detail: nil
        ),
        Key(vid: 0x0403, pid: 0x6010): Entry(
            vendor: .ftdi, vendorName: "FTDI", model: "FT2232",
            confidence: .confirmed, detail: nil
        ),
        Key(vid: 0x0403, pid: 0x6011): Entry(
            vendor: .ftdi, vendorName: "FTDI", model: "FT4232",
            confidence: .confirmed, detail: nil
        ),
        Key(vid: 0x0403, pid: 0x6014): Entry(
            vendor: .ftdi, vendorName: "FTDI", model: "FT232H",
            confidence: .confirmed, detail: nil
        ),
        Key(vid: 0x0403, pid: 0x6015): Entry(
            vendor: .ftdi, vendorName: "FTDI", model: "FT230X",
            confidence: .confirmed, detail: nil
        ),
        // Silicon Labs
        Key(vid: 0x10C4, pid: 0xEA60): Entry(
            vendor: .siliconLabs, vendorName: "Silicon Labs", model: "CP210x",
            confidence: .family,
            detail: "CP2102/CP2109 等共用该标识，具体型号需看芯片丝印"
        ),
        Key(vid: 0x10C4, pid: 0xEA70): Entry(
            vendor: .siliconLabs, vendorName: "Silicon Labs", model: "CP2105",
            confidence: .confirmed, detail: nil
        ),
        Key(vid: 0x10C4, pid: 0xEA71): Entry(
            vendor: .siliconLabs, vendorName: "Silicon Labs", model: "CP2108",
            confidence: .confirmed, detail: nil
        ),
        // WCH
        Key(vid: 0x1A86, pid: 0x7523): Entry(
            vendor: .wch, vendorName: "WCH (沁恒)", model: "CH340/CH341",
            confidence: .family,
            detail: "CH340 与部分 CH341 共用该标识，具体型号需看芯片丝印"
        ),
        Key(vid: 0x1A86, pid: 0x5523): Entry(
            vendor: .wch, vendorName: "WCH (沁恒)", model: "CH341A",
            confidence: .confirmed, detail: nil
        ),
        Key(vid: 0x1A86, pid: 0x55D3): Entry(
            vendor: .wch, vendorName: "WCH (沁恒)", model: "CH343",
            confidence: .confirmed, detail: nil
        ),
        Key(vid: 0x1A86, pid: 0x55D4): Entry(
            vendor: .wch, vendorName: "WCH (沁恒)", model: "CH9102",
            confidence: .confirmed, detail: nil
        )
    ]
}

// MARK: - 兼容性风险（专项任务书 §4.1）

enum SerialCompatibilityRisk: String, Sendable, Equatable {
    /// 已通过实际收发验证
    case normal
    /// 能够识别，但尚未验证数据通信
    case unverified
    /// 已知型号/历史记录存在兼容性问题（不等于不可用）
    case compatibilityRisk
    /// 已打开，但链路测试失败
    case communicationFailure
    /// USB 设备或串口节点不可用
    case deviceUnavailable

    var label: String {
        switch self {
        case .normal: return "正常"
        case .unverified: return "未验证"
        case .compatibilityRisk: return "兼容性风险"
        case .communicationFailure: return "通信异常"
        case .deviceUnavailable: return "设备异常"
        }
    }
}

struct SerialCompatibilityAssessment: Equatable, Sendable {
    let risk: SerialCompatibilityRisk
    let headline: String
    /// 事实描述：只陈述已观测到的状态，不推断故障
    let detail: String
    let actions: [String]
}

enum SerialCompatibilityAssessor {

    /// 判定顺序：设备不可用 → 链路已验证 → 应答超时 → 已知风险型号 → 未验证。
    /// `rxBytes > 0` 是唯一能证明「收发正常」的证据，绝不因为「已连接」判正常。
    static func assess(chip: SerialChipIdentity,
                       nodeExists: Bool,
                       linkState: SerialLinkState,
                       rxBytes: Int,
                       txBytes: Int) -> SerialCompatibilityAssessment {
        if !nodeExists {
            return SerialCompatibilityAssessment(
                risk: .deviceUnavailable,
                headline: "串口设备节点不存在",
                detail: "保存的设备路径当前不在系统中，USB 设备可能已拔出或驱动未创建节点。",
                actions: ["重新插拔 USB 转串口设备", "确认扩展坞/USB 口供电正常", "在设备列表中重新选择串口路径"]
            )
        }

        if case .error(let message) = linkState {
            return SerialCompatibilityAssessment(
                risk: .deviceUnavailable,
                headline: "串口打开或配置失败",
                detail: message,
                actions: ["确认设备未被其他程序占用", "检查当前用户对设备节点的访问权限", "重新插拔设备后重试"]
            )
        }

        if rxBytes > 0 {
            return SerialCompatibilityAssessment(
                risk: .normal,
                headline: "数据链路已验证",
                detail: "本次连接已接收 \(rxBytes) 字节，串口实际收发正常。",
                actions: []
            )
        }

        if case .suspectedFailure(let reason) = linkState {
            return SerialCompatibilityAssessment(
                risk: .communicationFailure,
                headline: "发送后未收到任何回应",
                detail: reason,
                actions: [
                    "确认目标设备正在上电运行并处于可交互状态",
                    "检查 TX/RX 是否交叉、GND 是否连接",
                    "确认波特率/数据位/停止位/校验与设备一致（当前配置见下方）",
                    "短接适配器 TX/RX 做回环自检，区分适配器与设备问题"
                ]
            )
        }

        if chip.isPL2303Family {
            return SerialCompatibilityAssessment(
                risk: .compatibilityRisk,
                headline: "PL2303 串口设备兼容性提示",
                detail: "当前设备已被 macOS 识别，串口也已成功打开，但尚未检测到有效接收数据。"
                    + "部分 PL2303 老型号（如 HXA）及兼容芯片可能存在 macOS 驱动兼容性问题，"
                    + "表现正是「能打开、能设置参数，但数据不流动」。此状态不代表已确认驱动故障。",
                actions: [
                    "确认 USB 转串口芯片的具体型号（看芯片丝印，USB 标识无法区分版本）",
                    "确认目标设备是否正在主动输出数据，或先发送回车测试应答",
                    "检查 TX/RX/GND 接线与电平类型（TTL / RS-232 不可直连）",
                    "核对波特率与校验参数",
                    "如条件允许，换用 CH340 / CP2102 / FTDI 适配器对比验证"
                ]
            )
        }

        return SerialCompatibilityAssessment(
            risk: .unverified,
            headline: "尚未验证数据通信",
            detail: txBytes > 0
                ? "已发送 \(txBytes) 字节，但尚未收到任何数据。串口设备可能是被动设备，不会主动发送。"
                : "串口已打开并完成参数配置，但本次连接尚未发生收发。串口设备可能不会主动发送数据。",
            actions: [
                "发送回车或设备诊断命令，观察是否有回应",
                "确认目标设备正在输出数据",
                "检查 TX/RX/GND 接线与波特率设置"
            ]
        )
    }
}
