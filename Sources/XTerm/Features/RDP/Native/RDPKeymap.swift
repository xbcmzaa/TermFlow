import Foundation
import AppKit
import Carbon

/// macOS virtual keycode → RDP 扫描码映射（Phase 2 原生 RDP）
///
/// 数据源：FreeRDP 3.33.0 `scancode.h` 的 182 项表（每项注释即 Windows VK 名，
/// 扫描码为 QWERTY **物理键位**）→ 系统化对照 macOS Carbon `kVK_*` 转写。
/// 覆盖 Phase 2 验收面：字母/数字/标点/回车/退格/Tab/Esc/Delete/Home/End/
/// PgUp/PgDn/方向/功能键 F1–F12/左右修饰键/小键盘主键。
///
/// 回退策略：keyDown 先查本表；未命中且 `characters` 非空 → Unicode 事件
/// （IME/复杂字符路径）。修饰键仍照发 scancode 事件（RDP 协议要求键事件，
/// 服务器侧组合由连续键事件推断——SDL 客户端同款行为）。
enum RDPKeymap {
    /// 映射结果：RDP scancode 低 8 位 + EXTENDED（E0 前缀键：方向/编辑/小键盘
    /// Enter÷/右 Ctrl/右 Alt 等）
    struct Scancode: Equatable {
        let code: UInt8
        let extended: Bool

        init(_ code: UInt8, _ extended: Bool = false) {
            self.code = code
            self.extended = extended
        }
    }

    /// ⌘ 映射为左 Windows 键（E0 5B）：macOS Cmd 组合在远程里按 Win 语义生效，
    /// 普通 Cmd+字母仍会先发 Win 键事件——由服务器解释组合。
    static let windowsKey = Scancode(0x5B, true)

    /// 查表入口（未命中 → nil → 调用方走 Unicode 回退）
    static func scancode(for keyCode: UInt16) -> Scancode? { table[keyCode] }

    // MARK: - 表（kVK_* → RDP scancode；QWERTY 物理位）

    static let table: [UInt16: Scancode] = [
        // 字母（QWERTY 物理位；scancode 与字符无关——非 US 布局输入由 Unicode 路径兜底）
        UInt16(kVK_ANSI_A): Scancode(0x1E), UInt16(kVK_ANSI_B): Scancode(0x32),
        UInt16(kVK_ANSI_C): Scancode(0x2E), UInt16(kVK_ANSI_D): Scancode(0x20),
        UInt16(kVK_ANSI_E): Scancode(0x12), UInt16(kVK_ANSI_F): Scancode(0x21),
        UInt16(kVK_ANSI_G): Scancode(0x22), UInt16(kVK_ANSI_H): Scancode(0x23),
        UInt16(kVK_ANSI_I): Scancode(0x17), UInt16(kVK_ANSI_J): Scancode(0x24),
        UInt16(kVK_ANSI_K): Scancode(0x25), UInt16(kVK_ANSI_L): Scancode(0x26),
        UInt16(kVK_ANSI_M): Scancode(0x32), UInt16(kVK_ANSI_N): Scancode(0x31),
        UInt16(kVK_ANSI_O): Scancode(0x18), UInt16(kVK_ANSI_P): Scancode(0x19),
        UInt16(kVK_ANSI_Q): Scancode(0x10), UInt16(kVK_ANSI_R): Scancode(0x13),
        UInt16(kVK_ANSI_S): Scancode(0x1F), UInt16(kVK_ANSI_T): Scancode(0x14),
        UInt16(kVK_ANSI_U): Scancode(0x16), UInt16(kVK_ANSI_V): Scancode(0x2F),
        UInt16(kVK_ANSI_W): Scancode(0x11), UInt16(kVK_ANSI_X): Scancode(0x2D),
        UInt16(kVK_ANSI_Y): Scancode(0x15), UInt16(kVK_ANSI_Z): Scancode(0x2C),

        // 数字排（物理位 1..0）
        UInt16(kVK_ANSI_1): Scancode(0x02), UInt16(kVK_ANSI_2): Scancode(0x03),
        UInt16(kVK_ANSI_3): Scancode(0x04), UInt16(kVK_ANSI_4): Scancode(0x05),
        UInt16(kVK_ANSI_5): Scancode(0x06), UInt16(kVK_ANSI_6): Scancode(0x07),
        UInt16(kVK_ANSI_7): Scancode(0x08), UInt16(kVK_ANSI_8): Scancode(0x09),
        UInt16(kVK_ANSI_9): Scancode(0x0A), UInt16(kVK_ANSI_0): Scancode(0x0B),

        // 标点（US 布局 OEM 物理位）
        UInt16(kVK_ANSI_Minus): Scancode(0x0C),        // -_
        UInt16(kVK_ANSI_Equal): Scancode(0x0D),        // =+
        UInt16(kVK_ANSI_LeftBracket): Scancode(0x1A),  // [{
        UInt16(kVK_ANSI_RightBracket): Scancode(0x1B), // ]}
        UInt16(kVK_ANSI_Grave): Scancode(0x29),        // `~
        UInt16(kVK_ANSI_Semicolon): Scancode(0x27),    // ;:
        UInt16(kVK_ANSI_Quote): Scancode(0x28),        // '"
        UInt16(kVK_ANSI_Backslash): Scancode(0x2B),    // \|
        UInt16(kVK_ANSI_Comma): Scancode(0x33),        // ,<
        UInt16(kVK_ANSI_Period): Scancode(0x34),       // .>
        UInt16(kVK_ANSI_Slash): Scancode(0x35),        // /?

        // 控制键
        UInt16(kVK_Escape): Scancode(0x01),
        UInt16(kVK_Tab): Scancode(0x0F),
        UInt16(kVK_Return): Scancode(0x1C),
        UInt16(kVK_Space): Scancode(0x39),
        UInt16(kVK_CapsLock): Scancode(0x3A),
        UInt16(kVK_Delete): Scancode(0x53, true),      // Delete/Backspace 区分见调用方注释

        // 方向/编辑区（E0 扩展）
        UInt16(kVK_LeftArrow): Scancode(0x4B, true),
        UInt16(kVK_RightArrow): Scancode(0x4D, true),
        UInt16(kVK_DownArrow): Scancode(0x50, true),
        UInt16(kVK_UpArrow): Scancode(0x48, true),
        UInt16(kVK_Home): Scancode(0x47, true),
        UInt16(kVK_End): Scancode(0x4F, true),
        UInt16(kVK_PageUp): Scancode(0x49, true),
        UInt16(kVK_PageDown): Scancode(0x51, true),
        UInt16(kVK_ForwardDelete): Scancode(0x53, true),

        // 功能键 F1–F12
        UInt16(kVK_F1): Scancode(0x3B), UInt16(kVK_F2): Scancode(0x3C),
        UInt16(kVK_F3): Scancode(0x3D), UInt16(kVK_F4): Scancode(0x3E),
        UInt16(kVK_F5): Scancode(0x3F), UInt16(kVK_F6): Scancode(0x40),
        UInt16(kVK_F7): Scancode(0x41), UInt16(kVK_F8): Scancode(0x42),
        UInt16(kVK_F9): Scancode(0x43), UInt16(kVK_F10): Scancode(0x44),
        UInt16(kVK_F11): Scancode(0x57), UInt16(kVK_F12): Scancode(0x58),

        // 修饰键（照发键事件；Win 键 = ⌘）
        UInt16(kVK_Shift): Scancode(0x2A),
        UInt16(kVK_RightShift): Scancode(0x36),
        UInt16(kVK_Control): Scancode(0x1D),
        UInt16(kVK_RightControl): Scancode(0x1D, true),
        UInt16(kVK_Option): Scancode(0x38),
        UInt16(kVK_RightOption): Scancode(0x38, true),
        UInt16(kVK_Command): windowsKey,

        // 小键盘（数字模式；NumLock 状态由服务器键盘指示器同步——Phase 3 精化）
        UInt16(kVK_ANSI_KeypadDecimal): Scancode(0x53),
        UInt16(kVK_ANSI_KeypadMultiply): Scancode(0x37),
        UInt16(kVK_ANSI_KeypadPlus): Scancode(0x4E),
        UInt16(kVK_ANSI_KeypadClear): Scancode(0x45),  // NumLock/Clear
        UInt16(kVK_ANSI_KeypadDivide): Scancode(0x35, true),
        UInt16(kVK_ANSI_KeypadEnter): Scancode(0x1C, true),
        UInt16(kVK_ANSI_KeypadMinus): Scancode(0x4A),
        UInt16(kVK_ANSI_KeypadEquals): Scancode(0x0D, true),
        UInt16(kVK_ANSI_Keypad0): Scancode(0x52), UInt16(kVK_ANSI_Keypad1): Scancode(0x4F),
        UInt16(kVK_ANSI_Keypad2): Scancode(0x50), UInt16(kVK_ANSI_Keypad3): Scancode(0x51),
        UInt16(kVK_ANSI_Keypad4): Scancode(0x4B), UInt16(kVK_ANSI_Keypad5): Scancode(0x4C),
        UInt16(kVK_ANSI_Keypad6): Scancode(0x4D), UInt16(kVK_ANSI_Keypad7): Scancode(0x47),
        UInt16(kVK_ANSI_Keypad8): Scancode(0x48), UInt16(kVK_ANSI_Keypad9): Scancode(0x49),

        // 其它
        UInt16(kVK_Help): Scancode(0x3B),
        UInt16(kVK_Mute): Scancode(0x20, true),
        UInt16(kVK_VolumeDown): Scancode(0x2E, true),
        UInt16(kVK_VolumeUp): Scancode(0x30, true),
        UInt16(kVK_ISO_Section): Scancode(0x56),       // 国际布局补充键（\| 邻位）
        UInt16(kVK_JIS_Underscore): Scancode(0x73),    // JIS 键（Windows 俺键位）
        UInt16(kVK_JIS_Yen): Scancode(0x7D),           // JIS ¥|
        UInt16(kVK_JIS_KeypadComma): Scancode(0x53),   // JIS 小键盘 ,（千位分隔位）
        UInt16(kVK_F13): Scancode(0x64, true),         // 媒体键区（Win 侧扩展位）
        UInt16(kVK_F14): Scancode(0x65, true),
        UInt16(kVK_F15): Scancode(0x66, true),
        UInt16(kVK_F16): Scancode(0x67, true),
    ]

    /// 小键盘键区判断（离散键位集合；含 JIS 小键盘逗号）
    static func isKeypad(_ keyCode: UInt16) -> Bool {
        let set: Set<UInt16> = [0x52, 0x53, 0x54, 0x55, 0x56, 0x57, 0x58, 0x59, 0x5B, 0x5C,
                                0x41, 0x43, 0x45, 0x47, 0x4B, 0x4C, 0x4E, 0x51]
        return set.contains(keyCode)
    }
}
