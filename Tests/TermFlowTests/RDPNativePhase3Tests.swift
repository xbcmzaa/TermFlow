import Testing
import AppKit
import Carbon
import TermFlowFreeRDP
@testable import TermFlow

/// Phase 3：剪贴板（cliprdr UTF-8 文本双向）+ Unicode 键盘（IME/未映射键）。
///
/// 测试边界：
/// - 键盘路由：断言 RDPMetalView 的 scancode 直通 vs Unicode 路径分发
///   （engine.debugScancodeKeyEvents / debugUnicodeKeyEvents 观测计数）；
/// - IME 链路本身（TSM → setMarkedText → insertText）依赖真实输入法环境，
///   测试中 pendingEvent 经 keyDown 设置后手动调 insertText——路由逻辑
///   与 IME 环境解耦；
/// - NSPasteboard 真实写入不测（避免污染用户系统剪贴板）——远程→Mac 同步
///   由真机验收覆盖；C 层 API 的空指针安全（引擎未连接/已销毁）在此验证。
@MainActor
@Suite(.serialized)  // 引擎线程与 freerdp 全局初始化：并发起多引擎会竞态
final class RDPNativePhase3Tests {

    // MARK: - 工具

    private func makeEngine() -> RDPNativeEngine {
        var config = SessionConfig()
        config.host = "127.0.0.1"
        config.port = 1  // 不可达：引擎走 connecting → failed，不影响路由测试
        config.proto = .rdp
        return RDPNativeEngine(config: config, username: "u", domain: nil,
                               password: "p", fingerprint: nil,
                               initialSize: CGSize(width: 640, height: 480))
    }

    private func makeKeyEvent(_ keyCode: UInt16, chars: String,
                              type: NSEvent.EventType = .keyDown,
                              mods: NSEvent.ModifierFlags = []) -> NSEvent {
        NSEvent.keyEvent(with: type, location: .zero, modifierFlags: mods,
                         timestamp: 0, windowNumber: 0, context: nil,
                         characters: chars, charactersIgnoringModifiers: chars,
                         isARepeat: false, keyCode: keyCode)!
    }

    // MARK: - C 层剪贴板 API：空引擎安全（引擎销毁/未连接的调用路径不崩）

    @Test("剪贴板 C API：空引擎调用安全（nil engine no-op）")
    func clipboardCApiNilSafety() {
        // 通道未连接（cliprdr 未协商）时这些路径返回 no-op——引擎指针为空同样安全
        tfrdp_engine_notify_clipboard_changed(nil, true)
        tfrdp_engine_notify_clipboard_changed(nil, false)
        tfrdp_engine_send_clipboard_response(nil, "text")
        tfrdp_engine_send_clipboard_response(nil, nil)
        tfrdp_engine_send_unicode_key(nil, true, 0x4E2D)
        #expect(Bool(true), "空引擎调用不触发崩溃")
    }

    // MARK: - 键盘路由：修饰组合直通（⌘=Win/Ctrl/⌥ 不进 IME）

    @Test("keyDown ⌘ 组合：scancode 直通（不经 IME——远程 Win 键语义）")
    func keyDownCommandGoesScancode() {
        let engine = makeEngine()
        let view = RDPMetalView(engine: engine)
        let before = engine.debugScancodeKeyEvents
        view.keyDown(with: makeKeyEvent(UInt16(kVK_ANSI_A), chars: "a",
                                        mods: [.command]))
        #expect(engine.debugScancodeKeyEvents == before + 1,
                "⌘+A 必须直发 scancode（Win+A 远程语义），当前增量 \(engine.debugScancodeKeyEvents - before)")
        #expect(engine.debugUnicodeKeyEvents == 0)
        engine.close()
    }

    @Test("keyDown ⌃ 组合：scancode 直通（远程 Ctrl 快捷键）")
    func keyDownControlGoesScancode() {
        let engine = makeEngine()
        let view = RDPMetalView(engine: engine)
        let before = engine.debugScancodeKeyEvents
        view.keyDown(with: makeKeyEvent(UInt16(kVK_ANSI_C), chars: "c",
                                        mods: [.control]))
        #expect(engine.debugScancodeKeyEvents == before + 1)
        #expect(engine.debugUnicodeKeyEvents == 0)
        engine.close()
    }

    // MARK: - 键盘路由：insertText 分支（ASCII 直通 vs Unicode 路径）

    @Test("insertText ASCII 单字符且匹配事件：scancode 直通（保持修饰组合语义）")
    func insertTextASCIIGoesScancode() {
        let engine = makeEngine()
        let view = RDPMetalView(engine: engine)
        // keyDown 设置 pendingEvent（ASCII 输入源下 interpretKeyEvents 亦可能
        // 同步回调 insertText——以差值断言，两种路径下手动调用增量均为 +1）
        view.keyDown(with: makeKeyEvent(UInt16(kVK_ANSI_A), chars: "a"))
        let before = engine.debugScancodeKeyEvents
        view.insertText("a", replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(engine.debugScancodeKeyEvents == before + 1,
                "ASCII 单字符且 == event.characters → scancode（服务器侧组合修饰）")
        #expect(engine.debugUnicodeKeyEvents == 0)
        engine.close()
    }

    @Test("insertText IME 确认文本：逐 UTF-16 码元 Unicode down/up（你好 → 4 事件）")
    func insertTextIMETextGoesUnicode() {
        let engine = makeEngine()
        let view = RDPMetalView(engine: engine)
        view.keyDown(with: makeKeyEvent(UInt16(kVK_ANSI_A), chars: "a"))
        let beforeUnicode = engine.debugUnicodeKeyEvents
        let beforeScancode = engine.debugScancodeKeyEvents
        view.insertText("你好", replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(engine.debugUnicodeKeyEvents == beforeUnicode + 4,
                "两个 BMP 字符 × down/up = 4 次 Unicode 键事件，当前增量 \(engine.debugUnicodeKeyEvents - beforeUnicode)")
        #expect(engine.debugScancodeKeyEvents == beforeScancode,
                "IME 文本不得再发 scancode（双通道会双输入）")
        engine.close()
    }

    @Test("insertText emoji 代理对：2 码元 → 4 事件（VK_PACKET 远程重组）")
    func insertTextEmojiSurrogatePair() {
        let engine = makeEngine()
        let view = RDPMetalView(engine: engine)
        view.keyDown(with: makeKeyEvent(UInt16(kVK_ANSI_A), chars: "a"))
        let before = engine.debugUnicodeKeyEvents
        view.insertText("🚀", replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect("🚀".utf16.count == 2, "前置：emoji 为代理对（2 码元）")
        #expect(engine.debugUnicodeKeyEvents == before + 4)
        engine.close()
    }

    @Test("doCommandBySelector：编辑/功能键 scancode 直通（Enter 等 AppKit 命令路径）")
    func doCommandGoesScancode() {
        let engine = makeEngine()
        let view = RDPMetalView(engine: engine)
        view.keyDown(with: makeKeyEvent(UInt16(kVK_Return), chars: "\r"))
        let before = engine.debugScancodeKeyEvents
        view.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        #expect(engine.debugScancodeKeyEvents == before + 1,
                "Enter 经 AppKit 命令路径时必须仍发 scancode（Phase 2 行为保持）")
        engine.close()
    }

    @Test("keyUp 抑制：Unicode 路径后的同键 keyUp 不发孤立 scancode release")
    func keyUpSuppressedAfterUnicodePath() {
        let engine = makeEngine()
        let view = RDPMetalView(engine: engine)
        view.keyDown(with: makeKeyEvent(UInt16(kVK_ANSI_A), chars: "a"))
        view.insertText("好", replacementRange: NSRange(location: NSNotFound, length: 0))
        let before = engine.debugScancodeKeyEvents
        // 第一次 keyUp：unicodeDownedKeys 命中 → 抑制（孤立 release 无对应按下）
        view.keyUp(with: makeKeyEvent(UInt16(kVK_ANSI_A), chars: "a", type: .keyUp))
        #expect(engine.debugScancodeKeyEvents == before,
                "Unicode 路径已即时配对 down/up，keyUp 不得再发 scancode release")
        // 第二次 keyUp：集合已移除 → 正常 release 路径（引擎 alive 时入队）
        view.keyUp(with: makeKeyEvent(UInt16(kVK_ANSI_A), chars: "a", type: .keyUp))
        #expect(engine.debugScancodeKeyEvents == before + 1,
                "非 Unicode 键的 keyUp 正常发 scancode release")
        engine.close()
    }

    // MARK: - 键位表与修饰键状态（v0.28.45：修饰键丢失 / B / Backspace 回归）

    @Test("键位表：B=0x30、Backspace=0x0E、ForwardDelete=0x53 extended")
    func keymapAlphaAndEditingKeys() {
        #expect(RDPKeymap.scancode(for: UInt16(kVK_ANSI_B)) == RDPKeymap.Scancode(0x30))
        #expect(RDPKeymap.scancode(for: UInt16(kVK_ANSI_M)) == RDPKeymap.Scancode(0x32))
        #expect(RDPKeymap.scancode(for: UInt16(kVK_Delete)) == RDPKeymap.Scancode(0x0E),
                "macOS Delete 键是 Backspace（0x0E），不是 Windows Delete（0x53 E0）")
        #expect(RDPKeymap.scancode(for: UInt16(kVK_ForwardDelete)) == RDPKeymap.Scancode(0x53, true))
    }

    @Test("flagsChanged：修饰键按下/释放产生成对 scancode")
    func flagsChangedSendsPairedModifier() {
        let engine = makeEngine()
        let view = RDPMetalView(engine: engine)
        let cmd = UInt16(kVK_Command)
        var before = engine.debugScancodeKeyEvents
        view.flagsChanged(with: makeKeyEvent(cmd, chars: "", type: .flagsChanged, mods: [.command]))
        #expect(engine.debugScancodeKeyEvents == before + 1,
                "⌘ 按下必须产生修饰键事件（修复前修饰键完全丢失）")
        before = engine.debugScancodeKeyEvents
        view.flagsChanged(with: makeKeyEvent(cmd, chars: "", type: .flagsChanged))
        #expect(engine.debugScancodeKeyEvents == before + 1, "⌘ 释放必须成对发送")
        engine.close()
    }

    @Test("修饰键状态：Mac 习惯 ⌘→Ctrl，与 ⌃ 同键去重、成对释放")
    func modifierStateMacHabitDedupe() {
        var state = RDPModifierState()
        var events = state.sync(pressed: [.command], mode: .macHabit)
        #expect(events == [.init(down: true, scancode: RDPKeymap.Scancode(0x1D))])
        events = state.sync(pressed: [.command, .control], mode: .macHabit)
        #expect(events.isEmpty, "⌘ 与 ⌃ 同映射左 Ctrl → 不得重复发送")
        events = state.sync(pressed: [.control], mode: .macHabit)
        #expect(events.isEmpty, "⌃ 仍按住时左 Ctrl 保持按下")
        events = state.sync(pressed: [], mode: .macHabit)
        #expect(events == [.init(down: false, scancode: RDPKeymap.Scancode(0x1D))])
    }

    @Test("修饰键状态：Windows 物理位 ⌘→Win；releaseAll 释放全部")
    func modifierStateWindowsPhysicalAndReleaseAll() {
        var state = RDPModifierState()
        let down = state.sync(pressed: [.command], mode: .windowsPhysical)
        #expect(down == [.init(down: true, scancode: RDPKeymap.windowsKey)])
        _ = state.sync(pressed: [.command, .shift], mode: .windowsPhysical)
        let released = state.releaseAll()
        #expect(Set(released.map(\.scancode))
                == [RDPKeymap.windowsKey, RDPKeymap.Scancode(0x2A)])
        #expect(released.allSatisfy { !$0.down })
        #expect(state.releaseAll().isEmpty, "重复释放不产生事件")
    }

    @Test("输入法：无待处理按键的提交（鼠标点选候选）走 Unicode，不丢字")
    func imeCommitWithoutPendingEvent() {
        let engine = makeEngine()
        let view = RDPMetalView(engine: engine)
        let before = engine.debugUnicodeKeyEvents
        view.insertText("汉字", replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(engine.debugUnicodeKeyEvents == before + 4,
                "2 个汉字 ×（down + up）")
        engine.close()
    }

    @Test("输入法：组合期 doCommand 不向远端发送编辑键")
    func imeCompositionSuppressesDoCommand() {
        let engine = makeEngine()
        let view = RDPMetalView(engine: engine)
        view.keyDown(with: makeKeyEvent(UInt16(kVK_Delete), chars: ""))
        view.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0),
                           replacementRange: NSRange(location: NSNotFound, length: 0))
        let before = engine.debugScancodeKeyEvents
        view.doCommand(by: #selector(NSResponder.deleteBackward(_:)))
        #expect(engine.debugScancodeKeyEvents == before,
                "组合期 Backspace 必须由输入法消费，不得发往远端")
        engine.close()
    }

    // MARK: - 剪贴板轮询边界（不污染系统剪贴板）

    @Test("剪贴板轮询：引擎未连接时通告 API 安全（cliprdr 未协商 → no-op）")
    func clipboardNotifyBeforeChannelReady() {
        let engine = makeEngine()
        // 引擎处于 connecting/failed（127.0.0.1:1 不可达）——cliprdr 通道必未协商，
        // C 层 clip==NULL → 通知安全 no-op（不发网络包、不崩）
        engine.debugNotifyClipboardChanged(hasText: true)
        engine.debugNotifyClipboardChanged(hasText: false)
        #expect(Bool(true), "未连接引擎上通告/清空通告均安全")
        engine.close()
    }

    // MARK: - 图层冲突诊断通道（任务书第一阶段：层级 dump 可用性验证）

    @Test("视图层级 dump：RDPMetalView/CAMetalLayer 关键属性入档（离屏窗口直调）")
    func viewHierarchyDumpCapturesMetalLayer() throws {
        let engine = makeEngine()
        let view = RDPMetalView(engine: engine)
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 480, height: 320),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        window.displayIfNeeded()

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("termflow-dump-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        RDPViewHierarchyDiagnostics.dump(window: window, to: dir, baseName: "diag")

        let text = try String(contentsOf: dir.appendingPathComponent("diag.txt"), encoding: .utf8)
        #expect(text.contains("RDPMetalView"), "层级必须含 RDPMetalView")
        #expect(text.contains("CAMetalLayer"), "层级必须含 CAMetalLayer 记录")
        #expect(text.contains("framebufferOnly=false"),
                "v0.28.27 修复语义：framebufferOnly=false（液态玻璃可采样）")
        #expect(text.contains("drawableSize="), "CAMetalLayer drawableSize 必须入档")
        window.close()
        engine.close()
    }
}
