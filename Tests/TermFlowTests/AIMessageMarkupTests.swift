import Testing
import Foundation
@testable import TermFlow

// Phase 12-A：消息展示解析（只影响展示，不改写原文）
struct AIMessageMarkupTests {

    @Test("章节按标题切分，核心章节默认展开")
    func sectionsSplitByHeading() {
        let content = """
        ## 核心结论
        负载偏高，主要来自 1250 号进程。

        ## 原因分析
        \(String(repeating: "该进程持续占用单核 100%，且存在长时间运行的文件扫描任务。", count: 8))
        """
        let document = AIMessageMarkup.parse(content)
        #expect(document.sections.count == 2)
        #expect(document.sections[0].heading == "核心结论")
        #expect(document.sections[0].isCore)
        #expect(document.sections[1].heading == "原因分析")
        #expect(document.sections[1].isCore == false)
        #expect(document.headings == ["核心结论", "原因分析"])
    }

    @Test("代码块保留原文，复制内容不含围栏与语言标记")
    func codeBlockHasRawCode() {
        let content = """
        先检查磁盘：

        ```bash
        df -h
        du -sh /var/log
        ```
        以上为只读命令。
        """
        let document = AIMessageMarkup.parse(content)
        #expect(document.codeBlocks.count == 1)
        #expect(document.codeBlocks[0].language == "bash")
        #expect(document.codeBlocks[0].isCommand)
        #expect(document.codeBlocks[0].code == "df -h\ndu -sh /var/log")
        #expect(document.codeBlocks[0].code.contains("```") == false)
        #expect(document.commandBlocks.count == 1)
    }

    @Test("未闭合代码块按已有内容展示，不丢数据")
    func unclosedCodeFenceKeepsContent() {
        let document = AIMessageMarkup.parse("```sh\nsystemctl status nginx")
        #expect(document.codeBlocks.count == 1)
        #expect(document.codeBlocks[0].code == "systemctl status nginx")
    }

    @Test("列表与表格被识别为结构化块")
    func listsAndTable() {
        let content = """
        关键指标：

        | 指标 | 数值 |
        | --- | --- |
        | CPU | 82% |
        | 内存 | 45% |

        处理建议：
        1. 先确认进程归属
        2. 再决定是否终止
        - 观察 5 分钟
        - 检查日志
        """
        let document = AIMessageMarkup.parse(content)
        let blocks = document.sections.flatMap(\.blocks)
        var sawTable = false
        var sawOrdered = false
        var sawBullet = false
        for block in blocks {
            switch block {
            case .table(let headers, let rows):
                sawTable = headers == ["指标", "数值"] && rows.count == 2
            case .orderedList(let items):
                sawOrdered = items == ["先确认进程归属", "再决定是否终止"]
            case .bulletList(let items):
                sawBullet = items == ["观察 5 分钟", "检查日志"]
            default:
                break
            }
        }
        #expect(sawTable)
        #expect(sawOrdered)
        #expect(sawBullet)
    }

    @Test("无法识别的行按原文保留")
    func unknownLinesPreserved() {
        let content = "第一次检查：正常\n第二次检查：异常（见日志第 42 行）"
        let document = AIMessageMarkup.parse(content)
        #expect(document.sections.count == 1)
        #expect(document.sections[0].heading == nil)
        #expect(document.sections[0].blocks.count == 1)
        #expect(document.sections[0].blocks[0].plainText == content)
    }

    @Test("短章节默认展开，长次要章节折叠")
    func shortSectionsStayExpanded() {
        let document = AIMessageMarkup.parse("""
        ### 处理建议
        重启 nginx 前先备份配置。
        """)
        #expect(document.sections.count == 1)
        #expect(document.sections[0].isCore)
    }

    @Test("普通章节即使较长也默认展开，只有超长才折叠")
    func ordinaryLongSectionStaysExpanded() {
        let document = AIMessageMarkup.parse("""
        ## 当前服务器状态
        \(String(repeating: "系统运行平稳，未观察到明显抖动。", count: 30))
        """)
        #expect(document.sections[0].isCore, "普通分析章节不应被默认折叠")
    }

    @Test("空内容不产生章节")
    func emptyContent() {
        let document = AIMessageMarkup.parse("")
        #expect(document.isEmpty)
        #expect(document.codeBlocks.isEmpty)
    }
}
