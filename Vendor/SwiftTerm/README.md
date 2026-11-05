# Vendored SwiftTerm

来源：https://github.com/migueldeicaza/SwiftTerm 1.99.2（revision a183c15b52858530a17de57dcc72b93eeebc9857）

TermFlow 本地化改动（相对上游）：
1. `Apple/SemanticHighlightSupport.swift`（新增）：
   `TerminalSemanticHighlightProvider` 协议——宿主按行提供“语义高亮范围 + RGB”，渲染层只改
   默认前景色字符的颜色，不接触终端缓冲区与 SSH 数据流。
2. `Apple/SnapshotTextBuilder.swift`（两条路径）：
   - 属性串路径：`buildAttributedString` 组装批次时记录 UTF-16 偏移；flush 批次时若宿主提供了
     语义范围且该批为默认前景（非反显/闪烁隐藏/选中），按语义边界拆分批次并替换前景色，
     URL 类别附加下划线。ANSI 已显式着色的 run 不查询、不改色。
   - Metal `plainRow` 快速路径：整行 ASCII 文本查询（UTF-16 索引==列号），仅对默认前景+非反显
     的单元格替换 `style.foreground/shapeColor`；`PlainRun` 增加 `semanticSpan` 字段防止
     样式相同的相邻语义段被错误合并。
3. `Apple/AppleTerminalView.swift`：`FrameViewState` / `SnapshotRenderContext` 增加
   `semanticHighlightProvider` 字段并从视图状态传递到渲染上下文。
4. `Mac/MacTerminalView.swift` / `iOS/iOSTerminalView.swift`：
   `TerminalView.semanticHighlightProvider` 公开属性 + didSet 触发 `requestRedraw()`。
5. `Mac/MacTerminalView.swift`（文件末尾 extension）：
   `termFlowHitTest(at:) -> TermFlowHit?` 公开命中测试——返回 point 所在行纯文本
   与该单元格 UTF-16 偏移，供宿主构建语义右键菜单；宽字符/组合字符行返回 nil；
   只读缓冲区不改终端状态。

上游更新方式：对照上游重新 diff 这五处改动后手动合并（`Vendor/SwiftTerm` 目录只读权限需
`chmod -R u+w` 恢复写权限后再改）。
