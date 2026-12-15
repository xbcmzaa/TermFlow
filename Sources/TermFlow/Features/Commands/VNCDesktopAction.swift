import Foundation

// MARK: - VNC 桌面快捷动作（v0.31.0）
//
// VNC 不使用 Shell 命令库：这里是独立的「桌面动作」集合，通过 RoyalVNCKit
// VNCConnection.keyDown/keyUp 成对发送按键事件，绝不伪装成终端命令。
//
// 按桌面环境过滤（修正 1）：
// - Windows：通用动作 + Ctrl+Alt+Del / Super(Win) / Alt+F4 / PrintScreen
// - Linux：通用动作 + Ctrl+Alt+F1–F7 / Super / Alt+F4 / PrintScreen
// - macOS：通用动作 + Cmd+Space（远端 Spotlight）
// - unknown（未识别，默认）：仅跨平台通用动作（全屏 / Alt+Tab / Esc），保守过滤
// 全屏为客户端窗口行为，走窗口 API，不发送远端按键。

// MARK: 动作按键符号
//
// 与 RoyalVNCKit 的 VNCKeyCode 解耦，便于单测按键序列；执行层负责映射。

enum VNCActionKey: String, CaseIterable, Hashable, Sendable {
    case control
    case option        // VNC 协议的 Alt
    case command       // X11 Super（Windows 键 / macOS Command）
    case delete        // 主键盘 Delete（X11 XK_Delete）
    case tab
    case escape
    case space
    case printScreen   // X11 XK_Print
    case f1
    case f2
    case f3
    case f4
    case f5
    case f6
    case f7
}

// MARK: 桌面动作模型

struct VNCDesktopAction: Identifiable, Hashable, Sendable {
    enum Kind: Hashable, Sendable {
        /// 切换本窗口全屏（客户端行为，不发送远端按键）
        case toggleFullScreen
        /// 组合键：按数组顺序 keyDown，再逆序 keyUp（保证成对、不粘连）
        case keyChord([VNCActionKey])
    }

    let id: String
    let title: String
    let symbol: String
    let detail: String
    let environments: Set<TargetEnvironment>
    let kind: Kind
}

// MARK: 动作库

enum VNCDesktopActionLibrary {

    static let universal: Set<TargetEnvironment> = [
        .windowsDesktop, .macosDesktop, .linuxDesktop, .unknownDesktop
    ]

    static let all: [VNCDesktopAction] = [
        VNCDesktopAction(
            id: "vnc.fullscreen", title: "全屏", symbol: "arrow.up.left.and.arrow.down.right",
            detail: "切换当前 VNC 窗口全屏",
            environments: universal, kind: .toggleFullScreen),
        VNCDesktopAction(
            id: "vnc.ctrl-alt-del", title: "Ctrl+Alt+Del", symbol: "lock.rotation",
            detail: "Windows 安全选项菜单（锁屏 / 任务管理器入口）",
            environments: [.windowsDesktop], kind: .keyChord([.control, .option, .delete])),
        VNCDesktopAction(
            id: "vnc.alt-tab", title: "Alt+Tab", symbol: "rectangle.split.2x1",
            detail: "切换远端窗口",
            environments: universal, kind: .keyChord([.option, .tab])),
        VNCDesktopAction(
            id: "vnc.escape", title: "Esc", symbol: "escape",
            detail: "发送 Escape 键",
            environments: universal, kind: .keyChord([.escape])),
        VNCDesktopAction(
            id: "vnc.super", title: "Super/Win", symbol: "square.grid.2x2",
            detail: "按下远端 Super/Win 键（Windows 开始菜单等）",
            environments: [.windowsDesktop, .linuxDesktop], kind: .keyChord([.command])),
        VNCDesktopAction(
            id: "vnc.alt-f4", title: "Alt+F4", symbol: "xmark.rectangle",
            detail: "关闭远端当前窗口",
            environments: [.windowsDesktop, .linuxDesktop], kind: .keyChord([.option, .f4])),
        VNCDesktopAction(
            id: "vnc.print-screen", title: "PrintScreen", symbol: "camera.viewfinder",
            detail: "截取远端屏幕（到远端剪贴板）",
            environments: [.windowsDesktop, .linuxDesktop], kind: .keyChord([.printScreen])),
        VNCDesktopAction(
            id: "vnc.cmd-space", title: "Cmd+Space", symbol: "magnifyingglass",
            detail: "远端 Spotlight 搜索",
            environments: [.macosDesktop], kind: .keyChord([.command, .space])),
        VNCDesktopAction(
            id: "vnc.ctrl-alt-f1", title: "Ctrl+Alt+F1", symbol: "textformat.1",
            detail: "切换到 Linux 虚拟终端 1",
            environments: [.linuxDesktop], kind: .keyChord([.control, .option, .f1])),
        VNCDesktopAction(
            id: "vnc.ctrl-alt-f2", title: "Ctrl+Alt+F2", symbol: "textformat.2",
            detail: "切换到 Linux 虚拟终端 2",
            environments: [.linuxDesktop], kind: .keyChord([.control, .option, .f2])),
        VNCDesktopAction(
            id: "vnc.ctrl-alt-f3", title: "Ctrl+Alt+F3", symbol: "textformat.3",
            detail: "切换到 Linux 虚拟终端 3",
            environments: [.linuxDesktop], kind: .keyChord([.control, .option, .f3])),
        VNCDesktopAction(
            id: "vnc.ctrl-alt-f4", title: "Ctrl+Alt+F4", symbol: "textformat.4",
            detail: "切换到 Linux 虚拟终端 4",
            environments: [.linuxDesktop], kind: .keyChord([.control, .option, .f4])),
        VNCDesktopAction(
            id: "vnc.ctrl-alt-f5", title: "Ctrl+Alt+F5", symbol: "textformat.5",
            detail: "切换到 Linux 虚拟终端 5",
            environments: [.linuxDesktop], kind: .keyChord([.control, .option, .f5])),
        VNCDesktopAction(
            id: "vnc.ctrl-alt-f6", title: "Ctrl+Alt+F6", symbol: "textformat.6",
            detail: "切换到 Linux 虚拟终端 6",
            environments: [.linuxDesktop], kind: .keyChord([.control, .option, .f6])),
        VNCDesktopAction(
            id: "vnc.ctrl-alt-f7", title: "Ctrl+Alt+F7", symbol: "textformat.7",
            detail: "切换到 Linux 虚拟终端 7（通常回到图形界面）",
            environments: [.linuxDesktop], kind: .keyChord([.control, .option, .f7])),
    ]

    /// 按桌面环境过滤可见动作（未识别环境只保留跨平台通用动作）
    static func visible(in environment: TargetEnvironment) -> [VNCDesktopAction] {
        guard environment.isDesktop else { return [] }
        return all.filter { $0.environments.contains(environment) }
    }
}

// MARK: 按键发送器抽象（可注入，单测用 Mock）

/// VNC 按键发送器：生产实现映射到 RoyalVNCKit VNCConnection.keyDown/keyUp。
protocol VNCKeySender: AnyObject, Sendable {
    func keyDown(_ key: VNCActionKey)
    func keyUp(_ key: VNCActionKey)
}

// MARK: 动作执行器

enum VNCActionExecutor {

    /// 执行一个桌面动作：
    /// - toggleFullScreen 走窗口 API（不发送远端按键）；
    /// - keyChord 按顺序 keyDown、逆序 keyUp，每个键严格成对；任何一步失败即中止，
    ///   已按下的键在退出前尽力释放，避免远端修饰键粘连。
    static func perform(_ action: VNCDesktopAction,
                        sender: VNCKeySender,
                        toggleFullScreen: @escaping () -> Void) {
        switch action.kind {
        case .toggleFullScreen:
            toggleFullScreen()
        case .keyChord(let keys):
            var pressed: [VNCActionKey] = []
            func releaseAll() {
                for key in pressed.reversed() {
                    sender.keyUp(key)
                }
                pressed.removeAll()
            }
            for key in keys {
                sender.keyDown(key)
                pressed.append(key)
            }
            releaseAll()
        }
    }
}
