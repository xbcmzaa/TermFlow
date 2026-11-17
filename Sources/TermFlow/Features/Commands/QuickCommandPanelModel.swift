import Foundation
import Combine

// MARK: - 快捷命令面板 · 统一查询数据通路（Phase B / B1-B1）
//
// 职责单一：**只做数据获取**。查询过滤、展示映射、命令执行三层一概不碰：
//   - 数据获取 = 本文件（调用 `CommandCenterQueryService`，产出 `[QuickCommandItem]`）
//   - 查询过滤 = 面板既有的 `QuickCommandCatalog.filter`（分类 / 搜索 / 收藏 / 最近，一字未改）
//   - 展示映射 = B1-A 的 `QuickCommandCatalog.items(from:)`（逐字段等价，已验收）
//   - 命令执行 = `fillCommand` 闭包与既有执行路径（本层不持有、不调用）
//
// ## 为什么要有这个对象
// `CommandCenterQueryService` 按上下文签名缓存索引快照（构建 300 条约 2.5 ms）。
// 若在 `View.allItems` 里每次新建服务，SwiftUI 每次重绘都会重建索引 ——
// 直接违反 Phase B 验收条件 6。因此服务生命周期交给**长驻对象**持有：
// 面板每次打开复用同一个实例，只有**来源数据真的变了**才重建服务。
//
// ## 失效策略（不引入 Repository 缓存，Q-9 仍未决）
// 每次取数用「来源快照」比较（snippets + 停用集合）：
//   - 相同 → 复用既有服务（索引缓存命中，零重建）
//   - 不同 → 重建服务（数据变了，索引本就该变）
// 比较是纯内存结构比较，不查库、不写库。

/// 快捷命令面板的统一查询数据通路
@MainActor
final class QuickCommandPanelModel: ObservableObject {

    /// 来源快照：决定索引内容的两个输入
    ///
    /// **不含上下文** —— 上下文由服务内部按签名分桶缓存，同一实例可服务多个分屏。
    struct SourceSnapshot: Equatable {
        /// 已过滤 `showInQuickBar` 的自定义命令（与既有面板同一前置过滤）
        let snippets: [Snippet]
        /// 被停用的预置 ID（裸业务 ID）
        let disabledPresetIDs: Set<String>
    }

    private var service: CommandCenterQueryService?
    private var snapshot: SourceSnapshot?
    /// 服务实例重建次数（诊断用；正常情况下仅随来源数据变化增长）
    private(set) var serviceBuildCount = 0

    /// 当前服务实际执行的索引构建次数（缓存命中不增加）
    var indexBuildCount: Int { service?.indexBuildCount ?? 0 }

    /// 当前服务的上下文缓存桶数（诊断用）
    var cachedContextCount: Int { service?.cachedContextCount ?? 0 }

    init() {}

    /// 取面板条目（统一查询 → 面板展示模型）。
    ///
    /// - Parameters:
    ///   - snippets: 已过滤 `showInQuickBar` 的自定义命令
    ///   - disabledPresetIDs: 被停用的预置 ID
    ///   - context: **必须是可用上下文**（调用方负责 `context != nil && isConnected`，
    ///     `nil` / 未连接一律走旧路径，见 D1）
    /// - Returns: 顺序与旧面板一致（`preservesSourceOrder`）、条目数与旧面板一致
    ///   （`deduplicatesResults == false`，D7）
    func items(snippets: [Snippet],
               disabledPresetIDs: Set<String>,
               context: CommandCenterContext) -> [QuickCommandItem] {
        let current = SourceSnapshot(snippets: snippets, disabledPresetIDs: disabledPresetIDs)

        if service == nil || current != snapshot {
            service = CommandCenterQueryService(snippets: snippets,
                                                presets: PresetCommandLibrary.all,
                                                disabledPresetIDs: disabledPresetIDs)
            snapshot = current
            serviceBuildCount += 1
        }

        guard let service else { return [] }

        var query = CommandQuery()
        // 来源集合固定：知识库接入属 B2（D4），本轮不引入
        query.sourceKinds = [.userSnippet, .systemPreset]
        // D7：面板保留「自定义命令与其源预置各占一条」的既有展示语义
        query.deduplicatesResults = false
        // D2：默认列表顺序沿用现状（自定义在前、预置在后，不因收藏/最近重排）
        query.preservesSourceOrder = true

        // 动态状态不参与：保序模式下不排序，收藏 / 最近由面板既有 `filter` 处理
        let commands = service.query(query, context: context, state: .empty)
        return QuickCommandCatalog.items(from: commands)
    }

    /// 失效索引缓存（来源数据之外的强制刷新入口；正常路径不需要调用）
    func invalidateCache() {
        service?.invalidateCache()
    }
}
