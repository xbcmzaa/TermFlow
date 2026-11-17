import Foundation

// MARK: - 会话适配层（v0.32.0 技术方案架构图：SuggestionSessionAdapter）
//
// 补全控制器对「会话」的全部依赖收敛到本协议：连接判定、字节发送、
// 远程 exec 通道、工作目录、会话配置。SSH 与 Raw（Telnet/Serial）两实现。
//
// SSH 行为零变化：SSHSessionAdapter 对 TerminalSession 逐项转发
//（isConnected = phase == .connected 等语义一一对应），既有契约测试全量回归证明。
//
// Raw 侧（Telnet/Serial）无 exec channel 与 OSC 7：
//   - remoteExecProxy 恒 nil → remote 类候选自然禁用（P5 仅 SSH）；
//   - currentDirectory 恒 nil → 远程路径补全不触发；
//   - isConnected 以会话状态文本映射（与 RawTerminalHostView 连接判定同源）。

/// 会话适配协议（主线程使用——补全控制器在 MainActor 驱动全部交互）
@MainActor
protocol SuggestionSessionAdapter: AnyObject {
    /// 会话是否已连接（候选刷新守卫）
    var isConnected: Bool { get }
    /// 发送字节到会话通道（接受候选的填入、直通键盘事件）
    func send(_ bytes: [UInt8])
    /// 远程 exec 通道（SSH 独有；Raw 无 → nil，remote 候选自然禁用）
    var remoteExecProxy: (@Sendable (_ command: String) async -> String?)? { get }
    /// 当前工作目录（SSH OSC 7；Raw 无 → nil）
    var currentDirectory: String? { get }
    /// 会话配置（设备画像解析）
    var config: SessionConfig { get }
}

// MARK: - SSH 实现（行为零变化）

/// TerminalSession 的适配转发（逐项语义对应，无任何行为分支）
@MainActor
final class SSHSessionAdapter: SuggestionSessionAdapter {
    private weak var session: TerminalSession?

    init(_ session: TerminalSession) {
        self.session = session
    }

    var isConnected: Bool { session?.phase == .connected }

    func send(_ bytes: [UInt8]) {
        session?.send(bytes)
    }

    var remoteExecProxy: (@Sendable (String) async -> String?)? {
        session?.remoteExecProxy
    }

    var currentDirectory: String? {
        session?.currentDirectory
    }

    var config: SessionConfig {
        session?.config ?? SessionConfig()
    }
}

// MARK: - Raw 实现（Telnet / Serial）

/// RawTerminalSession（Telnet/Serial）的适配实现。
/// 无 exec channel 与 OSC 7——remote 类候选与远程路径补全自然不触发。
@MainActor
final class RawSessionAdapter: SuggestionSessionAdapter {
    private weak var session: (any RawTerminalSession)?

    init(_ session: any RawTerminalSession) {
        self.session = session
    }

    var isConnected: Bool {
        session?.statusText == "已连接"
    }

    func send(_ bytes: [UInt8]) {
        session?.send(bytes)
    }

    var remoteExecProxy: (@Sendable (String) async -> String?)? { nil }

    var currentDirectory: String? { nil }

    var config: SessionConfig {
        session?.config ?? SessionConfig()
    }
}
