import SwiftUI
import AppKit
import Testing

// MARK: - 滚动空白复现（v0.39.2 排查）
//
// 用户反复反馈：AI 会话滚到「底部」后，最后一条消息下方残留一段滚不回去的空白。
// 已排除：LazyVStack 估算高度（改 VStack 无效）、橡皮筋（elasticity none 无效）、
// 越界偏移（夹回无效）。剩余假设：内容高度收缩（思考块收起 / 章节自动折叠）后，
// SwiftUI 桥接的 NSScrollView documentView 高度不同步收缩——文档底部残留一段
// 「有文档高度、无真实内容」的幻影区域，滚到文档底就是空白。
// 本测试用真实窗口 + 真实 SwiftUI ScrollView 验证该假设，并验证候选修复。

/// 外部可翻转状态的复现视图：观察模型保证窗口内的 SwiftUI 能收到更新
private final class ShrinkModel: ObservableObject {
    @Published var showBlock = true
}

private struct ShrinkReproView: View {
    @ObservedObject var model: ShrinkModel
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                Text(String(repeating: "这是正文段落，模拟诊断报告的长内容。", count: 200))
                    .font(.system(size: 11.5))
                    .fixedSize(horizontal: false, vertical: true)
                if model.showBlock {
                    // 模拟思考过程块：流式时展开、出正文后收起（结构移除）
                    Text(String(repeating: "这是思考过程的小字内容。", count: 300))
                        .font(.system(size: 9.5))
                        .fixedSize(horizontal: false, vertical: true)
                }
                Text("17:47 复制回复")
                    .font(.system(size: 8.5))
            }
            .padding(12)
        }
    }
}

@MainActor
private func makeWindow(size: CGSize, rootView: some View) -> NSWindow {
    let window = NSWindow(
        contentRect: NSRect(origin: .zero, size: size),
        styleMask: [.titled],
        backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = NSHostingView(
        rootView: rootView.frame(width: size.width, height: size.height))
    window.setFrame(NSRect(origin: .zero, size: size), display: true)
    window.display()
    return window
}

@MainActor
private func findScrollView(in view: NSView) -> NSScrollView? {
    if let scroll = view as? NSScrollView { return scroll }
    for sub in view.subviews {
        if let hit = findScrollView(in: sub) { return hit }
    }
    return nil
}

@MainActor
private func pump(_ seconds: TimeInterval) {
    RunLoop.main.run(until: Date().addingTimeInterval(seconds))
}

@MainActor
struct ScrollShrinkReproTests {

    @Test("内容收缩后 documentView 高度是否同步（幻影空白复现）")
    func documentHeightSyncsAfterShrink() throws {
        let model = ShrinkModel()
        let window = makeWindow(
            size: CGSize(width: 500, height: 600),
            rootView: ShrinkReproView(model: model))
        pump(0.3)

        let scroll = try #require(findScrollView(in: window.contentView!), "找不到 NSScrollView")
        let doc = try #require(scroll.documentView)
        let docHeightBefore = doc.frame.height
        let visibleHeight = scroll.documentVisibleRect.height
        // 内容远超视口时，文档高度 = 内容真实高度
        #expect(docHeightBefore > visibleHeight + 100,
                "前置条件：内容应远高于视口（doc=\(docHeightBefore), visible=\(visibleHeight)）")

        // 收缩：移除思考块（对应「思考块收起 / 章节自动折叠」）
        model.showBlock = false
        pump(0.3)

        let docHeightAfter = doc.frame.height
        // 若文档高度不同步收缩，即为幻影空白根因
        let shrank = docHeightAfter < docHeightBefore - 50
        if !shrank {
            // 记录幻影大小
            print("[REPRO] doc height NOT synced: before=\(docHeightBefore) after=\(docHeightAfter) phantom=\(docHeightBefore - docHeightAfter)")
        }

        // 修复候选 A：强制 AppKit 重新布局后文档高度是否恢复同步
        doc.needsLayout = true
        window.contentView?.layoutSubtreeIfNeeded()
        pump(0.1)
        let docHeightAfterForceLayout = doc.frame.height

        print("[REPRO] before=\(docHeightBefore) afterShrink=\(docHeightAfter) afterForceLayout=\(docHeightAfterForceLayout)")
        // 断言：收缩后文档高度必须跟随收缩（无论是否需要强制布局）
        #expect(doc.frame.height < docHeightBefore - 50,
                "文档高度未跟随内容收缩：before=\(docHeightBefore) after=\(doc.frame.height)")
    }
}
