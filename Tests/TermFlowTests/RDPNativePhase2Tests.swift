import Testing
import AppKit
import Carbon
@testable import TermFlow

/// Phase 2：键码映射与 OpenTab 快照语义（纯函数面）。
@MainActor
@Suite(.serialized)
final class RDPNativePhase2Tests {
    // MARK: - 键码映射（RDP scancode 物理位对照；kVK 为 macOS 常量）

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
