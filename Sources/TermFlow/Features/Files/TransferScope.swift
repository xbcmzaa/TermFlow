import Foundation

// MARK: - 传输作用域与归属（P8-G）
//
// 背景：`TransferManager.jobs` 是全局唯一任务源，但"当前双击工作区打开时该看到什么"
// 与"全局有哪些活动任务"是两件事。本文件只定义**判据**（纯值类型、可单测），
// 不持有任何状态，也不复制一份任务。
//
// 三条硬规则：
//  1. 归属来自任务**创建时**记录的工作区标识，绝不按当前路径/文件名推测；
//  2. 成功与已取消不进"当前工作区"，只在历史里；
//  3. 失败任务已经结束传输但仍需用户处理，因此同时属于"活动（待处理）"与"历史"。

// MARK: - 协议

/// 传输所用协议。用于传输中心的协议筛选与任务行标签。
enum TransferProtocol: String, CaseIterable, Identifiable, Sendable, Hashable {
    case sftp
    case rdp
    case vnc
    /// 纯本机复制（两栏均为本地）
    case local
    /// 旧记录未记录协议（v23 之前的任务）
    case unknown

    var id: String { rawValue }

    var label: String {
        switch self {
        case .sftp: return "SFTP"
        case .rdp: return "RDP"
        case .vnc: return "VNC"
        case .local: return "本机"
        case .unknown: return "未知"
        }
    }

    /// 是否有远程端点（本机复制不需要连接身份）
    var isRemote: Bool {
        switch self {
        case .sftp, .rdp, .vnc: return true
        case .local, .unknown: return false
        }
    }
}

// MARK: - 归属

/// 任务发起时的工作区归属。入队时快照，之后不随窗口状态变化。
struct TransferOrigin: Sendable, Equatable {
    /// 文件工作区实例标识（双栏窗口）。跨启动不保证复用。
    var workspaceID: String?
    /// 工作区展示名（窗口标题快照，便于历史里认出来源）
    var workspaceLabel: String
    /// 发起栏位："left" / "right"；非双栏发起的任务为 nil
    var pane: String?
    /// 协议
    var protocolKind: TransferProtocol

    static let unattributed = TransferOrigin(workspaceID: nil,
                                            workspaceLabel: "",
                                            pane: nil,
                                            protocolKind: .unknown)

    /// 双栏内发起（本地栏 / 远程栏都走这里）
    static func workspace(_ id: String,
                          label: String = "",
                          pane: String?,
                          protocolKind: TransferProtocol) -> TransferOrigin {
        TransferOrigin(workspaceID: id,
                       workspaceLabel: label,
                       pane: pane,
                       protocolKind: protocolKind)
    }

    /// 非双栏发起（例如 RDP 剪贴板、SFTP 单栏浏览器）
    static func connection(_ protocolKind: TransferProtocol) -> TransferOrigin {
        TransferOrigin(workspaceID: nil, workspaceLabel: "", pane: nil,
                       protocolKind: protocolKind)
    }
}

// MARK: - 作用域

/// 传输中心的三个入口。三者消费**同一份** `TransferManager.jobs`，只是判据不同。
enum TransferScope: String, CaseIterable, Identifiable, Sendable {
    case workspace = "当前工作区"
    case active = "全部活动"
    case history = "历史记录"

    var id: String { rawValue }

    var emptyHint: String {
        switch self {
        case .workspace: return "当前工作区没有进行中的传输"
        case .active: return "没有正在进行的传输任务"
        case .history: return "还没有已结束的传输记录"
        }
    }
}

extension TransferJob {
    /// 状态展示文案：分阶段任务在运行中优先展示**真实阶段**。
    /// 阶段没有可用百分比时不显示进度条数字（UI 侧按 `totalBytes == nil` 判定）。
    var displayStateLabel: String {
        if let stage, state == .running { return stage.label }
        return state.label
    }


    /// 已结束（成功 / 失败 / 已取消）。失败虽已结束但仍在活动视图里待处理。
    var isFinished: Bool { isTerminal }

    /// 需要出现在「活动」里的任务：未结束，或已失败但用户还没处理
    var isActiveOrPending: Bool { !isTerminal || state.isFailed }

    /// 是否属于某个工作区（用于「当前工作区」作用域）。
    /// 只认创建时记录的标识：`workspaceID == nil` 的旧任务永不归入任何当前工作区。
    func belongsTo(workspaceID: String?) -> Bool {
        guard let workspaceID, let own = self.workspaceID else { return false }
        return own == workspaceID
    }

    /// 作用域判据
    func matches(scope: TransferScope, workspaceID: String?) -> Bool {
        switch scope {
        case .workspace:
            return isActiveOrPending && belongsTo(workspaceID: workspaceID)
        case .active:
            return isActiveOrPending
        case .history:
            // 历史只放已结束的：成功、失败、取消
            return isTerminal
        }
    }
}

// MARK: - 历史查询

/// 历史记录的筛选条件（纯值，可单测）。
/// 时间窗以任务创建时间为准；文件名搜索覆盖来源名与目标路径的最后一段。
struct TransferHistoryQuery: Equatable, Sendable {

    enum Window: String, CaseIterable, Identifiable, Sendable {
        case all = "全部时间"
        case today = "今天"
        case week = "近 7 天"
        case month = "近 30 天"

        var id: String { rawValue }

        /// 起始时刻；`.all` 返回 nil
        func lowerBound(now: Date, calendar: Calendar = .current) -> Date? {
            switch self {
            case .all: return nil
            case .today: return calendar.startOfDay(for: now)
            case .week: return calendar.date(byAdding: .day, value: -7, to: now)
            case .month: return calendar.date(byAdding: .day, value: -30, to: now)
            }
        }
    }

    var window: Window = .all
    /// nil = 全部协议
    var protocolKind: TransferProtocol?
    /// nil = 全部连接（按任务的源/目标连接标识匹配）
    var connectionID: UUID?
    /// nil = 全部方向
    var kind: TransferJob.Kind?
    var searchText: String = ""

    var isEmpty: Bool {
        window == .all && protocolKind == nil && connectionID == nil
            && kind == nil && searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func matches(_ job: TransferJob,
                 now: Date = Date(),
                 calendar: Calendar = .current) -> Bool {
        if let lower = window.lowerBound(now: now, calendar: calendar), job.createdAt < lower {
            return false
        }
        if let protocolKind, job.protocolKind != protocolKind { return false }
        if let kind, job.kind != kind { return false }
        if let connectionID {
            // 跨主机任务的源/目标都算；本机复制没有连接身份
            let ids = [job.sourceConnectionID, job.targetConnectionID].compactMap { $0 }
            guard ids.contains(connectionID) else { return false }
        }
        let keyword = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !keyword.isEmpty {
            let haystack = [job.displayName,
                            job.sourcePath ?? "",
                            job.targetPath ?? "",
                            job.sourceLabel,
                            job.targetLabel]
                .joined(separator: "\n")
            guard haystack.localizedCaseInsensitiveContains(keyword) else { return false }
        }
        return true
    }

    /// 结果按创建时间倒序（稳定：同时间用 id 兜底）
    func filter(_ jobs: [TransferJob], now: Date = Date()) -> [TransferJob] {
        jobs.filter { matches($0, now: now) }
            .sorted { a, b in
                if a.createdAt != b.createdAt { return a.createdAt > b.createdAt }
                return a.id.uuidString < b.id.uuidString
            }
    }
}

extension TransferJob {
    /// 写入归属快照。只在任务创建时调用一次——之后窗口状态怎么变都不再改写。
    mutating func applyOrigin(_ origin: TransferOrigin, fallback: TransferProtocol) {
        workspaceID = origin.workspaceID
        originPane = origin.pane
        workspaceLabel = origin.workspaceLabel
        protocolKind = origin.protocolKind == .unknown ? fallback : origin.protocolKind
    }

    /// 任务在列表里的显示名：优先来源名，其次目标名（不以路径推测归属）
    var displayName: String {
        if !sourceName.isEmpty { return sourceName }
        let last = (targetPath as NSString?)?.lastPathComponent ?? ""
        return last.isEmpty ? "未命名" : last
    }
}
