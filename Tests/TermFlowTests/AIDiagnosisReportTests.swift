import Testing
import Foundation
@testable import TermFlow

// Phase 12-B：结构化诊断报告摘要提取（只取模型已写出的事实）
struct AIDiagnosisReportTests {

    @Test("总体状态与关键指标来自真实文本")
    func statusAndMetrics() {
        let content = """
        ## 核心结论
        存在风险。磁盘使用率接近阈值。

        ## 关键指标
        | 指标 | 数值 | 采集方式 |
        | --- | --- | --- |
        | CPU 使用率 | 82% | top |
        | 内存使用率 | 45% | free -m |
        | Swap 使用率 | 未采集 | - |
        """
        let document = AIMessageMarkup.parse(content)
        let report = AIDiagnosisReport.detect(from: document)
        #expect(report?.status == .atRisk)
        #expect(report?.conclusion.contains("存在风险") == true)
        #expect(report?.metrics.count == 2)
        #expect(report?.metrics.first?.name == "CPU 使用率")
        #expect(report?.metrics.first?.value == "82%")
    }

    @Test("「未发现异常」不应被判为异常")
    func negatedAbnormalIsNormal() {
        let document = AIMessageMarkup.parse("""
        ## 核心结论
        未发现异常，服务器状态正常。
        """)
        let report = AIDiagnosisReport.detect(from: document)
        #expect(report?.status == .normal)
    }

    @Test("数据不足优先于其他状态")
    func insufficientDataWins() {
        let document = AIMessageMarkup.parse("""
        ## 总体状态
        数据不足，无法判断当前负载原因。
        """)
        let report = AIDiagnosisReport.detect(from: document)
        #expect(report?.status == .insufficientData)
    }

    @Test("异常与建议条目数来自章节列表")
    func findingAndSuggestionCounts() {
        let document = AIMessageMarkup.parse("""
        ## 异常发现
        - 磁盘 /var 使用率 92%
        - Nginx 进程缺失

        ## 处理建议
        1. 清理日志
        2. 重启 nginx
        3. 观察 30 分钟
        """)
        let report = AIDiagnosisReport.detect(from: document)
        #expect(report?.findingCount == 2)
        #expect(report?.suggestionCount == 3)
    }

    @Test("纯叙述消息不生成报告摘要")
    func plainMessageHasNoReport() {
        let document = AIMessageMarkup.parse("我已经连接到服务器，可以开始检查了。")
        #expect(AIDiagnosisReport.detect(from: document) == nil)
    }
}
