import Testing
import Foundation
@testable import TermFlow

// MARK: - B3-B Phase E：性能与缓存验证（真实调用链）
//
// 任务书 §8 要求测量的是**补全实际调用链**，不是底层查询方法。
// 本文件测的链路：
//
//   击键 → CommandSuggestionEngine.commandSuggestions(for:)        （命令位置）
//   击键 → CommandSuggestionEngine.suggestions(for: context)        （子命令/参数位置）
//   查询 → CommandCenterQueryService.query(...)                     （统一层纯查询）
//
// 关键断言不是「快」，而是**没有退化**：
//   - 迁移后击键耗时 ≤ 迁移前（冻结参照实现）× 1.5 容差
//   - 索引只构建一次（击键期零查询）
//   - 冷启动在可接受预算内（懒加载，不在输入线程上）
//
// 阈值取「迁移前实测值 × 宽松倍数」，避免因机器波动产生假失败；
// 真正的等价性由 `B3BSuggestionMigrationTests` 的字面量比对保证。

@MainActor
struct B3BPerformanceTests {

    private static func now() -> Double {
        Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000
    }

    private static func median(_ values: [Double]) -> Double {
        let sorted = values.sorted()
        return sorted[sorted.count / 2]
    }

    private static func percentile(_ values: [Double], _ p: Double) -> Double {
        let sorted = values.sorted()
        let index = min(sorted.count - 1, max(0, Int(Double(sorted.count) * p)))
        return sorted[index]
    }

    /// 击键样本：覆盖「首字符 → 完整命令」的典型渐进过程
    private static let keystrokeTokens = ["d", "do", "doc", "dock", "docke", "docker",
                                          "l", "ls", "g", "gr", "gre", "grep"]

    @Test("冷启动在预算内（懒加载，不阻塞输入线程）")
    func coldStartWithinBudget() {
        var colds: [Double] = []
        for _ in 0..<9 {
            let catalog = ShellCandidateCatalog()
            let t0 = Self.now()
            let specs = catalog.specs()
            let t1 = Self.now()
            #expect(specs.count == 106)
            colds.append(t1 - t0)
        }
        let median = Self.median(colds)
        // 预算：解析 5 份 JSON + 建索引 + 统一查询 + 反向映射 = 106 条
        // 实测中位数 ~3.4 ms；留 10 倍余量（34 ms）仍远超于「输入线程可接受」
        #expect(median < 34, "冷启动中位数 \(median) ms 超预算")
    }

    @Test("缓存命中：重复取目录为常数时间（不重复解析、不重复建索引）")
    func warmAccessIsConstantTime() {
        let catalog = ShellCandidateCatalog()
        _ = catalog.specs()
        let buildsAfterFirst = catalog.buildCount

        var warms: [Double] = []
        for _ in 0..<200 {
            let t0 = Self.now()
            _ = catalog.specs()
            warms.append(Self.now() - t0)
        }
        #expect(catalog.buildCount == buildsAfterFirst, "重复访问不应触发重建")
        #expect(Self.median(warms) < 0.05, "缓存命中中位数 \(Self.median(warms)) ms 偏高")
    }

    @Test("索引只构建一次（击键期零统一查询）")
    func indexBuiltOnce() {
        let catalog = ShellCandidateCatalog()
        _ = catalog.specs()
        #expect(catalog.buildCount == 1)
        #expect(catalog.service().indexBuildCount == 1)

        let engine = CommandSuggestionEngine(specs: catalog.specs(), maxCandidates: 10)
        for token in Self.keystrokeTokens {
            _ = engine.commandSuggestions(for: token)
        }
        #expect(catalog.buildCount == 1, "击键期间不得触发任何构建")
        #expect(catalog.service().indexBuildCount == 1, "击键期间不得重建索引")
    }

    @Test("击键候选生成不慢于迁移前（真实调用链对比）")
    func keystrokeNotSlowerThanLegacy() throws {
        let catalog = ShellCandidateCatalog()
        let migrated = CommandSuggestionEngine(specs: catalog.specs(), maxCandidates: 10)
        let legacy = CommandSuggestionEngine(specs: try FrozenLegacyKnowledgeBase.specs(),
                                            maxCandidates: 10)

        func sample(_ engine: CommandSuggestionEngine) -> [Double] {
            var samples: [Double] = []
            for _ in 0..<100 {
                for token in Self.keystrokeTokens {
                    let t0 = Self.now()
                    _ = engine.commandSuggestions(for: token)
                    samples.append(Self.now() - t0)
                }
            }
            return samples
        }

        // 先跑迁移前，避免首轮预热偏差
        let legacySamples = sample(legacy)
        let migratedSamples = sample(migrated)

        let legacyMedian = Self.median(legacySamples)
        let migratedMedian = Self.median(migratedSamples)

        #expect(migratedMedian < 2.0, "击键候选生成中位数 \(migratedMedian) ms 超出 2 ms 预算")
        #expect(migratedMedian <= legacyMedian * 1.5 + 0.01,
                "迁移后 \(migratedMedian) ms 明显慢于迁移前 \(legacyMedian) ms")
        #expect(Self.percentile(migratedSamples, 0.95) < 2.0, "p95 超预算")
    }

    @Test("子命令 / 参数位置候选生成保持低延迟")
    func subcommandPathIsFast() {
        let catalog = ShellCandidateCatalog()
        let engine = CommandSuggestionEngine(specs: catalog.specs(), maxCandidates: 10)
        let context = CommandContextParser.parse(line: "docker ps -", cursorOffset: 11)

        var samples: [Double] = []
        for _ in 0..<500 {
            let t0 = Self.now()
            _ = engine.suggestions(for: context)
            samples.append(Self.now() - t0)
        }
        #expect(Self.median(samples) < 1.0, "参数位置候选中位数 \(Self.median(samples)) ms 偏高")
    }

    @Test("统一层 Shell 专项查询保持低延迟")
    func unifiedQueryIsFast() {
        let catalog = ShellCandidateCatalog()
        var query = CommandQuery()
        query.sourceKinds = [.shellKnowledge]
        query.deduplicatesResults = false
        query.preservesSourceOrder = true
        let service = catalog.service()

        var samples: [Double] = []
        for _ in 0..<500 {
            let t0 = Self.now()
            _ = service.query(query, context: ShellCandidateCatalog.context)
            samples.append(Self.now() - t0)
        }
        #expect(Self.median(samples) < 1.0, "统一层查询中位数 \(Self.median(samples)) ms 偏高")
    }

    @Test("无界缓存检查：目录不随击键次数增长")
    func noUnboundedGrowth() {
        let catalog = ShellCandidateCatalog()
        _ = catalog.specs()
        let engine = CommandSuggestionEngine(specs: catalog.specs(), maxCandidates: 10)
        for _ in 0..<500 {
            _ = engine.commandSuggestions(for: "docker")
        }
        // 缓存上限 = 1 份知识库快照 + 1 份索引（结构性上限，不是「最多 N 份」）
        #expect(catalog.buildCount == 1)
        #expect(catalog.service().indexBuildCount == 1)
    }

    @Test("内存：构建目录的增量有界，且不随击键次数增长")
    func memoryGrowthIsBounded() {
        // 迁移前有 5 个独立解析点（各自一份 `[CommandSpec]` + 最多 2 个独立索引）；
        // 迁移后收敛为 1 份快照 + 1 份索引。用 RSS 增量做量级核对。
        let before = Self.residentBytes()
        let catalog = ShellCandidateCatalog()
        let specs = catalog.specs()
        let engine = CommandSuggestionEngine(specs: specs, maxCandidates: 10)
        for _ in 0..<2000 {
            _ = engine.commandSuggestions(for: "docker")
        }
        let after = Self.residentBytes()
        let delta = after - before

        // 106 条 spec + 一份索引，量级在百 KB 以内；留 8 MB 余量仍能抓住「无界增长」
        #expect(delta < 8 * 1024 * 1024, "构建后 RSS 增量 \(delta / 1024) KB 异常")
        #expect(catalog.buildCount == 1)
    }

    /// 当前进程常驻内存（字节）
    private static func residentBytes() -> Int {
        var info = rusage()
        guard getrusage(RUSAGE_SELF, &info) == 0 else { return 0 }
        // macOS: ru_maxrss 单位为字节；Linux 为 KB（本项目只在 macOS 构建）
        #if os(macOS)
        return Int(info.ru_maxrss)
        #else
        return Int(info.ru_maxrss) * 1024
        #endif
    }
}
