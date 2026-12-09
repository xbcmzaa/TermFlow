import Foundation

// MARK: - TF-OPS-01 / Phase 3：SSH 代理路由
//
// 设计约束：
// - 代理配置来自 Proxy Profile（SQLite 元数据 + SecretVault 秘密），连接域只接收
//   已经解析完毕、可 Sendable 跨域的路由描述；
// - 代理只改变“如何到达目标 TCP 端口”，SSH 主机密钥校验仍针对目标主机（见 SSHConnectionFactory）；
// - `.broken` 表示配置不可用（代理被删除 / 禁用 / 参数非法）：连接必须明确失败，
//   绝不静默降级为直连（安全红线）。

/// 一次性解析完成的代理端点（密码已从加密库取出）。
struct SSHProxyEndpoint: Sendable, Equatable {
    var host: String
    var port: Int
    /// 展示/认证用户名；为空时由 Credential 的用户名补充。
    var username: String?
    var password: String?

    var hasCredentials: Bool {
        !(username ?? "").isEmpty || !(password ?? "").isEmpty
    }
}

/// 目标会话的代理路由。
enum SSHProxyRoute: Sendable, Equatable {
    /// 直连（旧配置 / 显式直连）。
    case direct
    /// HTTP CONNECT 代理。
    case http(SSHProxyEndpoint)
    /// SOCKS5 代理（支持无认证与用户名/密码认证）。
    case socks5(SSHProxyEndpoint)
    /// OpenSSH 风格 ProxyCommand（`%h` / `%p` 占位）。
    case command(String)
    /// 配置无效：连接时明确报错，绝不静默直连。
    case broken(String)

    var isDirect: Bool {
        if case .direct = self { return true }
        return false
    }
}

/// 代理建立 / 握手错误（LocalizedError：连接弹窗直接展示）。
enum SSHProxyError: LocalizedError, Sendable, Equatable {
    case invalidRoute(String)
    case connectFailed(String)
    case httpRejected(String)
    case socksRejected(String)
    case authenticationRequired
    case commandFailed(String)
    case timedOut

    var errorDescription: String? {
        switch self {
        case .invalidRoute(let reason):
            return "代理配置无效：\(reason)"
        case .connectFailed(let reason):
            return "无法连接代理服务器：\(reason)"
        case .httpRejected(let status):
            return "HTTP 代理拒绝 CONNECT：\(status)"
        case .socksRejected(let reason):
            return "SOCKS5 代理握手失败：\(reason)"
        case .authenticationRequired:
            return "SOCKS5 代理要求认证，但未配置代理用户名或密码"
        case .commandFailed(let reason):
            return "ProxyCommand 启动失败：\(reason)"
        case .timedOut:
            return "代理握手超时"
        }
    }
}
