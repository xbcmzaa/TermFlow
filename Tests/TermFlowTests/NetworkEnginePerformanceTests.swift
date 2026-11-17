import Testing
import Foundation
@testable import TermFlow

// MARK: - 性能验证（v0.32.0 技术方案 §2.7 / 测试映射「性能」行）
//
// 任务书 §10 对照：补全不明显卡顿（全内存树查找）、设备信息缓存、
// 不逐字符探测远端。微基准断言远低于交互预算（击键到候选 < 20ms 量级），
// 防抖/TTL 复用既有机制（P5 已验证，此处不再重复覆盖）。

@Suite("性能·知识库加载与树走查微基准")
struct NetworkEnginePerformanceTests {

    @Test("四厂商知识库加载耗时：全部 < 100ms（冷启动一次性，远低于交互预算）")
    func knowledgeBaseLoadBenchmark() {
        let start = Date()
        _ = NetworkCommandRepository.loadCommands(for: .cisco)
        _ = NetworkCommandRepository.loadCommands(for: .huawei)
        _ = NetworkCommandRepository.loadCommands(for: .h3c)
        _ = NetworkCommandRepository.loadCommands(for: .ruijie)
        let elapsed = Date().timeIntervalSince(start)
        #expect(elapsed < 0.1, "四厂商 JSON 解析总耗时 \(elapsed * 1000)ms 超预算")

        // 知识库规模如实入档（验收报告引用）
        let counts: [DeviceVendor: Int] = [
            .cisco: NetworkCommandRepository.totalNodeCount(
                NetworkCommandRepository.loadCommands(for: .cisco)),
            .huawei: NetworkCommandRepository.totalNodeCount(
                NetworkCommandRepository.loadCommands(for: .huawei)),
            .h3c: NetworkCommandRepository.totalNodeCount(
                NetworkCommandRepository.loadCommands(for: .h3c)),
            .ruijie: NetworkCommandRepository.totalNodeCount(
                NetworkCommandRepository.loadCommands(for: .ruijie)),
        ]
        for (vendor, count) in counts {
            #expect(count >= 15, "\(vendor.label) 知识库仅 \(count) 条")
        }
        print("BENCH 四厂商全树节点数：\(counts)（加载 \(String(format: "%.1f", elapsed * 1000))ms）")
    }

    @Test("树走查微基准：单次候选查询 < 1ms（1000 次查询 < 1s，全内存查找）")
    func treeWalkBenchmark() {
        let engine = NetworkCLICompletionEngine(vendor: .cisco)
        let context = CommandContextParser.parse(line: "show ip int", cursorOffset: 10)
        // 预热（首查含懒加载开销）
        _ = engine.suggestions(for: context, cliMode: .userView)

        let start = Date()
        let iterations = 1000
        for _ in 0..<iterations {
            _ = engine.suggestions(for: context, cliMode: .userView)
        }
        let elapsed = Date().timeIntervalSince(start)
        let perQuery = elapsed / Double(iterations) * 1000
        #expect(perQuery < 1.0,
                "单次树走查 \(String(format: "%.3f", perQuery))ms 超预算（击键到候选应远低于 20ms）")
        print("BENCH 树走查：\(String(format: "%.3f", perQuery))ms/查询（×\(iterations)）")
    }

    @Test("提示符解析微基准：单次 parsePromptMode < 0.1ms（每次 refresh 的固定开销）")
    func promptParseBenchmark() {
        let line = "[H1-GigabitEthernet0/0/1]display interface GigabitEthernet0/0/1"
        // 预热
        _ = PromptModeDetector.parsePromptMode(line)
        let start = Date()
        let iterations = 10000
        for _ in 0..<iterations {
            _ = PromptModeDetector.parsePromptMode(line)
        }
        let elapsed = Date().timeIntervalSince(start)
        let perParse = elapsed / Double(iterations) * 1000
        #expect(perParse < 0.1,
                "单次提示符解析 \(String(format: "%.4f", perParse))ms 超预算")
        print("BENCH 提示符解析：\(String(format: "%.4f", perParse))ms/次（×\(iterations)）")
    }
}
