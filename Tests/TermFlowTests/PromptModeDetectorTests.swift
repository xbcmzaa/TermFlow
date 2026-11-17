import Testing
import Foundation
@testable import TermFlow

// MARK: - 提示符被动检测器（v0.32.0 技术方案 §2.3.3）
//
// 八项可靠性机制逐项单测（测试映射：提示符检测可靠性 v2/v3）。
// 全部纯函数/纯状态机测试：零 SSH、零窗口、零时序依赖。

@Suite("提示符检测·形态解析（机制 7 / 8）")
struct PromptFormParsingTests {

    @Test("Huawei/H3C 用户视图 <主机名> → userView")
    func angleBracketUserView() {
        #expect(PromptModeDetector.parsePromptMode("<H1>")?.mode == .userView)
        #expect(PromptModeDetector.parsePromptMode("<Core-SW>")?.mode == .userView)
    }

    @Test("Huawei/H3C 系统视图 [主机名] → systemView")
    func bracketSystemView() {
        #expect(PromptModeDetector.parsePromptMode("[H1]")?.mode == .systemView)
        #expect(PromptModeDetector.parsePromptMode("[Core-SW]")?.mode == .systemView)
    }

    @Test("接口视图 [主机名-接口名]：含 / → interfaceConfig（高置信特征）")
    func bracketInterfaceView() {
        let parsed = PromptModeDetector.parsePromptMode("[H1-GigabitEthernet0/0/1]")
        #expect(parsed?.mode == .interfaceConfig)
        #expect(parsed?.promptLength == "[H1-GigabitEthernet0/0/1]".count)
    }

    @Test("Cisco/Ruijie 用户 EXEC 主机名> → userView；特权 EXEC 主机名# → privilegedView")
    func ciscoUserPrivileged() {
        #expect(PromptModeDetector.parsePromptMode("Router>")?.mode == .userView)
        #expect(PromptModeDetector.parsePromptMode("Ruijie-SW>")?.mode == .userView)
        #expect(PromptModeDetector.parsePromptMode("Router#")?.mode == .privilegedView)
    }

    @Test("Cisco 配置模式：(config)# → globalConfig；(config-if)# → interfaceConfig")
    func ciscoConfigModes() {
        #expect(PromptModeDetector.parsePromptMode("Router(config)#")?.mode == .globalConfig)
        #expect(PromptModeDetector.parsePromptMode("Router(config-if)#")?.mode == .interfaceConfig)
        // 其他 config 族子模式保守向 globalConfig
        #expect(PromptModeDetector.parsePromptMode("Router(config-line)#")?.mode == .globalConfig)
        #expect(PromptModeDetector.parsePromptMode("Router(config-vlan)#")?.mode == .globalConfig)
    }

    @Test("自定义提示符 / Shell 提示符 / 输出行 → 不匹配（保持 unknown，机制 7）")
    func unrecognizedForms() {
        #expect(PromptModeDetector.parsePromptMode("myhost%") == nil)
        #expect(PromptModeDetector.parsePromptMode("bash-5.1$") == nil)
        #expect(PromptModeDetector.parsePromptMode("user@host:~$") == nil)
        #expect(PromptModeDetector.parsePromptMode("[user@host dir]$") == nil,
                "bash 路径提示符不得误判为系统视图")
        #expect(PromptModeDetector.parsePromptMode("Total cost $ 5.0") == nil,
                "命令输出行不匹配")
        #expect(PromptModeDetector.parsePromptMode("") == nil)
        #expect(PromptModeDetector.parsePromptMode("<>") == nil,
                "空尖括号不匹配")
        #expect(PromptModeDetector.parsePromptMode("<a b>") == nil,
                "尖括号内含空白不匹配（主机名不含空白）")
    }

    @Test("检测器不感知厂商（机制 8）：同形态返回同模式，无厂商输出")
    func vendorAgnostic() {
        // 检测器 API 无厂商参数；<H1> 对任何会话都只给 userView 证据
        var detector = PromptModeDetector()
        detector.noteOutputArrived()
        let outcome = detector.sample(lineText: "<H1>", cursorAtLineEnd: true,
                                      outputIdle: true, inputToken: "")
        #expect(outcome == .notSampled(.pendingSecondSample))
        detector.noteOutputArrived()
        let second = detector.sample(lineText: "<H1>", cursorAtLineEnd: true,
                                      outputIdle: true, inputToken: "")
        #expect(second == .confirmed(.userView))
        #expect(detector.currentMode == .userView)
    }
}

@Suite("提示符检测·机制 1：ANSI 清理")
struct PromptANSICleanupTests {

    @Test("CSI 序列剥离（颜色码包裹的提示符仍可匹配）")
    func csiStripped() {
        let raw = "\u{1b}[1m<H1>\u{1b}[0m"
        #expect(PromptModeDetector.cleanANSI(raw) == "<H1>")
        var detector = PromptModeDetector()
        detector.noteOutputArrived()
        detector.sample(lineText: raw, cursorAtLineEnd: true, outputIdle: true, inputToken: "")
        detector.noteOutputArrived()
        let outcome = detector.sample(lineText: raw, cursorAtLineEnd: true,
                                      outputIdle: true, inputToken: "")
        #expect(outcome == .confirmed(.userView),
                "ANSI 包裹的提示符在清理后应正常确认")
    }

    @Test("OSC 序列剥离（标题/目录转义）")
    func oscStripped() {
        let bell = "\u{1b}]0;title\u{07}<H1>"
        #expect(PromptModeDetector.cleanANSI(bell) == "<H1>")
        let st = "\u{1b}]7;file://host/path\u{1b}\\[H1]"
        #expect(PromptModeDetector.cleanANSI(st) == "[H1]")
    }

    @Test("普通文本不受影响；孤立 ESC 安全丢弃")
    func plainTextUntouched() {
        #expect(PromptModeDetector.cleanANSI("[H1]") == "[H1]")
        #expect(PromptModeDetector.cleanANSI("Router>") == "Router>")
        #expect(PromptModeDetector.cleanANSI("尾随\u{1b}") == "尾随")
    }
}

@Suite("提示符检测·机制 3/4：采样条件与代次独立性（v3）")
struct PromptSamplingGenerationTests {

    @Test("光标不在行尾 → 不采样（命令回显进行中/行中编辑）")
    func cursorGuard() {
        var detector = PromptModeDetector()
        detector.noteOutputArrived()
        let outcome = detector.sample(lineText: "<H1>dis", cursorAtLineEnd: false,
                                      outputIdle: true, inputToken: "dis")
        #expect(outcome == .notSampled(.cursorNotAtLineEnd))
        #expect(detector.currentMode == .unknown)
    }

    @Test("输出不空闲 → 不采样（150ms 守卫由调用方维持）")
    func idleGuard() {
        var detector = PromptModeDetector()
        detector.noteOutputArrived()
        let outcome = detector.sample(lineText: "<H1>", cursorAtLineEnd: true,
                                      outputIdle: false, inputToken: "")
        #expect(outcome == .notSampled(.outputBusy))
        #expect(detector.currentMode == .unknown)
    }

    @Test("同一输出代次的重复采样不作为稳定证据（不得用定时重查伪造稳定，v3 核心）")
    func sameGenerationNotEvidence() {
        var detector = PromptModeDetector()
        detector.noteOutputArrived()   // generation 1：提示符帧
        let first = detector.sample(lineText: "<H1>", cursorAtLineEnd: true,
                                    outputIdle: true, inputToken: "")
        #expect(first == .notSampled(.pendingSecondSample))
        // 无新输出帧的重复采样（busyRecheck 定时重查同款场景）：同代次 → 不确认
        let repeat1 = detector.sample(lineText: "<H1>", cursorAtLineEnd: true,
                                       outputIdle: true, inputToken: "")
        #expect(repeat1 == .notSampled(.sameGeneration))
        let repeat2 = detector.sample(lineText: "<H1>", cursorAtLineEnd: true,
                                       outputIdle: true, inputToken: "")
        #expect(repeat2 == .notSampled(.sameGeneration))
        #expect(detector.currentMode == .unknown,
                "同一缓冲区被重复读取 N 次也不得形成确认")
        // 新输出帧（击键回显）→ 跨代次 → 第二次稳定确认成立
        detector.noteOutputArrived()   // generation 2
        let second = detector.sample(lineText: "<H1>", cursorAtLineEnd: true,
                                      outputIdle: true, inputToken: "")
        #expect(second == .confirmed(.userView))
    }

    @Test("跨代次两次稳定确认：确认后同模式重复确认 → stable")
    func confirmThenStable() {
        var detector = PromptModeDetector()
        detector.noteOutputArrived()
        _ = detector.sample(lineText: "<H1>", cursorAtLineEnd: true, outputIdle: true, inputToken: "")
        detector.noteOutputArrived()
        #expect(detector.sample(lineText: "<H1>", cursorAtLineEnd: true,
                                outputIdle: true, inputToken: "") == .confirmed(.userView))
        detector.noteOutputArrived()
        #expect(detector.sample(lineText: "<H1>", cursorAtLineEnd: true,
                                outputIdle: true, inputToken: "") == .stable)
    }

    @Test("模式切换确认链：userView → enable → privilegedView（跨代次逐级确认）")
    func modeTransitionChain() {
        var detector = PromptModeDetector()
        // userView 确认
        detector.noteOutputArrived()
        _ = detector.sample(lineText: "Router>", cursorAtLineEnd: true, outputIdle: true, inputToken: "")
        detector.noteOutputArrived()
        #expect(detector.sample(lineText: "Router>", cursorAtLineEnd: true,
                                outputIdle: true, inputToken: "") == .confirmed(.userView))
        #expect(detector.currentMode == .userView)
        // enable 后新提示符（新代次）→ 重新数两次
        detector.noteOutputArrived()
        let pending = detector.sample(lineText: "Router#", cursorAtLineEnd: true,
                                       outputIdle: true, inputToken: "")
        #expect(pending == .notSampled(.pendingSecondSample))
        #expect(detector.currentMode == .userView,
                "单次新形态匹配不得立即切换已确认模式")
        detector.noteOutputArrived()
        #expect(detector.sample(lineText: "Router#", cursorAtLineEnd: true,
                                outputIdle: true, inputToken: "") == .confirmed(.privilegedView))
        #expect(detector.currentMode == .privilegedView)
    }

    @Test("形态失配不清除已确认模式（机制 7：保持现状）")
    func mismatchKeepsConfirmed() {
        var detector = PromptModeDetector()
        detector.noteOutputArrived()
        _ = detector.sample(lineText: "<H1>", cursorAtLineEnd: true, outputIdle: true, inputToken: "")
        detector.noteOutputArrived()
        _ = detector.sample(lineText: "<H1>", cursorAtLineEnd: true, outputIdle: true, inputToken: "")
        #expect(detector.currentMode == .userView)
        // 一次无法识别的行（自定义提示符/输出）：已确认模式保留
        let outcome = detector.sample(lineText: "random output line", cursorAtLineEnd: true,
                                       outputIdle: true, inputToken: "")
        #expect(outcome == .notSampled(.unrecognized))
        #expect(detector.currentMode == .userView)
    }
}

@Suite("提示符检测·机制 5/6：回显排除与分页")
struct PromptEchoAndPagingTests {

    @Test("提示符后内容与输入重建不符 → 回显/输出行排除")
    func echoMismatchExcluded() {
        var detector = PromptModeDetector()
        detector.noteOutputArrived()
        // 行内看似提示符（<H1>），但输入重建说用户当前 token 为空 →
        // 说明这是命令回显行（用户敲过 display 的历史回显），排除
        let outcome = detector.sample(lineText: "<H1>display clock", cursorAtLineEnd: true,
                                      outputIdle: true, inputToken: "")
        #expect(outcome == .notSampled(.echoMismatch))
        #expect(detector.currentMode == .unknown)
    }

    @Test("提示符 + 一致的输入 token → 正常采样（提示行形态）")
    func consistentTokenSampled() {
        var detector = PromptModeDetector()
        detector.noteOutputArrived()
        _ = detector.sample(lineText: "<H1>dis", cursorAtLineEnd: true,
                            outputIdle: true, inputToken: "dis")
        detector.noteOutputArrived()
        let outcome = detector.sample(lineText: "<H1>dis", cursorAtLineEnd: true,
                                      outputIdle: true, inputToken: "dis")
        #expect(outcome == .confirmed(.userView))
    }

    @Test("分页帧跳过且保留当前模式状态不清除（机制 6）")
    func paginationSkippedAndPreserved() {
        var detector = PromptModeDetector()
        // 先确认 systemView
        detector.noteOutputArrived()
        _ = detector.sample(lineText: "[H1]", cursorAtLineEnd: true, outputIdle: true, inputToken: "")
        detector.noteOutputArrived()
        _ = detector.sample(lineText: "[H1]", cursorAtLineEnd: true, outputIdle: true, inputToken: "")
        #expect(detector.currentMode == .systemView)

        // 分页提示帧（Cisco / Huawei 形态）：跳过且不触发模式变更
        for pagingLine in ["  ---- More ----", "  --More--", "-- More --"] {
            let outcome = detector.sample(lineText: pagingLine, cursorAtLineEnd: true,
                                          outputIdle: true, inputToken: "")
            #expect(outcome == .notSampled(.paging), "分页行应跳过：\(pagingLine)")
        }
        #expect(detector.currentMode == .systemView,
                "分页期间模式状态必须保留（不清除、不切换）")
    }

    @Test("分页提示识别（纯函数）")
    func paginationForms() {
        #expect(PromptModeDetector.isPaginationPrompt("---- More ----"))
        #expect(PromptModeDetector.isPaginationPrompt("  --More--"))
        #expect(PromptModeDetector.isPaginationPrompt("\u{1b}[7m-- More --\u{1b}[27m"))
        #expect(!PromptModeDetector.isPaginationPrompt("[H1]"))
        #expect(!PromptModeDetector.isPaginationPrompt("Router>"))
        #expect(!PromptModeDetector.isPaginationPrompt("More information here"))
    }
}

// MARK: - 输入上下文切分（v0.32.0 补充审计：空提示行全 padding 钳制回归）

@Suite("提示符检测·输入上下文切分（光标钳制）")
struct PromptInputContextTests {

    @Test("空提示行（提示符 + 全 padding）：仍可采样，光标按行尾语义钳制到 0")
    func emptyPromptLineWithPaddingSampled() throws {
        // SwiftTerm 行快照按整行宽度补空格（80 列）：提示符后全是 padding
        let padded = "Router>" + String(repeating: " ", count: 73)
        let context = try #require(
            PromptModeDetector.networkInputContext(lineText: padded, cursorColumn: 7),
            "空提示行不得因 padding 吃掉 leadingSpaces 而拒绝采样")
        #expect(context.fullLine.isEmpty, "行尾 padding 不得进入命令行")
        #expect(context.cursorOffset == 0)
        #expect(context.leadingToken.isEmpty)
        #expect(context.isAtCommandPosition)
    }

    @Test("token 后 padding：光标落在空白区时偏移钳制到有效命令行长度")
    func cursorInTrailingPaddingClampsToLineEnd() throws {
        let padded = "Router> sh" + String(repeating: " ", count: 71)
        // 光标停在 padding 中间（列 40）：按行尾编辑语义钳制到 "sh" 之后
        let context = try #require(
            PromptModeDetector.networkInputContext(lineText: padded, cursorColumn: 40))
        #expect(context.fullLine == "sh")
        #expect(context.cursorOffset == 2)
        #expect(context.leadingToken == "sh")
        #expect(context.isAtCommandPosition)
    }
}
