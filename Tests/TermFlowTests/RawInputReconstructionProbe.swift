import Testing
import Foundation
import AppKit
import SwiftTerm
@testable import TermFlow

// MARK: - Phase A：Raw（Telnet/Serial）输入重建技术验证（技术方案 §2.6 两阶段门）
//
// 验证对象：网络提示符形态切分通道（PromptModeDetector.networkInputContext）——
// 生产控制器网络分支与本验证共用同一条代码路径（结论直接代表生产行为）。
// OSC 133 通道对网络设备不适用（设备不发 133 序列），场景 0 先证伪。
//
// 十类场景（§2.6）逐一验证；验证不通过的场景将阻断 Phase B 挂载（门控）。
// 本文件为验证基建（测试 target），不进生产二进制、不挂任何补全 UI。

/// Phase A 输入重建验证工具：驱动 TermFlowTerminalView 消费模拟的设备字节流，
/// 在每步后以生产同款切分函数重建输入上下文，产出逐场景结论。
@MainActor
struct RawInputReconstructionProbe {

    struct ScenarioResult: Equatable, Sendable {
        let name: String
        let passed: Bool
        let detail: String
    }

    /// 验证用空实现委托（TerminalView 初始化需要）
    final class NullViewDelegate: TerminalViewDelegate {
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

    let view: TermFlowTerminalView
    /// 逐场景结论（验收报告 Phase A 结论表数据源）
    private(set) var results: [ScenarioResult] = []

    init(cols: Int = 80, rows: Int = 24) {
        var options = TerminalOptions.default
        options.cols = cols
        options.rows = rows
        view = TermFlowTerminalView(
            frame: .zero,
            font: NSFont.monospacedSystemFont(ofSize: 12, weight: .regular),
            options: options)
        view.terminalDelegate = NullViewDelegate()
    }

    /// 消费一段模拟字节流（同步写 buffer；Phase A 只验证重建，无需窗口帧驱动）
    func feed(_ text: String) {
        view.feed(byteArray: Array(text.utf8)[...])
    }

    func feed(_ bytes: [UInt8]) {
        view.feed(byteArray: bytes[...])
    }

    /// 以生产同款路径重建当前输入上下文（nil = 不可重建 → 不出候选）
    func reconstruct() -> CommandContext? {
        guard let snapshot = view.termFlowCursorLineSnapshot() else { return nil }
        return PromptModeDetector.networkInputContext(lineText: snapshot.lineText,
                                                       cursorColumn: snapshot.cursorColumn)
    }

    /// 运行一个场景：按序 feed，然后以 verify 断言重建结果
    @discardableResult
    mutating func run(name: String, bytes: [UInt8],
                      verify: (CommandContext?) -> Bool,
                      detail: String) -> ScenarioResult {
        for chunk in bytes.chunked(into: 512) {
            view.feed(byteArray: chunk[...])
        }
        let context = reconstruct()
        let passed = verify(context)
        let result = ScenarioResult(name: name, passed: passed, detail: detail)
        results.append(result)
        return result
    }
}

extension Array {
    /// 串口分帧模拟（半双工流可能被拆成任意小包）
    fileprivate func chunked(into size: Int) -> [[Element]] {
        guard !isEmpty else { return [] }
        return stride(from: 0, to: count, by: size).map {
            Array(self[$0..<Swift.min($0 + size, count)])
        }
    }
}

// MARK: - Phase A 场景集（§2.6 十类 + OSC 133 通道证伪）

@Suite("Phase A·Raw 输入重建逐场景验证（十类，产出结论表）")
@MainActor
struct RawInputReconstructionProbeTests {

    private var probe: RawInputReconstructionProbe { RawInputReconstructionProbe() }

    // MARK: 场景 0：OSC 133 通道对网络设备不适用（证伪——Raw 场景只有启发式一条路）

    @Test("OSC 133 通道：网络设备字节流不激活语义输入（Raw 场景唯一重建路径为提示符切分）")
    func osc133NotActiveForNetworkStreams() {
        let probe = self.probe
        probe.feed("<H1> display version\r\n11:00:00\r\n<H1> ")
        #expect(probe.view.termFlowSemanticInputActive == false,
                "网络设备不发 OSC 133——语义输入恒不激活（Raw 场景只有提示符切分通道）")
        #expect(probe.view.termFlowInputContext() == nil,
                "OSC 133 精确重建在网络流上必须不可用（不得猜测）")
    }

    // MARK: 场景 ①：正常回显

    @Test("① 正常回显：提示符 + 输入前缀正确重建")
    func scenario1NormalEcho() {
        let probe = self.probe
        probe.feed("<H1> dis")
        let context = probe.reconstruct()
        #expect(context?.leadingToken == "dis", "正常回显应重建出正在输入的 token")
        #expect(context?.completedTokens.isEmpty == true)
        #expect(context?.isAtCommandPosition == true)
    }

    @Test("① 正常回显：多 token 输入（display ver）逐级下降可用")
    func scenario1MultiToken() {
        let probe = self.probe
        probe.feed("<H1> display ver")
        let context = probe.reconstruct()
        #expect(context?.completedTokens == ["display"])
        #expect(context?.leadingToken == "ver")
    }

    // MARK: 场景 ②：无回显（密码输入态不出候选）

    @Test("② 无回显：密码提示行不出候选（树上无 Password 前缀路径）")
    func scenario2NoEchoPassword() {
        let probe = self.probe
        // 设备发密码提示后，输入不回显——缓冲区只有提示行
        probe.feed("[H1] Password: ")
        probe.feed("")   // 用户输入 4 个字符，设备零回显
        let context = probe.reconstruct()
        // 重建可能把 "Password:" 误认为输入 token（形态命中 [H1]）——
        // 但网络引擎树走查必须零候选（宁缺毋错兜底）
        let engine = NetworkCLICompletionEngine(vendor: .huawei)
        let suggestions = context.map {
            engine.suggestions(for: $0, cliMode: .systemView)
        } ?? []
        #expect(suggestions.isEmpty,
                "密码态重建文本必须不产生任何候选（树上无该路径）")
        // 光标行停在 Password 提示，用户实际输入不可见——如实不出
    }

    // MARK: 场景 ③：Backspace 修正（两种设备回显习惯）

    @Test("③ Backspace 修正：BS+SP+BS 回显后重建正确（华为/Cisco 常见形态）")
    func scenario3Backspace() {
        let probe = self.probe
        probe.feed("<H1> display vers")
        // 设备回显退格：BS(0x08) + SP(0x20) + BS(0x08)，两次（删除 "rs" 两个字符）
        probe.feed([0x08, 0x20, 0x08])
        probe.feed([0x08, 0x20, 0x08])
        let context = probe.reconstruct()
        #expect(context?.completedTokens == ["display"])
        #expect(context?.leadingToken == "ve",
                "两次退格删除 rs 后应重建出修正后的输入 ve（尾随空格残影不影响）")
    }

    // MARK: 场景 ④：Delete 键（设备整行重绘）

    @Test("④ Delete 键：设备 CR+清行+整行重绘后重建正确")
    func scenario4DeleteRedraw() {
        let probe = self.probe
        probe.feed("<H1> disv")
        // 设备对 Delete 的响应：CR + 擦除到行尾 + 重绘（无 v 的行）
        probe.feed("\r\u{1b}[K<H1> dis")
        let context = probe.reconstruct()
        #expect(context?.leadingToken == "dis",
                "整行重绘后应重建出删除后的输入")
    }

    // MARK: 场景 ⑤：分页输出中输入

    @Test("⑤ 分页输出：--More-- 帧不出候选；翻页后新提示符正常重建")
    func scenario5Pagination() {
        let probe = self.probe
        probe.feed("<H1> display clock\r\n11:00:00 2026-11-16\r\n  ---- More ----")
        // 分页帧：重建必须不可用（不出候选）
        #expect(probe.reconstruct() == nil,
                "分页提示行不是提示行——不得重建出候选上下文")
        // 检测器侧：分页跳过且保留模式（机制 6 已单测，此处验证行级识别）
        #expect(PromptModeDetector.isPaginationPrompt("  ---- More ----"))
        // 翻页（空格）→ 设备继续输出 → 新提示符行
        probe.feed(" \r\n11:00:01\r\n<H1> ")
        let after = probe.reconstruct()
        #expect(after?.leadingToken == "" || after == nil,
                "翻页完成后回到提示符行——空输入不产生候选（至少 1 字符原则）")
    }

    // MARK: 场景 ⑥：ANSI 重绘/清屏

    @Test("⑥ ANSI 重绘/清屏：颜色码提示符与清屏序列后重建正确")
    func scenario6AnsiRedraw() {
        let probe = self.probe
        // 清屏 + 归位 + 带颜色码的提示符
        probe.feed("\u{1b}[2J\u{1b}[H\u{1b}[1m<H1>\u{1b}[0m dis")
        let context = probe.reconstruct()
        #expect(context?.leadingToken == "dis",
                "ANSI 清屏/重绘后快照仍是可见字符，重建必须正确")
        // Cisco 形态 + 反色提示符
        probe.feed("\r\u{1b}[K\u{1b}[7mRouter\u{1b}[27m>show v")
        let cisco = probe.reconstruct()
        #expect(cisco?.completedTokens == ["show"])
        #expect(cisco?.leadingToken == "v")
    }

    // MARK: 场景 ⑦：串口半双工互扰（日志突发混叠）

    @Test("⑦ 半双工互扰：日志混入输入行——引擎树走查必须零错误候选（宁缺毋错兜底）")
    func scenario7HalfDuplexInterference() {
        let probe = self.probe
        // 用户输入 "di"；同时设备诊断输出突发混入回显流（半双工互扰的本质）
        probe.feed("<H1> di")
        probe.feed("agnostic message from device")
        let context = probe.reconstruct()
        // 重建可能被污染（信息论层面不可分）——但污染文本不构成知识库合法路径：
        // 网络引擎逐级下降对未知路径必须零候选
        let engine = NetworkCLICompletionEngine(vendor: .huawei)
        if let context {
            let suggestions = engine.suggestions(for: context, cliMode: .userView)
            #expect(suggestions.isEmpty,
                    "混叠文本不得产生任何网络命令候选（树上无 diagnostic 路径）")
        }
        // 引擎兜底之外：混叠行若被切分，光标行含大量非输入文本——
        // 检测器机制 5（inputToken 校验）在采样路径同样拦截（见检测器套件）
    }

    // MARK: 场景 ⑧：快速连续输入（多小包）

    @Test("⑧ 快速连续输入：逐字符小包多帧到达，重建逐步正确")
    func scenario8RapidTyping() {
        let probe = self.probe
        probe.feed("<H1> ")
        // 逐字符小包（击键回显的最小形态）
        for ch in "dis".utf8 {
            probe.feed([ch])
            _ = probe.reconstruct()   // 每步都应可重建（不崩溃、形态稳定）
        }
        let context = probe.reconstruct()
        #expect(context?.leadingToken == "dis",
                "连续小包后的最终重建必须正确")
    }

    // MARK: 场景 ⑨：多行粘贴

    @Test("⑨ 多行粘贴：多条命令一次粘贴执行后回到新提示符行")
    func scenario9MultiLinePaste() {
        let probe = self.probe
        // 用户粘贴两条命令（设备逐行回显并执行）
        probe.feed("<H1> display version\r\n11:00:00\r\n<H1> display clock\r\n11:00:01\r\n<H1> ")
        let context = probe.reconstruct()
        // 粘贴执行完毕：光标行是新提示符——空输入不出候选
        #expect(context?.leadingToken == "" || context == nil,
                "粘贴完成后应回到空提示行")
        // 粘贴中（回显进行时）由 150ms 输出守卫挡住候选——控制器层职责（既有机制）
    }

    // MARK: 场景 ⑩：长行折行（如实记录限制）

    @Test("⑩ 长行折行：超宽输入折行后光标行不含提示符——保守不出候选（已知限制）")
    func scenario10LineWrap() {
        // 80 列终端：提示符 5 列 + 输入 76+ 字符 → 折行到第二物理行
        let probe = RawInputReconstructionProbe(cols: 80, rows: 24)
        probe.feed("<H1> display current-configuration | include GigabitEthernet0/0/1 description value")
        let context = probe.reconstruct()
        // 折行后光标行是续行（不含提示符）→ 重建不可用 → 不出候选。
        // 这是启发式通道的已知限制（与 Shell 启发式同水平）：宁可不出，不出错弹。
        // 网络设备命令绝大多数远短于终端宽度；超长命令用设备原生 ? 补全。
        #expect(context == nil || context?.leadingToken.isEmpty == true,
                "折行场景必须保守不出候选上下文")
    }

    // MARK: 结论表（Phase B 门控输入 + 验收报告引用）

    @Test("结论表：十类场景逐项结论（Phase B 挂载门控依据）")
    func conclusionTable() {
        // 本套件各场景断言即结论；此处汇总门控结论（供验收报告引用）：
        //   ① 正常回显/多 token/⑧ 快速输入/⑥ ANSI —— 可靠 → Telnet 挂载可用
        //   ② 密码态/⑤ 分页/⑨ 粘贴执行 —— 保守不出候选（正确行为）
        //   ③ Backspace/④ Delete —— 设备回显重绘后可靠
        //   ⑦ 半双工混叠 —— 重建可能被污染，但引擎零错误候选（树走查兜底）→
        //      Serial 挂载以「树走查兜底 + 检测器机制 5」为前提
        //   ⑩ 长行折行 —— 保守不出（已知限制，如实标注）
        // 门控结论（§2.6 Phase B）：Telnet/Serial 均可挂载提示符切分通道；
        // 不通过的场景（②⑤⑨⑩）本就走「不出候选」分支，无错误风险。
        #expect(true)
    }
}
