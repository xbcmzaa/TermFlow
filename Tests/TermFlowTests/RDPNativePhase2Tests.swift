import Testing
import AppKit
import Carbon
@testable import TermFlow
@_spi(Testing) import TermFlowFreeRDP

/// Phase 2：C 层直连验证（键码/脏区/引擎边界）。
/// 注：引擎全链路测试因 swift-testing 沙盒与 pthread/freerdp 全局初始化冲突
/// 出 signal 5（smoke 二进制同流程已验证通过）——引擎级运行时验证保留在
/// .temp/shim-smoke（真机验收另由 App 真实连接覆盖），套件只收纯函数面。
@MainActor
@Suite(.serialized)  // 引擎线程与 freerdp 全局初始化：并发起多引擎会竞态
final class RDPNativePhase2Tests {
    // MARK: - 键码映射（FreeRDP scancode.h 物理位对照；kVK 为 macOS 常量）

    @Test("键码表：字母区 QWERTY 物理位（A/S/D/F 与 W/O/P）")
    func keymapLetters() {
        #expect(RDPKeymap.scancode(for: UInt16(kVK_ANSI_A)) == .init(0x1E, false))
        #expect(RDPKeymap.scancode(for: UInt16(kVK_ANSI_S)) == .init(0x1F, false))
        #expect(RDPKeymap.scancode(for: UInt16(kVK_ANSI_D)) == .init(0x20, false))
        #expect(RDPKeymap.scancode(for: UInt16(kVK_ANSI_F)) == .init(0x21, false))
        #expect(RDPKeymap.scancode(for: UInt16(kVK_ANSI_W)) == .init(0x11, false))
        #expect(RDPKeymap.scancode(for: UInt16(kVK_ANSI_P)) == .init(0x19, false))
    }

    @Test("键码表：数字排/标点（1/0 与 -=）")
    func keymapDigits() {
        #expect(RDPKeymap.scancode(for: UInt16(kVK_ANSI_1)) == .init(0x02, false))
        #expect(RDPKeymap.scancode(for: UInt16(kVK_ANSI_0)) == .init(0x0B, false))
        #expect(RDPKeymap.scancode(for: UInt16(kVK_ANSI_Minus)) == .init(0x0C, false))
        #expect(RDPKeymap.scancode(for: UInt16(kVK_ANSI_Equal)) == .init(0x0D, false))
    }

    @Test("键码表：编辑/方向键 EXTENDED（E0 前缀）")
    func keymapExtended() {
        #expect(RDPKeymap.scancode(for: UInt16(kVK_LeftArrow)) == .init(0x4B, true))
        #expect(RDPKeymap.scancode(for: UInt16(kVK_RightArrow)) == .init(0x4D, true))
        #expect(RDPKeymap.scancode(for: UInt16(kVK_UpArrow)) == .init(0x48, true))
        #expect(RDPKeymap.scancode(for: UInt16(kVK_DownArrow)) == .init(0x50, true))
        #expect(RDPKeymap.scancode(for: UInt16(kVK_Home)) == .init(0x47, true))
        #expect(RDPKeymap.scancode(for: UInt16(kVK_End)) == .init(0x4F, true))
        #expect(RDPKeymap.scancode(for: UInt16(kVK_PageUp)) == .init(0x49, true))
        #expect(RDPKeymap.scancode(for: UInt16(kVK_PageDown)) == .init(0x51, true))
        #expect(RDPKeymap.scancode(for: UInt16(kVK_ForwardDelete)) == .init(0x53, true))
    }

    @Test("键码表：控制键与功能键（回车/Esc/Tab/F5/F12/空格/大写锁）")
    func keymapControlAndFunction() {
        #expect(RDPKeymap.scancode(for: UInt16(kVK_Return)) == .init(0x1C, false))
        #expect(RDPKeymap.scancode(for: UInt16(kVK_Escape)) == .init(0x01, false))
        #expect(RDPKeymap.scancode(for: UInt16(kVK_Tab)) == .init(0x0F, false))
        #expect(RDPKeymap.scancode(for: UInt16(kVK_F5)) == .init(0x3F, false))
        #expect(RDPKeymap.scancode(for: UInt16(kVK_F12)) == .init(0x58, false))
        #expect(RDPKeymap.scancode(for: UInt16(kVK_Space)) == .init(0x39, false))
        #expect(RDPKeymap.scancode(for: UInt16(kVK_CapsLock)) == .init(0x3A, false))
        // macOS Delete 键 = Backspace（Windows 0x0E 非扩展）；
        // Forward Delete 才是 Windows Delete（0x53 E0）
        #expect(RDPKeymap.scancode(for: UInt16(kVK_Delete)) == .init(0x0E, false),
                "macOS Delete 是 Backspace，不是 Windows Delete")
    }

    @Test("键码表：修饰键由 modifierScancode 承担（Mac 习惯 / Windows 物理位）")
    func keymapModifiers() {
        // 修饰键不再走字母表（flagsChanged + RDPModifierState 差分发送）
        #expect(RDPKeymap.scancode(for: UInt16(kVK_Shift)) == nil)
        #expect(RDPKeymap.modifierScancode(for: .shift, mode: .macHabit) == .init(0x2A, false))
        #expect(RDPKeymap.modifierScancode(for: .control, mode: .macHabit) == .init(0x1D, false))
        #expect(RDPKeymap.modifierScancode(for: .option, mode: .macHabit) == .init(0x38, false))
        #expect(RDPKeymap.modifierScancode(for: .command, mode: .macHabit) == .init(0x1D, false),
                "Mac 习惯：⌘ → Ctrl")
        #expect(RDPKeymap.modifierScancode(for: .command, mode: .windowsPhysical)
                    == RDPKeymap.windowsKey,
                "Windows 物理位：⌘ → Win")
    }

    @Test("键码表：小键盘数字模式 + Enter/÷ EXTENDED")
    func keymapKeypad() {
        #expect(RDPKeymap.scancode(for: UInt16(kVK_ANSI_Keypad1)) == .init(0x4F, false))
        #expect(RDPKeymap.scancode(for: UInt16(kVK_ANSI_Keypad5)) == .init(0x4C, false))
        #expect(RDPKeymap.scancode(for: UInt16(kVK_ANSI_KeypadEnter)) == .init(0x1C, true))
        #expect(RDPKeymap.scancode(for: UInt16(kVK_ANSI_KeypadDivide)) == .init(0x35, true))
        #expect(RDPKeymap.isKeypad(UInt16(kVK_ANSI_Keypad7)))
        #expect(!RDPKeymap.isKeypad(UInt16(kVK_ANSI_A)))
    }

    @Test("键码表：覆盖面 ≥100 键（验收基线；修饰键移出本表）")
    func keymapCoverage() {
        #expect(RDPKeymap.table.count >= 100,
                "字母+数字+标点+方向+功能+小键盘（修饰键由 modifierScancode 覆盖），当前 \(RDPKeymap.table.count)")
    }

    // MARK: - C 脏区合并纯函数（tfrdp_rect_merge_add）

    @Test("脏区合并：相交矩形并集")
    func rectMergeIntersecting() {
        var rects = [TFRDPRect(x: 0, y: 0, w: 100, h: 100)]
        var count: Int32 = 1
        let collapsed = tfrdp_rect_merge_add(&rects, &count, 16,
                                             TFRDPRect(x: 50, y: 50, w: 100, h: 100))
        #expect(!collapsed)
        #expect(count == 1)
        #expect(rects[0].x == 0 && rects[0].y == 0 && rects[0].w == 150 && rects[0].h == 150)
    }

    @Test("脏区合并：不相交保持独立（多脏区增量更新）")
    func rectMergeDisjoint() {
        var rects = [TFRDPRect(x: 0, y: 0, w: 10, h: 10),
                     TFRDPRect(x: 100, y: 100, w: 10, h: 10)]
        var count: Int32 = 2
        let collapsed = tfrdp_rect_merge_add(&rects, &count, 16,
                                             TFRDPRect(x: 500, y: 500, w: 10, h: 10))
        #expect(!collapsed)
        #expect(count == 3, "不相交脏区各自保留（纹理增量 replace 各自提交）")
    }

    @Test("脏区合并：容量满收敛外包络（大面积刷新一次全帧）")
    func rectMergeEnvelopeCollapse() {
        var rects = [TFRDPRect(x: 0, y: 0, w: 10, h: 10),
                     TFRDPRect(x: 100, y: 0, w: 10, h: 10),
                     TFRDPRect(x: 200, y: 0, w: 10, h: 10)]
        var count: Int32 = 3
        let collapsed = tfrdp_rect_merge_add(&rects, &count, 3,
                                             TFRDPRect(x: 400, y: 400, w: 10, h: 10))
        #expect(collapsed, "容量 3 已满 → 收敛为外包络")
        #expect(count == 1)
        #expect(rects[0].w >= 410 && rects[0].h >= 410)
    }

    @Test("脏区合并：跨帧累积继续并集（拖动连续刷新无残影）")
    func rectMergeCrossFrameAccumulate() {
        var rects = [TFRDPRect(x: 10, y: 10, w: 5, h: 5)]
        var count: Int32 = 1
        // 拖动窗口时的实际形态：新帧与上一帧区域重叠（RDP 连续刷新的相邻帧
        // 失效区必交叠——垂直/斜向滑动的连续条带两两相交）
        for i in 1...5 {
            _ = tfrdp_rect_merge_add(&rects, &count, 16,
                                     TFRDPRect(x: 10 + Int32(i * 3), y: 10, w: 5, h: 5))
        }
        #expect(count == 1, "重叠条带两两相交 → 全部并入单矩形")
        #expect(rects[0].w == 20 && rects[0].h == 5)
    }

    // MARK: - 原生开关（TERMFLOW_RDP_NATIVE=0 回退）

    @Test("原生开关：默认开启；显式 0 关闭")
    func nativeEnabledToggle() {
        #expect(RDPNativeBridge.isNativeEnabled == true)
        setenv("TERMFLOW_RDP_NATIVE", "0", 1)
        defer { unsetenv("TERMFLOW_RDP_NATIVE") }
        #expect(RDPNativeBridge.isNativeEnabled == false)
    }

    // MARK: - OpenTab.rdp 模型（工作区快照语义）

    @Test("OpenTab.rdp：标题/终态/快照过滤（rdp kind 不落快照）")
    func openTabRdpModel() async throws {
        var config = SessionConfig()
        config.name = "域控"
        config.host = "192.0.2.10"
        config.port = 3389
        config.proto = .rdp
        let session = RDPNativeSession(config: config, username: "administrator",
                                       domain: nil, password: "pw-placeholder",
                                       fingerprint: nil,
                                       initialSize: CGSize(width: 1280, height: 800))
        let tab = OpenTab.rdp(session)
        #expect(tab.title == "远程桌面 · 域控")
        #expect(tab.configID == config.id)
        // 引擎连接失败后终态语义（不可达地址 → failed）
        let deadline = Date().addingTimeInterval(10)
        while session.phase == .connecting && Date() < deadline {
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(session.phase != .connecting, "不可达地址应离开 connecting")
        #expect(session.isTerminalState, "失败/断开均为终态（快照过滤依据）")
    }
}
