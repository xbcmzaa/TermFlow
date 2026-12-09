import Foundation

/// RDP 会话共享类型（原 RDPNativeEngine 内部类型的迁移落点）。
///
/// 这些类型只描述会话/连接界面的状态，不依赖任何具体协议引擎；
/// `RDPEngine` 以类型别名转发，UI 侧沿用同名成员即可。
enum RDPSessionTypes {
    enum Phase: Equatable {
        /// 已创建、尚未发起连接（等待宿主视图首次有效布局）
        case preparing
        case connecting
        case connected
        case disconnected
        case failed(String)
    }

    /// 连接阶段：**只由真实事件推进**，不按时间伪造进度。
    ///
    /// - preparing：会话创建（Swift 侧，尚无协议事件）
    /// - securing：TCP/TLS/NLA 协商进行中
    /// - desktop：安全协商完成、显示/剪贴板等通道已建立
    /// - syncing：远程桌面已创建、尺寸确定，等待首帧
    /// - ready：首帧已进入暂存帧
    enum Stage: Int, Equatable, CaseIterable {
        case preparing = 0
        case securing = 1
        case desktop = 2
        case syncing = 3
        case ready = 4

        var title: String {
            switch self {
            case .preparing: return "准备连接"
            case .securing: return "建立安全连接"
            case .desktop: return "初始化远程桌面"
            case .syncing: return "同步分辨率与画面"
            case .ready: return "连接成功"
            }
        }

        /// 该阶段内的真实工作内容（子步骤不单独打勾——避免伪造完成状态）
        var detail: String {
            switch self {
            case .preparing: return "等待工作区完成布局，按实际尺寸创建远程桌面"
            case .securing: return "TCP 连接 · TLS 握手 · NLA 身份验证"
            case .desktop: return "安全协商完成，正在协商显示与剪贴板通道"
            case .syncing: return "远程桌面已创建，正在同步分辨率并等待首帧"
            case .ready: return "远程画面已呈现"
            }
        }
    }

    /// 连接日志行（连接界面右侧面板；只记录真实事件，不含密码等敏感信息）
    struct ConnectLogLine: Identifiable, Equatable {
        enum Level: Equatable { case info, success, failure }
        let id: Int
        let level: Level
        let text: String
        let date: Date
    }

    /// 音频输出状态：只映射真实通道事件，不推断播放进度。
    enum AudioState: Int, Equatable {
        case disabled = 0
        case waiting = 1
        case connected = 2
        case unavailable = 3

        var title: String {
            switch self {
            case .disabled: return "音频已关闭"
            case .waiting: return "音频等待通道"
            case .connected: return "音频通道已连接"
            case .unavailable: return "音频不可用"
            }
        }
    }

    /// 本地驱动器映射状态：RDPDR 设备/通道真实事件。
    enum DriveState: Int, Equatable {
        case none = 0
        case pending = 1
        case mapped = 2
        case failed = 3
        case disconnected = 4

        var title: String {
            switch self {
            case .none: return "未映射驱动器"
            case .pending: return "驱动器等待连接"
            case .mapped: return "驱动器已映射"
            case .failed: return "驱动器映射失败"
            case .disconnected: return "驱动器已卸载"
            }
        }
    }

    enum DisplayMode: Equatable { case single, multi }

    enum DisplayChannelState: Int32, Equatable {
        case unavailable = 0
        case pending = 1
        case ready = 2
        case sent = 3
        case accepted = 4
        case failed = 5
    }

    enum DisplayFailureReason: Int32, Equatable {
        case none = 0
        case channel = 1
        case tooMany = 2
        case sendFailed = 3
        case invalid = 4
    }

    /// 遥测快照（按会话隔离；断开/关闭后置 nil，不残留上一会话的数字）。
    struct Telemetry: Equatable {
        /// 内核 TCP 平滑 RTT（毫秒）。nil = 测不到（N/A）。
        /// 口径是 TCP RTT，**不是**鼠标到画面的端到端延迟。
        var rttMs: Int?
        var rxBytes: UInt64?
        var txBytes: UInt64?
        var rxBps: Double?
        var txBps: Double?
        var encryption: String?
        // ---- 解码 / 渲染 ----
        /// 解码完成帧率；采样区间内解码增量 / 时长。
        var decodeFPS: Double
        /// GPU 完成呈现的帧率。
        var presentFPS: Double
        /// 协议到达帧率：未暴露 PDU 到达回调 → nil（N/A，不估算）。
        var receivedFrames: UInt64?
        /// 解码耗时：无计时点 → nil（N/A）。
        var decodeTimeMs: Double?
        var stagingMs: Double?
        /// 取帧 → commit 的主线程耗时（含合并等待）。
        var renderQueueMs: Double?
        /// GPU 完成耗时。
        var gpuMs: Double?
        var decodedFrames: UInt64
        var stagedFrames: UInt64
        var notifications: UInt64
        /// 合并进未消费通知的帧数（不是丢弃）
        var coalescedFrames: UInt64
        var takenFrames: UInt64
        var submittedFrames: UInt64
        var presentedFrames: UInt64
        /// 因 GPU 在途已满而跳过提交的帧数（最终由 needsRedraw 补绘）
        var droppedInFlight: UInt64
        /// 因视图隐藏/最小化/关闭而跳过呈现的帧数
        var droppedHidden: UInt64
        var coalescedDraws: UInt64
        /// 显示会话
        var desktopWidth: Int
        var desktopHeight: Int
        var updatedAt: Date
    }

    /// 工具栏「特殊键」组合（真实 scancode 序列，按下顺序发送、逆序释放）。
    enum Shortcut: String, CaseIterable, Identifiable {
        case ctrlAltDel
        case win
        case winR
        case winE
        case winD
        case winL
        case altTab
        case altF4
        case ctrlShiftEsc
        case printScreen

        var id: String { rawValue }

        var title: String {
            switch self {
            case .ctrlAltDel: return "Ctrl + Alt + Del"
            case .win: return "Win"
            case .winR: return "Win + R"
            case .winE: return "Win + E"
            case .winD: return "Win + D"
            case .winL: return "Win + L"
            case .altTab: return "Alt + Tab"
            case .altF4: return "Alt + F4"
            case .ctrlShiftEsc: return "Ctrl + Shift + Esc"
            case .printScreen: return "PrintScreen"
            }
        }

        /// 工具栏「发送按键」右侧用途说明
        var subtitle: String {
            switch self {
            case .ctrlAltDel: return "Security"
            case .win: return "Start"
            case .winR: return "Run"
            case .winE: return "Explorer"
            case .winD: return "Desktop"
            case .winL: return "Lock"
            case .altTab: return "Switch"
            case .altF4: return "Close"
            case .ctrlShiftEsc: return "Task Mgr"
            case .printScreen: return ""
            }
        }

        var scancodes: [RDPKeymap.Scancode] {
            let ctrl = RDPKeymap.Scancode(0x1D)
            let shift = RDPKeymap.Scancode(0x2A)
            let alt = RDPKeymap.Scancode(0x38)
            let win = RDPKeymap.Scancode(0x5B, true)
            switch self {
            case .ctrlAltDel:
                return [ctrl, alt, RDPKeymap.Scancode(0x53, true)]
            case .win:
                return [win]
            case .winR:
                return [win, RDPKeymap.Scancode(0x13)]
            case .winE:
                return [win, RDPKeymap.Scancode(0x12)]
            case .winD:
                return [win, RDPKeymap.Scancode(0x20)]
            case .winL:
                return [win, RDPKeymap.Scancode(0x26)]
            case .altTab:
                return [alt, RDPKeymap.Scancode(0x0F)]
            case .altF4:
                return [alt, RDPKeymap.Scancode(0x3E)]
            case .ctrlShiftEsc:
                return [ctrl, shift, RDPKeymap.Scancode(0x01)]
            case .printScreen:
                return [RDPKeymap.Scancode(0x37, true)]
            }
        }
    }
}

/// 失效矩形（Swift 侧帧通道使用；与协议层的矩形结构字段一致）。
struct TFRDPRect {
    var x: Int32
    var y: Int32
    var w: Int32
    var h: Int32
}

/// RDP 连接结果分类（认证卡错误展示数据源，供原生会话失败路径复用）。
enum RDPConnectionOutcome: Equatable, Sendable {
    /// 正常退出（用户断开等）
    case exitedCleanly
    /// 凭据被拒（用户名/密码/域错误——NLA/CredSSP 明确拒绝）
    case credentialsRejected
    /// TLS / 安全协商失败（证书问题的主要落点）
    case securityNegotiationFailed
    /// 连接失败（网络中断/超时/未分类失败——如实不归因密码）
    case connectFailed
    /// 被我方主动终止（用户取消/复用清理）
    case cancelled
}
