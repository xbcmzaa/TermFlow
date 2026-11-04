import Foundation

// MARK: - TermFlow Mock 数据模型（V2.0 UI Phase 1）
// 第一轮仅驱动 UI 视觉与交互演示；Phase 2/3 将由真实 Session 层替换数据源，
// 字段命名与真实层（MonitorSession.Metrics / SessionConfig / TransferJob）对齐以降低迁移成本

// MARK: 服务器

enum MockServerStatus: String {
    case connected
    case connecting
    case failed
    case idle

    var label: String {
        switch self {
        case .connected: return "已连接"
        case .connecting: return "连接中"
        case .failed: return "连接失败"
        case .idle: return "未连接"
        }
    }
}

struct MockServer: Identifiable, Equatable {
    let id = UUID()
    var name: String
    var host: String
    var username: String
    var status: MockServerStatus
    // 概览卡片（5.3：无法获取显示未知，不允许模拟数据代替——Mock 演示阶段填充合理演示值）
    var osName: String
    var hostname: String
    var kernel: String
    var arch: String
    var bootTime: String
    var uptimeText: String

    var endpoint: String { host }
    var displayTitle: String { "\(username)@\(host)" }

    static func == (lhs: MockServer, rhs: MockServer) -> Bool { lhs.id == rhs.id }
}

// MARK: 终端会话

struct MockTerminalSession: Identifiable, Equatable {
    let id: UUID
    var title: String
    var serverID: UUID
    /// 模拟当前工作目录（演示 OSC 7 智能目录跟随）
    var cwd: String
    var lines: [MockLine]
    /// 待用户确认的已填入命令（快捷栏默认填入不回车，7.5/4.8）
    var pendingCommand: String?

    static func == (lhs: MockTerminalSession, rhs: MockTerminalSession) -> Bool { lhs.id == rhs.id }
}

enum MockLineKind {
    case plain          // 普通输出
    case prompt         // shell 提示符
    case command        // 用户命令
    case error          // 错误行
    case url            // URL（4.7：可点击染蓝）
    case path            // 文件路径（4.7）
    case comment         // 注释/弱化
    case success         // 成功结果
}

struct MockLine: Identifiable, Equatable {
    let id = UUID()
    let text: String
    let kind: MockLineKind
}

// MARK: 文件树

enum MockFileKind {
    case folder
    case file
    case script
    case config
    case log
    case archive
    case image
    case code

    var icon: String {
        switch self {
        case .folder: return "folder.fill"
        case .file: return "doc"
        case .script: return "terminal.fill"
        case .config: return "gearshape"
        case .log: return "doc.text"
        case .archive: return "doc.zipper"
        case .image: return "photo"
        case .code: return "chevron.left.forwardslash.chevron.right"
        }
    }

    var color: String { // 命名对应 TermFlowPalette 属性，视图层映射
        switch self {
        case .folder: return "accent"
        case .script: return "statusOK"
        case .config: return "chartYellow"
        case .log: return "textSecondary"
        case .archive: return "chartPurple"
        case .image: return "statusInfo"
        case .code: return "chartBlue"
        case .file: return "textSecondary"
        }
    }
}

struct MockFileNode: Identifiable, Equatable {
    let id = UUID()
    var name: String
    var isDirectory: Bool
    var kind: MockFileKind
    var isHidden: Bool
    var sizeText: String
    var children: [MockFileNode]?

    static func == (lhs: MockFileNode, rhs: MockFileNode) -> Bool { lhs.id == rhs.id }
}

// MARK: 监控指标

/// 60 点滑动窗口内的一帧（V2.0 §5.12：默认不持久化）
struct MockMetricFrame: Equatable {
    var cpuPercent: Double
    var cpuUser: Double
    var cpuSystem: Double
    var cpuIOWait: Double
    var cpuIdle: Double
    var cpuCores: [Double]
    var load1: Double
    var load5: Double
    var load15: Double
    var memTotalGB: Double
    var memUsedGB: Double
    var memAvailableGB: Double
    var memCachedGB: Double
    var memBuffersGB: Double
    var swapTotalGB: Double
    var swapUsedGB: Double
    var netRxKB: Double      // KB/s
    var netTxKB: Double
    var netRxPackets: Int
    var netTxPackets: Int
    var diskReadMB: Double  // MB/s
    var diskWriteMB: Double
    var diskIOPS: Int
    var diskDevice: String
    var netInterface: String
}

struct MockProcess: Identifiable, Equatable {
    var id: Int { pid }
    let pid: Int
    let user: String
    let name: String
    var cpu: Double
    var mem: Double
    let started: String
    let command: String
}

struct MockDiskPartition: Identifiable, Equatable {
    var id: String { mount }
    let filesystem: String
    let mount: String
    let totalGB: Double
    let usedGB: Double
    var percent: Double
}

// MARK: 传输队列

enum MockTransferState: Equatable {
    case running
    case paused
    case queued
    case done

    var label: String {
        switch self {
        case .running: return "传输中"
        case .paused: return "已暂停"
        case .queued: return "排队中"
        case .done: return "已完成"
        }
    }
}

struct MockTransfer: Identifiable, Equatable {
    let id = UUID()
    let filename: String
    let direction: Bool   // true = 上传（本地→远程），false = 下载
    var state: MockTransferState
    var progress: Double  // 0-1
    var speedText: String
}

// MARK: 片段

struct MockSnippet: Identifiable, Equatable {
    let id = UUID()
    let name: String
    let command: String
    let category: String
    /// 快捷栏显示（4.8：点击默认填入不执行）
    let showInQuickBar: Bool
    /// 用户明确设置自动执行的片段（演示差异化行为）
    let autoRun: Bool
}
