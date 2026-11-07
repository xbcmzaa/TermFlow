import Testing
import Foundation
import AppKit
import SwiftTerm
@testable import XTerm

// MARK: - 补全桥与控制器 P2/P3：OSC 133 重建 / 光标行启发式 / 填入字节
//
// 桥测试直接实例化 TerminalView（无 SSH、无窗口，与 SnapshotRenderTests 同模式），
// feed 真实 Shell 字节流验证 TermFlow fork 桥的行为契约。

@Suite("补全桥·vendored TermFlow 桥")
@MainActor
struct InputContextBridgeTests {

    /// 空实现委托：TerminalView 初始化/解析路径需要一个委托对象
    private final class NullViewDelegate: TerminalViewDelegate {
        func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {}
        func setTerminalTitle(source: TerminalView, title: String) {}
        func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
        func send(source: TerminalView, data: ArraySlice<UInt8>) {}
        func scrolled(source: TerminalView, position: Double) {}
        func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {}
        func bell(source: TerminalView) {}
        func clipboardCopy(source: TerminalView, content: Data) {}
        func clipboardRead(source: TerminalView) -> Data? { nil }
        func kittyClipboardCapabilities(source: TerminalView) -> KittyClipboardCapabilities { [] }
        func kittyClipboardAvailableMimeTypes(source: TerminalView, location: KittyClipboardLocation) -> [String]? { nil }
        func kittyClipboardRead(source: TerminalView, location: KittyClipboardLocation, mimeType: String) -> KittyClipboardReadResult? { nil }
        func kittyClipboardWrite(source: TerminalView, location: KittyClipboardLocation, content: KittyClipboardWriteContent) -> KittyClipboardWriteResult { .unsupported }
        func kittyClipboardRequestPermission(source: TerminalView, request: KittyClipboardPermissionRequest) -> KittyClipboardPermissionResult { .deny }
        func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) {}
        func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
    }

    private func makeView(cols: Int = 80, rows: Int = 24) -> TerminalView {
        var options = TerminalOptions.default
        options.cols = cols
        options.rows = rows
        let view = TerminalView(
            frame: NSRect(x: 0, y: 0, width: 560, height: 320),
            font: NSFont.monospacedSystemFont(ofSize: 12, weight: .regular),
            options: options
        )
        view.terminalDelegate = NullViewDelegate()
        return view
    }

    private func feed(_ view: TerminalView, _ text: String) {
        view.feed(byteArray: Array(text.utf8)[...])
    }

    @Test("OSC133 激活后输入上下文重建（含光标偏移）")
    func integratedInputContext() throws {
        let view = makeView()
        feed(view, "\u{1b}]133;A\u{7}user@host ~ % \u{1b}]133;B\u{7}ls")
        #expect(view.termFlowSemanticInputActive, "OSC 133 后应处于集成输入态")
        let ctx = try #require(view.termFlowInputContext())
        #expect(ctx.commandLine == "ls")
        #expect(ctx.cursorOffset == 2, "光标应在 ls 之后")
        // ← 左移一格：光标停在 l 与 s 之间
        feed(view, "\u{1b}[D")
        let moved = try #require(view.termFlowInputContext())
        #expect(moved.commandLine == "ls", "光标右侧内容不丢失")
        #expect(moved.cursorOffset == 1)
    }

    @Test("退格残影 trim 与 ZLE 整行重绘")
    func backspaceAndRedraw() throws {
        let view = makeView()
        feed(view, "\u{1b}]133;A\u{7}% \u{1b}]133;B\u{7}ls")
        // 行尾退格：BS+空格+BS 留下 input 标记的空格残影 → 重建应为 "l"
        feed(view, "\u{8} \u{8}")
        let afterBS = try #require(view.termFlowInputContext())
        #expect(afterBS.commandLine == "l")
        // ZLE 清行重绘 + 新 133 组
        feed(view, "\u{1b}[2K\r\u{1b}]133;A\u{7}% \u{1b}]133;B\u{7}git stat")
        let redrawn = try #require(view.termFlowInputContext())
        #expect(redrawn.commandLine == "git stat")
        #expect(redrawn.cursorOffset == 8)
    }

    @Test("无 shell 集成：精确重建不可用 → 光标行快照可读")
    func heuristicFallback() throws {
        let view = makeView()
        feed(view, "user@host:~$ ls")
        #expect(!view.termFlowSemanticInputActive, "无 OSC 133 不应判为集成态")
        #expect(view.termFlowInputContext() == nil, "无集成时精确重建应返回 nil")
        // 快照为整行定宽文本（尾部空 cell 输出空格）——启发式/解析器按空白切分，无影响
        let snapshot = try #require(view.termFlowCursorLineSnapshot())
        #expect(snapshot.lineText.trimmingCharacters(in: .whitespaces) == "user@host:~$ ls")
        #expect(snapshot.cursorColumn == 15)
        // 端到端：启发式数据 → 解析器 → 正在输入 "ls"
        let promptEnd = try #require(SuggestionController.promptEndColumn(in: snapshot.lineText))
        let line = snapshot.lineText
        let start = line.utf16.index(line.startIndex, offsetBy: promptEnd)
        let parsed = CommandContextParser.parse(line: String(line[start...]),
                                                 cursorOffset: snapshot.cursorColumn - promptEnd)
        #expect(parsed.leadingToken == "ls")
        #expect(parsed.isAtCommandPosition)
    }

    @Test("全屏程序：alternate screen 检测")
    func alternateScreen() {
        let view = makeView()
        feed(view, "\u{1b}]133;A\u{7}% \u{1b}]133;B\u{7}vim")
        #expect(!view.termFlowIsAlternateScreen)
        feed(view, "\u{1b}[?1049h")
        #expect(view.termFlowIsAlternateScreen, "进入 vim 应检测到 alternate screen")
        feed(view, "\u{1b}[?1049l")
        #expect(!view.termFlowIsAlternateScreen)
    }

    @Test("多行续行：重建跨行内容")
    func continuation() throws {
        let view = makeView()
        feed(view, "\u{1b}]133;A\u{7}% \u{1b}]133;B\u{7}echo a \\\r\n")
        feed(view, "\u{1b}]133;A;k=s\u{7}> \u{1b}]133;B\u{7}b")
        let ctx = try #require(view.termFlowInputContext())
        #expect(ctx.commandLine.hasPrefix("echo a \\"), "续行内容应保留：\(ctx.commandLine)")
        #expect(ctx.commandLine.hasSuffix("b"))
    }
}

@Suite("补全控制器·启发式与填入")
struct SuggestionControllerTests {

    // MARK: - prompt 结束列启发式（降级模式核心）

    @Test("常见 prompt 形态识别")
    func promptEndDetection() {
        #expect(SuggestionController.promptEndColumn(in: "user@host:~$ ls") == 13,
                "$ 后空格即输入起点")
        #expect(SuggestionController.promptEndColumn(in: "host % git") == 7)
        #expect(SuggestionController.promptEndColumn(in: "root# ") == 6)
        #expect(SuggestionController.promptEndColumn(in: "➜  tmp ls") == 3,
                "oh-my-zsh 箭头后两个空格都吃掉")
        #expect(SuggestionController.promptEndColumn(in: "[root@host ~]# cmd") == 15)
        #expect(SuggestionController.promptEndColumn(in: "") == nil, "空行无 prompt")
        #expect(SuggestionController.promptEndColumn(in: "hello world") == nil,
                "输出行（无标记）不应误判")
    }

    @Test("输出行歧义边界锁定（行为靠三级守卫兜底）")
    func outputLineFalsePositive() {
        // "cost $ 5" 这类输出行在行内容上与真 prompt 不可分——启发式会给出
        // 一个位置，这是已知边界；运行期由「shell 空闲 150ms + 光标行 + 光标列
        // 在其后」三级守卫把误弹窗概率压到极低。此用例锁定行为防意外漂移。
        #expect(SuggestionController.promptEndColumn(in: "cost $ 5") == 7)
        // 紧贴标记的非空格（如 "$5"）不构成 prompt
        #expect(SuggestionController.promptEndColumn(in: "price is $5.00 total") == nil)
    }

    // MARK: - 填入字节（任务书红线：只填入不执行）

    @Test("前缀候选：只追加差异字节")
    func acceptPrefixCandidate() {
        // 已输入 "ls" → 接受 "lsof"：发送 "of"
        let payload = SuggestionController.acceptPayload(leading: "ls", target: "lsof", trailingSpace: true)
        #expect(payload == Array("of ".utf8))
        // Tab 补全不加空格
        let tab = SuggestionController.acceptPayload(leading: "ls", target: "lsof", trailingSpace: false)
        #expect(tab == Array("of".utf8))
        // 完整接受目标（已输入与候选一致）→ 只剩尾随空格
        let same = SuggestionController.acceptPayload(leading: "docker", target: "docker", trailingSpace: true)
        #expect(same == Array(" ".utf8))
    }

    @Test("非前缀候选（模糊命中）：DEL 清空后插入全名")
    func acceptFuzzyCandidate() {
        // 已输入 "dker" → 接受 "docker"：4×DEL + docker
        let payload = SuggestionController.acceptPayload(leading: "dker", target: "docker", trailingSpace: false)
        #expect(payload == Array("\u{7f}\u{7f}\u{7f}\u{7f}docker".utf8))
    }

    @Test("空输入与中文 token 的 UTF-16 计数")
    func utf16Counting() {
        let empty = SuggestionController.acceptPayload(leading: "", target: "ls", trailingSpace: true)
        #expect(empty == Array("ls ".utf8))
        let cjk = SuggestionController.acceptPayload(leading: "你a", target: "ls", trailingSpace: false)
        #expect(cjk == Array("\u{7f}\u{7f}ls".utf8), "按 UTF-16 单元数发 DEL（'你' 占 1 单元）")
    }
}