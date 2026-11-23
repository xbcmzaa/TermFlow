import SwiftUI
import AppKit
import Testing
@testable import TermFlow

// MARK: - 滚动空白复现第三轮（v0.39.2 排查）
//
// 前两轮结论：纯 ScrollView+VStack 的文档高度同步与偏移夹回都正常。
// 本轮使用真实组件（AIMessageContentView / AIReasoningBlock）+ 真实流式时序：
// reasoning 增长（展开）→ 正文到达（reasoning 自动收起，内容骤缩）→ 正文增长
// → 完成（reportBar 出现 + 非核心章节自动折叠，再度骤缩）。
// 逐阶段量测：documentView 高度、内容实测高度（GeometryReader）、滚动偏移越界。

private final class TurnModel: ObservableObject {
    @Published var reasoning = ""
    @Published var content = ""
    @Published var isStreaming = true
    /// 内容层实测高度（与生产 messageList 相同的 GeometryReader 方案）
    @Published var measuredContentHeight: CGFloat = 0
}

private struct TurnReproView: View {
    @ObservedObject var model: TurnModel

    /// 与生产 AIAssistantView.messageRow(.assistant) 相同的结构（真实组件）
    @ViewBuilder
    private var assistantRow: some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: "sparkles")
                .font(.system(size: 10))
            VStack(alignment: .leading, spacing: 3) {
                if !model.reasoning.isEmpty || (model.isStreaming && model.content.isEmpty) {
                    AIReasoningBlock(reasoning: model.reasoning,
                                     thinking: model.isStreaming && model.content.isEmpty)
                }
                if model.content.isEmpty, model.isStreaming {
                    Text("正在生成…")
                } else {
                    AIMessageContentView(
                        message: AIConversationMessage(
                            role: .assistant,
                            content: model.content,
                            reasoning: model.reasoning),
                        isStreaming: model.isStreaming)
                }
            }
            Spacer(minLength: 0)
        }
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    assistantRow.id("last")
                }
                .padding(.horizontal, 12)
                .padding(.top, 12)
                .padding(.bottom, 8)
                .background(
                    GeometryReader { geo in
                        Color.clear
                            .onAppear { model.measuredContentHeight = geo.size.height }
                            .onChange(of: geo.size.height) { _, new in
                                model.measuredContentHeight = new
                            }
                    }
                )
            }
            .onChange(of: model.content) { _, _ in
                withAnimation(.easeOut(duration: 0.12)) {
                    proxy.scrollTo("last", anchor: .bottom)
                }
            }
            .onChange(of: model.reasoning) { _, _ in
                withAnimation(.easeOut(duration: 0.12)) {
                    proxy.scrollTo("last", anchor: .bottom)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

@MainActor
struct TurnLifecycleReproTests {

    /// 与生产 TermFlowNoBounceAnchor 相同的量测逻辑（直接对窗口树执行）
    private static func measure(window: NSWindow, contentHeight: CGFloat) -> String {
        guard let root = window.contentView else { return "no root" }
        var parts: [String] = []
        func walk(_ view: NSView) {
            if let scroll = view as? NSScrollView, let doc = scroll.documentView {
                let clip = scroll.contentView
                let visible = scroll.documentVisibleRect
                let maxOriginY = max(0, doc.bounds.height - visible.height
                                       + scroll.contentInsets.top)
                let overshoot = Int(clip.bounds.origin.y - maxOriginY)
                parts.append("docH=\(Int(doc.bounds.height)) contentH=\(Int(contentHeight)) originY=\(Int(clip.bounds.origin.y)) maxY=\(Int(maxOriginY)) overshoot=\(overshoot) flipped=\(doc.isFlipped)")
            }
            view.subviews.forEach(walk)
        }
        walk(root)
        return parts.joined(separator: " || ")
    }

    /// 自包含 Markdown 夹具（替代历史 /tmp/tf-msg.txt 外部依赖）：
    /// 覆盖标题、表格、代码块、列表与长段落，规模足以触发布局/滚动路径。
    static let markdownFixture = """
    ## 端口监听诊断结果

    当前主机共有 4 个对外监听端口，其中 2 个需要重点关注。

    | 端口 | 协议 | 进程 | 暴露范围 | 风险 |
    |---:|---|---|---|---|
    | 22 | TCP | sshd | 0.0.0.0 | 低 |
    | 80 | TCP | nginx | 0.0.0.0 | 低 |
    | 5432 | TCP | postgres | 0.0.0.0 | 中（应限制内网） |
    | 6379 | TCP | redis-server | 127.0.0.1 | 低 |

    ### 检查命令

    ```bash
    ss -lntp
    sudo ufw status verbose
    ```

    ### 观察

    1. PostgreSQL 监听在 `0.0.0.0:5432`，建议改为仅内网地址或加防火墙白名单。
    2. Redis 仅监听回环地址，当前无需调整。
    3. `sshd` 与 `nginx` 的暴露符合预期。

    ### 建议

    先确认业务侧是否依赖公网访问数据库；若不需要，修改 `postgresql.conf` 的
    `listen_addresses` 并重启服务，再验证应用连接。变更前请备份配置并选择维护窗口。

    以上结论基于当前时刻的监听状态，不代表历史暴露情况。如需要，我可以继续检查
    防火墙规则、连接来源分布与最近的认证失败记录。
    """
    
    @Test("真实流式生命周期各阶段：文档高度与内容高度是否同步")
    func turnLifecycleGeometry() throws {
        let model = TurnModel()

        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: CGSize(width: 420, height: 600)),
            styleMask: [.titled],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(
            rootView: TurnReproView(model: model).frame(width: 420, height: 600))
        window.setFrame(NSRect(origin: .zero, size: CGSize(width: 420, height: 600)), display: true)
        window.display()
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))

        let realMarkdown = Self.markdownFixture
        let longReasoning = String(repeating: "思考过程：先确认监听端口工具的输出格式，再区分对外暴露与本机回环。", count: 40)

        // 阶段 1：思考中（reasoning 展开，正文空）
        model.reasoning = longReasoning
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        print("[REPRO3] 思考中: \(Self.measure(window: window, contentHeight: model.measuredContentHeight))")

        // 阶段 2：正文开始（reasoning 自动收起 → 内容骤缩）
        model.content = "已通过 `ss` 读取当前监听状态。"
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        print("[REPRO3] 正文开始(reasoning收起): \(Self.measure(window: window, contentHeight: model.measuredContentHeight))")

        // 阶段 3：正文流式增长
        for chunk in stride(from: 100, through: 1500, by: 200) {
            let end = min(realMarkdown.count, chunk)
            model.content = String(realMarkdown.prefix(end))
            RunLoop.main.run(until: Date().addingTimeInterval(0.15))
        }
        model.content = realMarkdown
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        print("[REPRO3] 正文增长完: \(Self.measure(window: window, contentHeight: model.measuredContentHeight))")

        // 阶段 4：完成（isStreaming=false：reportBar 出现 + 非核心章节折叠）
        model.isStreaming = false
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        print("[REPRO3] 完成(折叠): \(Self.measure(window: window, contentHeight: model.measuredContentHeight))")

        // 最终阶段断言：文档高度与内容实测高度一致（实测含 12+8 padding）
        let final = Self.measure(window: window, contentHeight: model.measuredContentHeight)
        let docH = final.firstMatch(of: /docH=(\d+)/)
        #expect(docH != nil, "量测失败：\(final)")
        let measured = Int(model.measuredContentHeight)
        let docHeight = Int(docH?.1.description ?? "0") ?? 0
        let diff = docHeight - measured
        #expect(abs(diff) <= 6,
                "文档高度与内容不同步：docH=\(docHeight) contentH=\(measured) diff=\(diff) | \(final)")
        window.close()
    }
}
