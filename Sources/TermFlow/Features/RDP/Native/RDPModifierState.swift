import Foundation

/// RDP 修饰键状态机：把 macOS 当前按下的修饰键集合同步为远端修饰键事件。
///
/// 设计要点：
/// - 以 `NSEvent.modifierFlags` 推导的修饰键集合为输入（而非单键切换），
///   左右 Shift / Ctrl 交替按下不会留下「卡住」的远端键；
/// - 以目标 scancode 去重：⌘ 与 ⌃ 在 macHabit 模式下都映射左 Ctrl，同时按住只发一次；
/// - 只计算差量事件，不直接触达引擎（便于单测；发送由 RDPMetalView 完成）；
/// - `releaseAll()` 用于失焦、切标签、断开。
struct RDPModifierState {
    struct Event: Equatable {
        let down: Bool
        let scancode: RDPKeymap.Scancode
    }

    /// 已发送给远端的修饰键（目标 scancode）
    private(set) var sentScancodes: Set<RDPKeymap.Scancode> = []

    /// 按当前按下的修饰键集合同步，返回需要发送的差量事件。
    mutating func sync(pressed: Set<RDPKeymap.Modifier>,
                       mode: RDPKeymap.KeyboardMode) -> [Event] {
        let desired = Set(pressed.map { RDPKeymap.modifierScancode(for: $0, mode: mode) })
        var events: [Event] = []
        for scancode in desired.subtracting(sentScancodes) {
            events.append(Event(down: true, scancode: scancode))
            sentScancodes.insert(scancode)
        }
        for scancode in sentScancodes.subtracting(desired) {
            events.append(Event(down: false, scancode: scancode))
            sentScancodes.remove(scancode)
        }
        return events
    }

    /// 重新按下当前仍处于按下状态的修饰键（组合键发送后恢复物理状态）。
    /// 不改变内部集合：这些键本来就记录为已按下。
    func reassert() -> [Event] {
        sentScancodes.map { Event(down: true, scancode: $0) }
    }

    /// 释放全部已发送的修饰键（失焦/断开）
    mutating func releaseAll() -> [Event] {
        let events = sentScancodes.map { Event(down: false, scancode: $0) }
        sentScancodes.removeAll()
        return events
    }
}
