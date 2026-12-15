import Testing
import Foundation
@testable import TermFlow

// MARK: - SFTP 重构 Phase 2–5 的纯逻辑测试（TF-SFTP-REDESIGN-01）
//
// 只覆盖可离线验证的部分：树形状态机、语法高亮分词、列宽/列可见性编解码、
// 错误分类、符号链接目标解析、以及 1 万条目排序筛选的性能基线。
// 真实 SFTP 服务器行为不在本文件覆盖范围内（见交付报告中的验证方式说明）。

// MARK: - Phase 2：树形视图状态

@Suite("树形目录状态（TF-SFTP-REDESIGN-01 Phase 2）")
struct FileTreeModelTests {

    private func dir(_ path: String) -> FileTreeNode {
        FileTreeNode(id: path, name: (path as NSString).lastPathComponent, isDirectory: true)
    }

    private func file(_ path: String) -> FileTreeNode {
        FileTreeNode(id: path, name: (path as NSString).lastPathComponent, isDirectory: false)
    }

    @Test func 重置根目录会清空子项与展开状态() {
        var model = FileTreeModel()
        model.reset(rootPath: "/a")
        model.applyRoot([dir("/a/src")])
        _ = model.toggle("/a/src")
        model.applyChildren([file("/a/src/main.swift")], for: "/a/src")
        #expect(model.visibleRows().count == 2)

        model.reset(rootPath: "/b")
        #expect(model.roots.isEmpty)
        #expect(model.isExpanded("/a/src") == false)
        #expect(model.loadState(of: "/a/src") == .idle)
        #expect(model.visibleRows().isEmpty)
    }

    @Test func 首次展开才需要加载_再次展开不重新请求() {
        var model = FileTreeModel()
        model.reset(rootPath: "/r")
        model.applyRoot([dir("/r/pkg")])

        // 第一次展开：需要读取子项
        #expect(model.toggle("/r/pkg") == true)
        model.applyChildren([file("/r/pkg/a.txt")], for: "/r/pkg")
        // 收起
        #expect(model.toggle("/r/pkg") == false)
        // 再次展开：已有子项缓存，不需要重新读取
        #expect(model.toggle("/r/pkg") == false)
        #expect(model.visibleRows().count == 2)
    }

    @Test func 目录优先且深度优先展开顺序正确() {
        var model = FileTreeModel()
        model.reset(rootPath: "/r")
        model.applyRoot([file("/r/z.txt"), dir("/r/a"), file("/r/b.txt")])
        _ = model.toggle("/r/a")
        model.applyChildren([dir("/r/a/sub"), file("/r/a/x")], for: "/r/a")

        let rows = model.visibleRows()
        #expect(rows.map(\.node.name) == ["a", "sub", "x", "b.txt", "z.txt"])
        #expect(rows.map(\.depth) == [0, 1, 1, 0, 0])
    }

    @Test func 加载失败保留可重试状态且不污染子项() {
        var model = FileTreeModel()
        model.reset(rootPath: "/r")
        model.applyRoot([dir("/r/locked")])
        _ = model.toggle("/r/locked")
        model.fail("/r/locked", message: "权限不足")
        #expect(model.loadState(of: "/r/locked") == .failed("权限不足"))
        // 失败后再次展开应重新尝试加载
        model.collapse("/r/locked")
        #expect(model.toggle("/r/locked") == true)
    }

    @Test func 超过单目录上限时标记截断但不丢数据() {
        var model = FileTreeModel()
        model.reset(rootPath: "/r")
        let nodes = (0..<10).map { file("/r/f\($0)") }
        model.applyChildren(nodes, for: "/r", limit: 4)
        #expect(model.children["/r"]?.count == 4)
        #expect(model.isTruncated("/r"))
    }

    @Test func 失效目录后再次展开会重新读取() {
        var model = FileTreeModel()
        model.reset(rootPath: "/r")
        model.applyRoot([dir("/r/d")])
        _ = model.toggle("/r/d")
        model.applyChildren([file("/r/d/a")], for: "/r/d")
        model.invalidate("/r/d")
        #expect(model.loadState(of: "/r/d") == .idle)
        #expect(model.children["/r/d"] == nil)
    }
}

// MARK: - Phase 4：语法高亮分词

@Suite("代码高亮分词（TF-SFTP-REDESIGN-01 Phase 4）")
struct CodeHighlighterTests {

    private func kinds(_ code: String, _ language: FileLanguage) -> [(String, CodeHighlightKind)] {
        CodeHighlighter.tokens(in: code, language: language).map { (String(code[$0.range]), $0.kind) }
    }

    @Test func Swift关键字字符串与注释各归各类() {
        let code = "let x = \"hi\" // note\nfunc f() {}"
        let tokens = kinds(code, .swift)
        #expect(tokens.contains { $0.0 == "let" && $0.1 == .keyword })
        #expect(tokens.contains { $0.0 == "\"hi\"" && $0.1 == .string })
        #expect(tokens.contains { $0.0 == "// note" && $0.1 == .comment })
        #expect(tokens.contains { $0.0 == "func" && $0.1 == .keyword })
    }

    @Test func 字符串内的关键字不被着色() {
        let code = "print(\"let func return\")"
        let tokens = kinds(code, .swift)
        let keywordInsideString = tokens.filter { $0.1 == .keyword }
        #expect(keywordInsideString.isEmpty)
    }

    @Test func 块注释可跨行且吞掉其中的关键字() {
        let code = "/* let x\n   return y */\nlet z = 1"
        let tokens = kinds(code, .swift)
        #expect(tokens.contains { $0.0.hasPrefix("/*") && $0.1 == .comment })
        #expect(tokens.contains { $0.0 == "let" && $0.1 == .keyword })
        // 块注释内的 let 不应产生关键字 token
        let keywordCount = tokens.filter { $0.1 == .keyword && $0.0 == "let" }.count
        #expect(keywordCount == 1)
    }

    @Test func 未闭合字符串只着色到行尾() {
        let code = "let a = \"oops\nlet b = 2"
        let tokens = kinds(code, .swift)
        let strings = tokens.filter { $0.1 == .string }
        #expect(strings.count == 1)
        #expect(strings.first?.0 == "\"oops")
        // 第二行的 let 仍然是关键字
        #expect(tokens.contains { $0.0 == "let" && $0.1 == .keyword })
    }

    @Test func 数字字面量被识别() {
        let tokens = kinds("let a = 42\nlet b = 3.14", .swift)
        #expect(tokens.contains { $0.0 == "42" && $0.1 == .number })
        #expect(tokens.contains { $0.0 == "3.14" && $0.1 == .number })
    }

    @Test func Shell使用井号注释() {
        let tokens = kinds("echo hi # 说明\nls -la", .shell)
        #expect(tokens.contains { $0.0.hasPrefix("#") && $0.1 == .comment })
    }

    @Test func 无语言时不产生任何token() {
        #expect(CodeHighlighter.tokens(in: "let x = 1", language: nil).isEmpty)
    }

    @Test func 超长文本直接跳过高亮() {
        let huge = String(repeating: "let a = 1\n", count: 20_000)
        #expect(huge.count > CodeHighlighter.maxHighlightLength)
        #expect(CodeHighlighter.tokens(in: huge, language: .swift).isEmpty)
    }
}

// MARK: - Phase 2：列宽与列可见性

@Suite("列布局与持久化（TF-SFTP-REDESIGN-01 Phase 2）")
struct FilePaneColumnsTests {

    @Test func 列宽越界会被收敛() {
        var widths = FilePaneColumnWidths()
        widths.kind = 5
        widths.size = 9_999
        let clamped = widths.clamped()
        #expect(clamped.kind >= FilePaneColumnWidths.minWidth)
        #expect(clamped.size <= FilePaneColumnWidths.maxWidth)
    }

    @Test func 旧记录缺少新增字段时回退默认值() throws {
        let legacy = #"{"showsSize":false}"#.data(using: .utf8)!
        let columns = try JSONDecoder().decode(FilePaneColumns.self, from: legacy)
        #expect(columns.showsSize == false)
        #expect(columns.showsModified == true)
        #expect(columns.showsPermissions == true)
        // 表格化改造后「类型」列默认开启（截图样式的四列：名称 | 修改日期 | 类型 | 大小）
        #expect(columns.showsKind == true)
        #expect(columns.showsOwner == false)
        #expect(columns.widths.modified == FilePaneColumnWidths().modified)
    }

    @Test func 列宽与列开关可以往返编解码() throws {
        var columns = FilePaneColumns()
        columns.showsKind = true
        columns.showsOwner = true
        columns.widths.kind = 120
        let data = try JSONEncoder().encode(columns)
        let decoded = try JSONDecoder().decode(FilePaneColumns.self, from: data)
        #expect(decoded == columns)
    }

    @Test func 树形视图包含在全部视图模式里() {
        #expect(PaneViewMode.allCases.contains(.tree))
        #expect(PaneViewMode.tree.label == "树形")
    }
}

// MARK: - Phase 5：错误分类与链接目标

@Suite("传输错误分类与链接目标（TF-SFTP-REDESIGN-01 Phase 5）")
struct TransferDiagnosticsTests {

    @Test func 常见错误文本归类() {
        #expect(TransferErrorCategory.classify("No space left on device") == .noSpace)
        #expect(TransferErrorCategory.classify("Permission denied") == .permission)
        #expect(TransferErrorCategory.classify("No such file") == .notFound)
        #expect(TransferErrorCategory.classify("Connection reset by peer") == .network)
        #expect(TransferErrorCategory.classify("File already exists") == .conflict)
        #expect(TransferErrorCategory.classify("Operation cancelled") == .cancelled)
        #expect(TransferErrorCategory.classify("") == .unknown)
        #expect(TransferErrorCategory.classify("something odd happened") == .unknown)
    }

    @Test func 分类描述保留原始原因() {
        let described = TransferErrorCategory.describe("SFTP error 2: No such file")
        #expect(described.hasPrefix("文件不存在"))
        #expect(described.contains("No such file"))
    }

    @Test func 从longname解析符号链接目标() {
        let longname = "lrwxr-xr-x 1 root root 7 Jan  1 00:00 app -> /srv/app"
        #expect(SymlinkLongname.target(in: longname) == "/srv/app")
        #expect(SymlinkLongname.target(in: "-rw-r--r-- 1 root root 7 Jan 1 00:00 a.txt") == nil)
        #expect(SymlinkLongname.target(in: "lrwxr-xr-x 1 u g 7 d x -> ") == nil)
    }

    @Test func 远程条目的隐藏与链接属性进入属性模型() {
        let entry = RemoteEntry(name: ".env",
                                longname: "lrwxr-xr-x 1 root root 7 Jan 1 00:00 .env -> /etc/env",
                                isDirectory: false,
                                isSymlink: true,
                                size: 7,
                                permissions: 0o120777,
                                modificationDate: nil,
                                absolutePath: "/home/.env")
        let info = FileInspectorInfo.remote(entry, host: "root@host")
        #expect(info?.isHidden == true)
        #expect(info?.isSymlink == true)
        #expect(info?.linkTarget == "/etc/env")
        #expect(info?.accessed == nil)
    }
}

// MARK: - Phase 6：大目录性能基线

@Suite("大目录排序筛选性能（TF-SFTP-REDESIGN-01 Phase 6）")
struct FilePaneQueryPerformanceTests {

    private func entries(_ count: Int) -> [RemoteEntry] {
        (0..<count).map { index in
            let isDirectory = index % 7 == 0
            return RemoteEntry(name: "item-\(index).\(isDirectory ? "" : "txt")",
                               longname: "",
                               isDirectory: isDirectory,
                               isSymlink: false,
                               size: UInt64(index * 37),
                               permissions: 0o644,
                               modificationDate: Date(timeIntervalSince1970: Double(index) * 60),
                               absolutePath: "/bench/item-\(index)")
        }
    }

    @Test func 一万条目的筛选排序在可接受时间内完成() {
        let items = entries(10_000)
        let query = FilePaneQuery()
        let clock = ContinuousClock()
        var elapsed = Duration.zero
        var resultCount = 0

        for _ in 0..<5 {
            let duration = clock.measure {
                let output = query.apply(to: items,
                                         name: { $0.name },
                                         size: { $0.size },
                                         modified: { $0.modificationDate },
                                         isDirectory: { $0.isDirectory })
                resultCount = output.count
            }
            elapsed += duration
        }

        #expect(resultCount == 10_000)
        // 5 次合计远低于 2 秒（单次约几十毫秒量级）；这里给宽松上界避免 CI 抖动
        #expect(elapsed < .seconds(2))
    }

    @Test func 分档规模单次筛选排序耗时() {
        let clock = ContinuousClock()
        for count in [1_000, 5_000, 10_000] {
            let items = entries(count)
            let query = FilePaneQuery()
            var measured = Duration.zero
            for _ in 0..<3 {
                measured += clock.measure {
                    _ = query.apply(to: items,
                                    name: { $0.name },
                                    size: { $0.size },
                                    modified: { $0.modificationDate },
                                    isDirectory: { $0.isDirectory })
                }
            }
            let average = measured / 3
            print("[perf] \(count) 条目 单次筛选+排序 平均 \(average)")
            #expect(average < .seconds(1))
        }
    }

    @Test func 隐藏文件开关与关键词筛选语义正确() {
        let items = entries(50)
        var query = FilePaneQuery()
        query.searchText = "item-1"
        let filtered = query.apply(to: items,
                                   name: { $0.name },
                                   size: { $0.size },
                                   modified: { $0.modificationDate },
                                   isDirectory: { $0.isDirectory })
        #expect(filtered.allSatisfy { $0.name.contains("item-1") })
        #expect(filtered.count < items.count)

        // 隐藏文件默认被过滤
        let hidden = RemoteEntry(name: ".hidden", longname: "", isDirectory: false, isSymlink: false,
                                 size: 1, permissions: 0o644, modificationDate: nil,
                                 absolutePath: "/bench/.hidden")
        #expect(!query.apply(to: items + [hidden],
                             name: { $0.name },
                             size: { $0.size },
                             modified: { $0.modificationDate },
                             isDirectory: { $0.isDirectory }).contains { $0.name == ".hidden" })
        query.showsHidden = true
        query.searchText = ""
        #expect(query.apply(to: [hidden],
                            name: { $0.name },
                            size: { $0.size },
                            modified: { $0.modificationDate },
                            isDirectory: { $0.isDirectory }).count == 1)
    }
}
