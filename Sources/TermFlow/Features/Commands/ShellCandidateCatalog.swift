import Foundation
import os

// MARK: - Shell 知识库 → 补全引擎的唯一数据入口（B3-B / ADR-028）
//
// ## 它解决什么问题
//
// B3 验收时确认：`CommandSuggestionEngine` 仍在直接读
// `CommandSpecRepository.loadBuiltins()`，Shell 知识库的**候选数据**没有经过统一命令中心。
// 统一层当时只承担两件事：弹窗详情取数、面板搜索态并入。
//
// 本类型把「补全引擎拿到的 106 条」这条路径改为：
//
//   5 份 JSON（唯一解析点）
//     → `ShellKnowledgeAdapter`（正向映射，与面板同一套）
//     → `KnowledgeIndex`（一份索引，只建一次）
//     → `CommandCenterQueryService.query(...)`（统一查询服务）
//     → `CommandSpec.shellKnowledge(from:)`（反向映射，逐字段无损）
//     → 补全引擎的 `[CommandSpec]`
//
// ## 三条边界
//
// 1. **不新建知识库**：JSON 只解析一次，且解析在这里（`CommandSpecRepository` 仍是原始资源加载器，
//    任务书 §6.2 明确允许）。
// 2. **不是新缓存**：`specs()` 返回的是进程内**一次性**构建的不可变数组。
//    击键期零查询（匹配 / 评分 / 排序仍由 `CommandMatcher` 负责，任务书 §5.3）。
// 3. **不参与键盘**：本类型没有任何输入 / 焦点 / 事件代码。
//
// ## 缓存生命周期
//
// - 构建时机：首次 `specs()` / `service()` 调用（懒加载 —— 从不使用补全的用户不付这份成本）。
// - 有效性：知识库随 app bundle 发布，**运行期不可变**，故永不过期；
//   无磁盘监听、无 TTL、无 LRU，也就没有「缓存陈旧」这一类缺陷。
// - 上限：天然 1 份（不是「最多 N 份」），不存在无界增长。
// - `reset()` 只给测试用（验证「只构建一次」等断言需要干净起点）。
//
// ## 并发
//
// 构建在锁外进行（幂等），写入时双检；读路径只取一次锁后返回不可变快照。
// 统一查询服务本身是 `@unchecked Sendable`（内部 `NSLock` + 整份替换），可跨线程复用。

/// Shell 知识库候选目录（统一查询服务的正式消费者）
final class ShellCandidateCatalog: @unchecked Sendable {

    /// 全局实例（`CommandSuggestionEngine` / `CommandCompletionStore` / 面板 / 详情共用一份）
    static let shared = ShellCandidateCatalog()

    /// 查询用固定上下文
    ///
    /// Shell 知识库**没有**环境 / 厂商 / 协议 / 模式维度（`CommandSpec` 无这些属性，
    /// 见 `ShellKnowledgeAdapter` 注释），因此该值对结果**没有任何影响**，
    /// 只用于形成稳定的缓存签名。取值与 `ShellKnowledgeHintProvider.probeContext` 一致，
    /// 使二者复用同一份索引。
    static let context = CommandCenterContext(
        sessionProtocol: .ssh,
        environment: .linuxPosix,
        vendor: .linux,
        shell: .bash,
        isConnected: true,
        detectionSource: .manual
    )

    private static let log = Logger(subsystem: "com.termflow.mac", category: "suggestion")

    // MARK: 状态

    private struct Snapshot: Sendable {
        let specs: [CommandSpec]
        let service: CommandCenterQueryService
        /// 统一查询**返回**的条目数（反向映射前）
        let queriedCount: Int
    }

    private let lock = NSLock()
    private var cached: Snapshot?
    /// 实际执行过多少次「解析 + 建索引 + 查询」（诊断 / 测试：证明不会重复构建）
    private var builds = 0

    init() {}

    // MARK: 对外

    /// 106 条知识库条目（**顺序 = 知识库声明顺序**，与迁移前 `loadBuiltins()` 逐项一致）
    func specs() -> [CommandSpec] { snapshot().specs }

    /// 只挂 Shell Adapter 的统一查询服务（详情 / 面板可复用，避免重复建索引）
    func service() -> CommandCenterQueryService { snapshot().service }

    /// 构建次数（诊断 / 测试）
    var buildCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return builds
    }

    /// 统一查询返回条数与还原条数是否一致（诊断：不一致意味着反向映射丢了条目）
    var lastQueriedCount: Int { snapshot().queriedCount }

    /// 清空（仅测试）
    func reset() {
        lock.lock()
        cached = nil
        builds = 0
        lock.unlock()
    }

    // MARK: 构建

    private func snapshot() -> Snapshot {
        lock.lock()
        if let cached {
            lock.unlock()
            return cached
        }
        builds += 1
        lock.unlock()

        // 构建在锁外（幂等）；并发首次可能重复一次，随后以先写入者为准
        let made = Self.build()

        lock.lock()
        defer { lock.unlock() }
        if let existing = cached { return existing }
        cached = made
        return made
    }

    private static func build() -> Snapshot {
        // ① 唯一的 JSON 解析点（`CommandSpecRepository` = 原始资源加载器，不变）
        let rawSpecs = CommandSpecRepository.loadBuiltins()

        // ② 走与面板**同一套** Adapter 映射
        let service = CommandCenterQueryService(
            adapters: [ShellKnowledgeAdapter(specs: rawSpecs)]
        )

        // ③ 统一查询：只取 Shell 来源、原始视图、保序、不截断
        var query = CommandQuery()
        query.sourceKinds = [.shellKnowledge]
        // 原始视图（不去重）：跨来源折叠会把条目合并，这里要的是**逐条知识库条目**
        query.deduplicatesResults = false
        // 保序：结果顺序 = Adapter 输出顺序 = JSON 声明顺序（与迁移前逐项相同）
        query.preservesSourceOrder = true
        let unified = service.query(query, context: context)

        // ④ 反向映射（逐字段无损，见 `CommandSpec.shellKnowledge(from:)` 对照表）
        let restored = unified.compactMap(CommandSpec.shellKnowledge(from:))

        if restored.count != unified.count {
            // 不崩溃、不兜底猜条目 —— 终端补全不能因知识库异常打死输入线程。
            // 差额由测试 `restoredCountMatchesQueried` 盯住，不允许悄悄发生。
            log.error("Shell 知识库反向映射丢条目：查询 \(unified.count, privacy: .public) 条，还原 \(restored.count, privacy: .public) 条")
        }
        return Snapshot(specs: restored, service: service, queriedCount: unified.count)
    }
}
