import Foundation

// MARK: - VNC 文件传输能力检测（P8-G）
//
// 结论先行：**VNC（RFB）协议本身没有标准的文件传输通道**。
// RFB 3.3–3.8 只定义帧缓冲更新、输入事件与剪贴板文本；文件传输在现实里全部来自
// 各家厂商私有扩展（RealVNC 的 ExtMsg、UltraVNC、Apple Remote Desktop 等），
// 彼此不兼容，且都需要客户端实现对应扩展。
//
// 因此本检测**不猜**：
//  - 客户端没实现任何文件通道 → 一律 `.unavailable`，即使服务端可能有私有扩展；
//  - 只要客户端缺少实现，就不能因为"某个 VNC 客户端支持"而宣称支持；
//  - 无法确认时如实返回 `.unknown`，不当作支持。

/// VNC 连接上的文件传输能力（用于 UI 提示与备用方案推荐）
enum VNCFileTransferCapability: Equatable, Sendable {
    /// 客户端与服务端都具备可用通道（当前产品不具备，保留给未来实现）
    case native
    /// 服务端声明了私有扩展，但客户端未实现——对用户仍然不可用
    case serverExtensionUnsupported(extensionName: String)
    /// 明确不可用（如本机）
    case unavailable(reason: String)
    /// 无法确认
    case unknown(reason: String)

    /// 对用户是否可用（只有 native 算可用）
    var isUsable: Bool {
        if case .native = self { return true }
        return false
    }

    var title: String {
        switch self {
        case .native: return "VNC 原生文件传输可用"
        case .serverExtensionUnsupported: return "服务端扩展未实现"
        case .unavailable: return "当前连接不支持文件传输"
        case .unknown: return "无法确认文件传输能力"
        }
    }

    var detail: String {
        switch self {
        case .native:
            return "文件传输走 VNC 通道，任务进入统一传输中心。"
        case .serverExtensionUnsupported(let name):
            return "服务端声明了 \(name) 扩展，但当前客户端未实现该扩展，文件传输仍不可用。"
        case .unavailable(let reason):
            return reason
        case .unknown(let reason):
            return reason
        }
    }

    /// 是否需要给用户提供 SSH/SFTP 备用方案
    var needsFallback: Bool { !isUsable }
}

/// 能力判定（纯函数，可单测）
enum VNCFileTransferProbe {

    /// 判定输入。`clientChannels` 由客户端如实声明——目前一份都没有，
    /// 未来实现某个厂商扩展时在这里登记，检测逻辑不需要改。
    struct Inputs: Equatable, Sendable {
        /// 服务端 RFB 版本（如 "3.8"）；未知为 nil
        var serverVersion: String?
        /// 服务端厂商/扩展名（从 ServerInit name 或私有握手推断）；未知为 nil
        var serverExtension: String?
        /// 当前客户端已实现的文件通道名（空 = 不支持任何文件传输）
        var clientChannels: Set<String>

        static let currentClient = Inputs(serverVersion: nil,
                                          serverExtension: nil,
                                          clientChannels: [])
    }

    /// RFB 规范里没有任何文件传输消息类型——这是协议事实，不是实现缺口
    static let protocolHasStandardFileChannel = false

    static func evaluate(_ inputs: Inputs) -> VNCFileTransferCapability {
        let supported = inputs.clientChannels
        if !supported.isEmpty {
            if let extensionName = inputs.serverExtension, !supported.contains(extensionName) {
                return .serverExtensionUnsupported(extensionName: extensionName)
            }
            return .native
        }
        // 客户端一份通道都没实现：无论服务端有什么，对用户都不可用
        var reason = "VNC（RFB）协议没有标准文件传输通道，当前客户端也未实现任何厂商扩展。"
        if let extensionName = inputs.serverExtension, !extensionName.isEmpty {
            reason += "服务端声明的 \(extensionName) 扩展同样需要客户端实现。"
        }
        if inputs.serverVersion == nil {
            return .unknown(reason: reason + "服务端版本未知，但这不影响结论。")
        }
        return .unavailable(reason: reason)
    }
}

// MARK: - SSH/SFTP 备用连接

/// 备用连接的解析结果（纯值，可单测）。
/// 关键约束：**只认用户显式配置的关联**，绝不按主机名/端口自动匹配——
/// 自动猜测会把用户带到一台"看起来像"但身份不同的机器上。
enum VNCFallbackResolver {

    struct Resolution: Equatable {
        /// 用户显式指定的 SSH/SFTP 配置
        var session: SessionConfig?
        /// 配置指向的会话已不存在（被删除）时的说明
        var brokenLink: Bool = false

        var isConfigured: Bool { session != nil }
    }

    static func resolve(for config: SessionConfig,
                        sessions: [SessionConfig]) -> Resolution {
        resolve(linkedID: config.protoSettings.fileFallbackSessionID, sessions: sessions)
    }

    /// 供会话内即时编辑使用：关联变更后不必等待配置落库即可解析。
    static func resolve(linkedID: UUID?,
                        sessions: [SessionConfig]) -> Resolution {
        guard let linked = linkedID else {
            return Resolution(session: nil)
        }
        if let match = sessions.first(where: { $0.id == linked && $0.proto == .ssh }) {
            return Resolution(session: match)
        }
        return Resolution(session: nil, brokenLink: true)
    }
}
