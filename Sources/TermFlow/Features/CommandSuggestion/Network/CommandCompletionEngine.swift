import Foundation

// MARK: - 补全引擎协议与分派（v0.32.0 技术方案 §2.2 / 架构图引擎层）
//
// 本阶段仅两实现：ShellCompletionEngine（现引擎包装，SSH 行为零变化）与
// NetworkCLICompletionEngine。Windows、数据库、Kubernetes 等后续引擎在此
// 协议上扩展——协议定义即「可扩展性占位」，本阶段零实现零改动。

/// 补全引擎协议
protocol CommandCompletionEngine: Sendable {
    /// 是否网络设备 CLI 引擎——键盘行为参数化依据（网络模式 Tab/? 恒直通，
    /// Shell 模式保持既有键契约，§2.3.1）
    var isNetworkCLI: Bool { get }

    /// 按上下文产出候选。
    /// - Parameters:
    ///   - context: 输入行解析结果（协议无关）
    ///   - profile: 设备画像（网络引擎消费 cliMode；Shell 引擎忽略网络字段）
    ///   - maxCount: 候选上限（设置项）
    ///   - catalog: 命令管理目录（Shell 引擎消费；网络引擎忽略——网络会话
    ///     不下发 Shell 命令族，仅历史候选场景由控制器在 catalog 内筛选）
    ///   - ranking: 用户管理权重（Shell 引擎消费）
    func suggestions(for context: CommandContext,
                     profile: CompletionDeviceProfile?,
                     maxCount: Int,
                     catalog: [CommandSpec],
                     ranking: CommandRanking) -> [SuggestionCandidate]
}

// MARK: - Shell 引擎包装（SSH 行为零变化）

/// 现有 CommandSuggestionEngine 的协议包装。
/// 查询直接转发——既有 P1~P5 行为（命令/子命令/参数/远程路径）全部保留，
/// SSH 键盘契约不变（分派后走同一控制器代码路径，既有测试全量回归证明）。
struct ShellCompletionEngine: CommandCompletionEngine {
    let engine: CommandSuggestionEngine

    var isNetworkCLI: Bool { false }

    func suggestions(for context: CommandContext,
                     profile: CompletionDeviceProfile?,
                     maxCount: Int,
                     catalog: [CommandSpec],
                     ranking: CommandRanking) -> [SuggestionCandidate] {
        engine.suggestions(for: context, maxCount: maxCount,
                           catalog: catalog, ranking: ranking)
    }
}

// MARK: - 网络键盘策略（v3 §2.3.1 显式规则，纯函数可测）

/// 网络 CLI 键盘接管决策（纯函数；实际键事件分流在 SuggestionController）
enum NetworkKeyboardPolicy {

    enum Decision: Equatable, Sendable {
        /// 直通设备（不拦截；↑↓ 直通即保留设备原生命令历史导航）
        case passthrough
        /// 接管（调用方执行对应动作：选择/Esc/Enter 语义）
        case consume
        /// 长按节流接管（首次处理后不再透传，滚动选择）
        case repeatConsume
    }

    /// 网络键盘决策。显式规则（v3 §2.3.1）：
    /// 1. Tab 与 `?`：无论任何状态恒直通设备（? 为 shift+/，
    ///    修饰键非空在本函数第 3 条已恒直通，无需特判）；
    /// 2. ↑↓：仅当候选弹窗可见且候选列表非空时接管选择；否则直通
    ///    （设备原生命令历史导航不被占用——网络分支不受
    ///    arrowKeysNavigateHistory 设置影响：直通本身就是设备历史）；
    /// 3. Enter：仅当候选弹窗激活时接受候选（填入不发送）——是否「接受」
    ///    由 handleEnter 细化（候选与已输入一致时放行设备执行）；
    /// 4. Esc 关闭弹窗且同 token 内不再自动弹出；其余一切按键直通。
    /// - Parameters:
    ///   - popupVisible: 候选弹窗是否可见
    ///   - hasCandidates: 候选列表是否非空
    ///   - modifiersEmpty: 修饰键（shift/control/option/command）是否全空
    ///   - keyCode: NSEvent.keyCode
    ///   - isARepeat: 是否长按重复
    static func decision(popupVisible: Bool,
                          hasCandidates: Bool,
                          modifiersEmpty: Bool,
                          keyCode: Int,
                          isARepeat: Bool) -> Decision {
        // 一切带修饰键的组合恒直通（? = shift+/ 走设备原生帮助；Ctrl/Alt 组合归设备）
        guard modifiersEmpty else { return .passthrough }
        // 弹窗不可见或无候选：全部直通（↑↓ 归设备历史导航、Enter 归设备执行、
        // Esc 归设备中断语义——TermFlow 不占用）
        guard popupVisible, hasCandidates else { return .passthrough }
        switch keyCode {
        case 48:            // Tab：恒直通设备（含弹窗可见状态）
            return .passthrough
        case 126, 125:       // ↑↓：接管选择（长按节流）
            return isARepeat ? .repeatConsume : .consume
        case 53:            // Esc：关闭弹窗（同 token 抑制）
            return .consume
        case 36:            // Enter：仅弹窗激活时接受候选（填入不发送）
            return .consume
        default:            // 其余一切按键直通
            return .passthrough
        }
    }
}

// MARK: - 引擎分派（§2.2 分派表）

/// 按设备画像分派补全引擎（§2.2 分派表；纯函数可测）
enum CompletionEngineRouter {

    /// 产出会话应使用的引擎。
    /// - Parameters:
    ///   - profile: 设备画像（nil = VNC/RDP 等无引擎会话）
    ///   - shellEngine: 现有 Shell 引擎（SSH 分支复用，行为零变化）
    /// - Returns: 分派结果——.network 网络引擎 / .shell Shell 引擎 /
    ///   .historyOnly 仅历史候选（未识别环境的 Telnet/Serial：knowledge 类零下发）
    enum Route: Equatable {
        case network(DeviceVendor)
        case shell
        case historyOnly
    }

    static func route(profile: CompletionDeviceProfile?) -> Route? {
        guard let profile else { return nil }   // VNC/RDP：无引擎不挂载
        if let vendor = profile.networkEngineVendor {
            return .network(vendor)
        }
        switch profile.sessionProtocol {
        case .ssh:
            // SSH 未识别/非网络环境：现行为不变（Shell 引擎全量保留）
            return .shell
        case .telnet, .serial:
            // 未识别环境的 Raw 协议：不默认设备类型、不出 Shell 命令族——
            // 仅历史候选（基于已执行命令记录，不依赖输入重建与知识库）
            return .historyOnly
        case .rdp, .vnc:
            return nil
        }
    }
}
