import SwiftUI
import AppKit
import Testing

// MARK: - 滚动空白复现第二轮（v0.39.2 排查）
//
// 第一轮结论：纯 ScrollView+VStack 收缩后 documentView 高度正常同步（2150→1318），
// 幻影高度假设不成立。本轮按真实 app 的完整结构复现：
// ScrollViewReader + onChange 自动 scrollToBottom(withAnimation) + 探针锚点
// + 内容先增长（流式）后收缩（思考块收起 / 章节折叠），量测滚动偏移是否越界。

private final class StreamModel: ObservableObject {
    @Published var paragraphChunks: Int = 40
    @Published var showReasoning = true
}

/// 模拟真实 messageList 结构（含自动跟随 + 探针锚点 + 收缩重锚定）
private struct StreamReproView: View {
    @ObservedObject var model: StreamModel

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    Text(String(repeating: "正文段落内容，模拟诊断报告。", count: model.paragraphChunks))
                        .font(.system(size: 11.5))
                        .fixedSize(horizontal: false, vertical: true)
                    if model.showReasoning {
                        Text(String(repeating: "思考过程小字内容。", count: 300))
                            .font(.system(size: 9.5))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Text("17:47 复制回复")
                        .font(.system(size: 8.5))
                }
                .padding(12)
                .id("content")
            }
            .termFlowScrollViewNoBounceForRepro()
            .onChange(of: model.paragraphChunks) { _, _ in
                withAnimation(.easeOut(duration: 0.12)) {
                    proxy.scrollTo("content", anchor: .bottom)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// 复现用探针（与生产 TermFlowNoBounceAnchor 同逻辑，附诊断输出）
private struct ReproNoBounceAnchor: NSViewRepresentable {
    final class ProbeView: NSView {
        private var pollTask: Task<Void, Never>?
        @MainActor static var lastDiagnostics: String = ""

        func startPolling() {
            guard pollTask == nil else { return }
            pollTask = Task { [weak self] in
                while let view = self, !Task.isCancelled {
                    if let window = view.window, let root = window.contentView {
                        Self.apply(from: view, root: root)
                    }
                    try? await Task.sleep(for: .seconds(0.05))
                }
            }
        }

        /// 显式停止：视图拆卸 / 释放时取消轮询，避免测试结束后仍有 Task 存活。
        func stopPolling() {
            pollTask?.cancel()
            pollTask = nil
        }

        deinit {
            pollTask?.cancel()
        }

        static func apply(from view: NSView, root: NSView) {
            let anchorFrame = view.convert(view.bounds, to: nil)
            guard anchorFrame.width > 1, anchorFrame.height > 1 else { return }
            var best: (scroll: NSScrollView, area: CGFloat, exact: Bool)?
            func walk(_ node: NSView) {
                if let scroll = node as? NSScrollView {
                    let frame = scroll.convert(scroll.bounds, to: nil)
                    let intersection = anchorFrame.intersection(frame)
                    if !intersection.isEmpty {
                        let area = intersection.width * intersection.height
                        let exact = abs(frame.width - anchorFrame.width) < 2
                            && abs(frame.height - anchorFrame.height) < 2
                        if best == nil || (exact && !best!.exact) || area > best!.area {
                            best = (scroll, area, exact)
                        }
                    }
                }
                node.subviews.forEach(walk)
            }
            walk(root)
            guard let hit = best?.scroll else {
                lastDiagnostics = "no hit"
                return
            }
            if hit.verticalScrollElasticity != .none {
                hit.verticalScrollElasticity = .none
                hit.horizontalScrollElasticity = .none
            }
            if let doc = hit.documentView {
                let clip = hit.contentView
                let visible = hit.documentVisibleRect
                let maxOriginY = max(0, doc.bounds.height - visible.height
                                       + hit.contentInsets.top)
                let originY = clip.bounds.origin.y
                let overshoot = originY - maxOriginY
                if overshoot > 1 {
                    clip.setBoundsOrigin(NSPoint(x: clip.bounds.origin.x, y: maxOriginY))
                }
                lastDiagnostics = "flipped=\(doc.isFlipped) docH=\(Int(doc.bounds.height)) clipH=\(Int(clip.bounds.height)) originY=\(Int(originY)) maxY=\(Int(maxOriginY)) overshoot=\(Int(overshoot)) insets=\(hit.contentInsets) elastic=\(hit.verticalScrollElasticity == .none ? "none" : "auto") docClass=\(String(describing: type(of: doc)))"
            }
        }
    }

    func makeNSView(context: Context) -> NSView {
        let view = ProbeView()
        DispatchQueue.main.async {
            view.startPolling()
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        (nsView as? ProbeView)?.startPolling()
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: ()) {
        (nsView as? ProbeView)?.stopPolling()
    }
}

extension View {
    func termFlowScrollViewNoBounceForRepro() -> some View {
        background(
            ReproNoBounceAnchor()
                .allowsHitTesting(false)
        )
    }
}

@MainActor
struct ScrollStreamReproTests {

    @Test("流式增长后收缩：滚动偏移是否越界（真实结构复现）")
    func streamGrowThenShrink() throws {
        let model = StreamModel()
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: CGSize(width: 500, height: 600)),
            styleMask: [.titled],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(
            rootView: StreamReproView(model: model)
                .frame(width: 500, height: 600))
        window.setFrame(NSRect(origin: .zero, size: CGSize(width: 500, height: 600)), display: true)
        window.display()
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))

        // 不依赖轮询：直接找探针并调用 apply（与生产同一套量测/夹回逻辑）
        func findProbe(in view: NSView) -> ReproNoBounceAnchor.ProbeView? {
            if let probe = view as? ReproNoBounceAnchor.ProbeView { return probe }
            for sub in view.subviews {
                if let hit = findProbe(in: sub) { return hit }
            }
            return nil
        }

        // 模拟流式：内容增长（触发 onChange 自动滚到底）
        for _ in 0..<3 {
            model.paragraphChunks += 60
            RunLoop.main.run(until: Date().addingTimeInterval(0.15))
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        let probe = try #require(findProbe(in: window.contentView!), "探针未安装")
        ReproNoBounceAnchor.ProbeView.apply(from: probe, root: window.contentView!)
        print("[REPRO2] grow: \(ReproNoBounceAnchor.ProbeView.lastDiagnostics)")

        // 收缩：思考块收起
        model.showReasoning = false
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        ReproNoBounceAnchor.ProbeView.apply(from: probe, root: window.contentView!)
        let shrinkDiag = ReproNoBounceAnchor.ProbeView.lastDiagnostics
        print("[REPRO2] after shrink: \(shrinkDiag)")

        // 收缩后滚动偏移必须落在文档合法范围内（overshoot <= 1pt）
        let overshootToken = shrinkDiag
            .split(separator: " ")
            .first { $0.hasPrefix("overshoot=") }?
            .dropFirst("overshoot=".count)
        #expect(overshootToken != nil, "诊断缺失：\(shrinkDiag)")
        #expect(Int(overshootToken.map(String.init) ?? "999") ?? 999 <= 1,
                "滚动偏移越界：\(shrinkDiag)")
        window.close()
    }
}
