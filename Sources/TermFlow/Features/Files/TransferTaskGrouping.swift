import Foundation

// MARK: - 传输任务分组（P8-D3）
//
// 与筛选、排序正交的纯函数分组层：调用方传入已排序的任务数组，
// 输出保持原顺序的分组（不重排、不丢任务、无空组）。
//
// 主机分组使用**稳定连接标识**（sourceConnectionID / targetConnectionID，即 SessionConfig.id）：
//  - 同一服务器配置的多次连接归入同组（连接标识稳定）；
//  - 本机端点（无连接标识、标签为路径）统一归入「本机」；
//  - 标签为空时如实归入「未知」，不猜主机名。

/// 分组方式（传输中心工具栏菜单）
enum TransferGroupMode: String, CaseIterable, Identifiable, Sendable {
    case none = "不分组"
    case time = "按时间"
    case source = "按来源"
    case target = "按目标"
    case kind = "按类型"

    var id: String { rawValue }
}

/// 一个端点（来源或目标）的分组身份：稳定键 + 展示标题
struct TransferEndpointIdentity: Equatable, Sendable {
    /// 稳定分组键：连接标识优先；本机为 "local"；完全未知为 "unknown"
    let key: String
    /// 展示标题（user@host / 本机 / 未知来源 / 未知目标）
    let title: String

    static let local = TransferEndpointIdentity(key: "local", title: "本机")

    /// 从标签（`user@host:path` 或本地路径）提取主机展示名
    static func hostTitle(from label: String, fallback: String) -> String {
        guard !label.isEmpty else { return fallback }
        guard let at = label.firstIndex(of: "@") else { return TransferEndpointIdentity.local.title }
        let afterAt = label[label.index(after: at)...]
        if let colon = afterAt.firstIndex(of: ":") {
            let host = String(afterAt[..<colon])
            let user = String(label[..<at])
            return user.isEmpty ? host : "\(user)@\(host)"
        }
        return String(afterAt)
    }

    /// 来源端点身份
    static func source(of job: TransferJob) -> TransferEndpointIdentity {
        identity(connectionID: job.sourceConnectionID,
                 label: job.sourceLabel.isEmpty ? (job.sourcePath ?? "") : job.sourceLabel,
                 unknownTitle: "未知来源")
    }

    /// 目标端点身份
    static func target(of job: TransferJob) -> TransferEndpointIdentity {
        identity(connectionID: job.targetConnectionID,
                 label: job.targetLabel.isEmpty ? (job.targetPath ?? job.destination) : job.targetLabel,
                 unknownTitle: "未知目标")
    }

    private static func identity(connectionID: UUID?, label: String, unknownTitle: String) -> TransferEndpointIdentity {
        if let connectionID {
            // 有稳定连接标识：标签含 @ 才解析主机名，否则如实显示「远端主机」
            // （标签可能是无 @ 的路径，不能因此误判为本机）
            let title = label.contains("@")
                ? hostTitle(from: label, fallback: "")
                : "远端主机"
            return TransferEndpointIdentity(key: "conn-\(connectionID.uuidString)", title: title)
        }
        // 无连接标识：标签是本地路径（无 @）→ 本机；完全为空 → 未知
        guard !label.isEmpty else {
            return TransferEndpointIdentity(key: "unknown", title: unknownTitle)
        }
        guard label.contains("@") else { return .local }
        return TransferEndpointIdentity(key: "host-\(hostTitle(from: label, fallback: ""))",
                                        title: hostTitle(from: label, fallback: ""))
    }
}

enum TransferTaskGrouping {

    struct Group: Identifiable, Equatable {
        let id: String
        let title: String
        let jobs: [TransferJob]

        static func == (lhs: Group, rhs: Group) -> Bool {
            lhs.id == rhs.id && lhs.jobs.map(\.id) == rhs.jobs.map(\.id)
        }
    }

    /// 按模式分组；输入顺序保持（调用方决定新→旧或旧→新），输出无空组。
    static func groups(_ jobs: [TransferJob], mode: TransferGroupMode) -> [Group] {
        switch mode {
        case .none:
            return jobs.isEmpty ? [] : [Group(id: "all", title: "全部", jobs: jobs)]
        case .time:
            return TransferDateGrouping.groups(jobs).map {
                Group(id: "time-\($0.id)", title: $0.title, jobs: $0.jobs)
            }
        case .source:
            return bucket(jobs) { TransferEndpointIdentity.source(of: $0) }
        case .target:
            return bucket(jobs) { TransferEndpointIdentity.target(of: $0) }
        case .kind:
            var buckets: [TransferJob.Kind: [TransferJob]] = [:]
            for job in jobs { buckets[job.kind, default: []].append(job) }
            // 固定类型顺序：上传 → 下载 → 主机间中继 → 本机复制；空类型不输出
            let order: [(kind: TransferJob.Kind, title: String)] = [
                (.upload, "上传"), (.download, "下载"),
                (.remoteToRemote, "主机间中继"), (.localCopy, "本机复制"),
            ]
            return order.compactMap { (item: (kind: TransferJob.Kind, title: String)) -> Group? in
                guard let list = buckets[item.kind], !list.isEmpty else { return nil }
                return Group(id: "kind-\(item.kind.kindGroupKey)", title: item.title, jobs: list)
            }
        }
    }

    /// 端点分组的通用桶：按身份聚合，保持首次出现顺序
    private static func bucket(_ jobs: [TransferJob],
                               identity: (TransferJob) -> TransferEndpointIdentity) -> [Group] {
        var order: [TransferEndpointIdentity] = []
        var seen: [String: TransferEndpointIdentity] = [:]
        var buckets: [String: [TransferJob]] = [:]
        for job in jobs {
            let id = identity(job)
            if seen[id.key] == nil {
                seen[id.key] = id
                order.append(id)
            }
            buckets[id.key, default: []].append(job)
        }
        return order.map {
            Group(id: $0.key, title: $0.title, jobs: buckets[$0.key] ?? [])
        }
    }
}

extension TransferJob.Kind {
    /// 分组键用的稳定标识（与 UI kindLabel 语义一致）
    var kindGroupKey: String {
        switch self {
        case .upload: return "upload"
        case .download: return "download"
        case .remoteToRemote: return "remoteToRemote"
        case .localCopy: return "localCopy"
        }
    }
}
