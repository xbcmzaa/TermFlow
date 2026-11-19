import Foundation

// MARK: - 传输目标隔离（TF-FMTS Phase 7-2 / D-3）
//
// 背景：某目标上的写操作超时后，底层 NIO 请求可能仍在飞。调度许可必须释放
// （否则整条队列陪葬），但**同一目标绝不能立刻再写** —— 两次写交错会覆盖文件。
//
// Phase 6 只做了「插入一个 Set + 重连后清空」，结果是：
//  - 没有记录，用户不知道隔离了什么、为什么；
//  - 没有恢复入口，`clearQuarantine()` 无调用方，失败提示却让用户「重连后重试」；
//  - 重连即清空 —— 而重连并不能证明旧请求已经终止。
//
// 本文件把隔离变成**有身份的记录**，并规定解除条件：
//   只有「同一配置的会话已建立新连接（代号前进），即旧传输通道确定已被关闭」
//   才可以解除；无法确认时保持隔离并给出明确说明。
//
// 重启后记录仍在（不能因为重启就无条件遗忘可能仍在生效的保护），
// 用户需要在界面上显式确认解除。

/// 一条目标隔离记录
struct TransferQuarantineRecord: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    /// 目标键（远端为 `user@host:port:/path`，本地为绝对路径）
    let targetKey: String
    /// 所属服务器（本地目标时为空）
    let host: String
    let port: Int
    let username: String
    /// 具体路径
    let path: String
    /// 触发隔离的任务
    let jobID: UUID
    let jobLabel: String
    /// 触发原因（人可读）
    let reason: String
    let createdAt: Date
    /// 会话配置 ID（用于在解除时找到「同一目标的会话」）
    let sessionConfigID: UUID?
    /// 触发隔离时该会话的连接代号；解除要求新代号 > 此值
    let connectionGeneration: Int
    /// 是否来自上一次运行（重启后仍生效，需要用户确认）
    var restoredFromPreviousRun: Bool = false

    var serverLabel: String {
        host.isEmpty ? "本机" : "\(username)@\(host):\(port)"
    }

    var displayTitle: String {
        host.isEmpty ? path : "\(serverLabel) \(path)"
    }
}

/// 隔离记录存储（可注入：测试用内存实现，生产用文件）
protocol TransferQuarantineStoring: AnyObject {
    func load() -> [TransferQuarantineRecord]
    func save(_ records: [TransferQuarantineRecord])
}

final class InMemoryQuarantineStore: TransferQuarantineStoring {
    private var records: [TransferQuarantineRecord]
    private let lock = NSLock()

    init(records: [TransferQuarantineRecord] = []) {
        self.records = records
    }

    func load() -> [TransferQuarantineRecord] {
        lock.lock(); defer { lock.unlock() }
        return records
    }

    func save(_ records: [TransferQuarantineRecord]) {
        lock.lock(); defer { lock.unlock() }
        self.records = records
    }
}

/// 落盘实现：Application Support/TermFlow/transfer-quarantine.json
/// 用独立文件而不是数据库：隔离是「运行态安全开关」，必须在任何数据库迁移失败时仍然可靠。
final class FileQuarantineStore: TransferQuarantineStoring {

    private let url: URL
    private let lock = NSLock()

    init(fileName: String = "transfer-quarantine.json") {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = base.appendingPathComponent("TermFlow", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.url = dir.appendingPathComponent(fileName)
    }

    func load() -> [TransferQuarantineRecord] {
        lock.lock(); defer { lock.unlock() }
        guard let data = try? Data(contentsOf: url) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode([TransferQuarantineRecord].self, from: data)) ?? []
    }

    func save(_ records: [TransferQuarantineRecord]) {
        lock.lock(); defer { lock.unlock() }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(records) else { return }
        try? data.write(to: url, options: .atomic)
    }
}
