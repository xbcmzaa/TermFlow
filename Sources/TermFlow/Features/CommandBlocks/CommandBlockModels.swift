import Foundation

// MARK: - 命令块模型（TF-SSH-COMMAND-BLOCKS）
//
// 归属：命令块属于 Shell（TerminalSession），不属于任何视图。
// 视图只持有折叠状态；同一 Shell 的多个视图看到的是同一份命令与输出。

enum CommandExecutionState: String, Equatable, Sendable {
    /// 已识别命令开始，尚未收到结束标记
    case running
    /// 退出码 0
    case succeeded
    /// 退出码非 0
    case failed
    /// 执行中被打断（Ctrl+C / 断线 / 进入备用屏无法确认）
    case interrupted
    /// 无法可靠判断（缺少 Shell Integration / 缺少结束标记）
    case unknown

    var label: String {
        switch self {
        case .running: return "运行中"
        case .succeeded: return "成功"
        case .failed: return "失败"
        case .interrupted: return "已中断"
        case .unknown: return "未知"
        }
    }

    var symbolName: String {
        switch self {
        case .running: return "circle.dotted"
        case .succeeded: return "checkmark.circle"
        case .failed: return "xmark.octagon"
        case .interrupted: return "stop.circle"
        case .unknown: return "questionmark.circle"
        }
    }
}

/// 命令文本来源：不伪装成精确捕获
enum CommandTextSource: String, Equatable, Sendable {
    /// 从用户输入流捕获（键盘/粘贴/快捷命令）
    case inputStream
    /// 从远端回显捕获（输入流不可用时）
    case echo
    /// 无法捕获
    case unavailable

    var label: String {
        switch self {
        case .inputStream: return "输入流"
        case .echo: return "回显"
        case .unavailable: return "未捕获"
        }
    }
}

struct CommandBlock: Identifiable, Equatable, Sendable {
    let id: UUID
    /// 所属 Shell（TerminalSession.id）
    let shellID: UUID
    /// 本次连接代次：重连后的输出不会归到旧块
    let sessionEpoch: Int

    var command: String
    var workingDirectory: String?
    var startedAt: Date?
    var finishedAt: Date?
    var exitCode: Int32?
    var executionState: CommandExecutionState
    var commandSource: CommandTextSource

    /// 已剥离 ANSI 的纯文本输出（有界）
    var output: String
    /// 输出是否曾因上限被裁剪
    var outputTruncated: Bool

    var duration: TimeInterval? {
        guard let startedAt else { return nil }
        return (finishedAt ?? Date()).timeIntervalSince(startedAt)
    }

    var outputLineCount: Int {
        output.isEmpty ? 0 : output.reduce(1) { $1 == "\n" ? $0 + 1 : $0 }
    }

    /// 命令摘要（单行，供折叠标题）
    var commandSummary: String {
        let collapsed = command
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: " ⏎ ")
        return collapsed.isEmpty ? "（未捕获命令内容）" : collapsed
    }
}

// MARK: - 自动折叠策略（集中配置，不散落在视图里）

struct CommandBlockFoldPolicy: Equatable, Sendable {
    /// 最近 N 条已完成命令保持展开（含最新一条）
    var keepRecentExpanded: Int = 2
    /// 历史块输出超过该行数时自动折叠输出
    var autoCollapseOutputLines: Int = 24
    /// 预览区域最大高度（逻辑点）
    var previewMaxHeight: CGFloat = 180
    /// 单块输出超过该行数时视为“长输出”
    var longOutputLines: Int = 60

    static let `default` = CommandBlockFoldPolicy()
}

/// 用户手动状态优先于自动策略
enum CommandBlockFoldOverride: String, Equatable, Sendable {
    case automatic
    case expanded
    case collapsed
}

/// 单条命令块的折叠决策（纯函数，视图与测试共用）
enum CommandBlockFoldResolver {

    static func isBlockExpanded(block: CommandBlock,
                                index: Int,
                                totalCount: Int,
                                override: CommandBlockFoldOverride,
                                policy: CommandBlockFoldPolicy) -> Bool {
        switch override {
        case .expanded: return true
        case .collapsed: return false
        case .automatic:
            if block.executionState == .running { return true }
            // 最近 N 条已完成命令保持展开
            let distanceFromEnd = totalCount - 1 - index
            return distanceFromEnd < max(1, policy.keepRecentExpanded)
        }
    }

    /// 输出独立折叠：运行中的命令始终展示输出预览；历史长输出自动折叠。
    static func isOutputExpanded(block: CommandBlock,
                                 override: CommandBlockFoldOverride,
                                 policy: CommandBlockFoldPolicy) -> Bool {
        switch override {
        case .expanded: return true
        case .collapsed: return false
        case .automatic:
            if block.executionState == .running { return true }
            return block.outputLineCount <= policy.autoCollapseOutputLines
        }
    }
}

// MARK: - 视图级折叠状态（同一 Shell 多视图互不影响）

@MainActor
final class CommandBlockFoldController: ObservableObject {

    @Published private var blockOverrides: [UUID: CommandBlockFoldOverride] = [:]
    @Published private var outputOverrides: [UUID: CommandBlockFoldOverride] = [:]

    var policy: CommandBlockFoldPolicy = .default

    func blockIsExpanded(_ block: CommandBlock, index: Int, totalCount: Int) -> Bool {
        CommandBlockFoldResolver.isBlockExpanded(
            block: block,
            index: index,
            totalCount: totalCount,
            override: blockOverrides[block.id] ?? .automatic,
            policy: policy
        )
    }

    func outputIsExpanded(_ block: CommandBlock) -> Bool {
        CommandBlockFoldResolver.isOutputExpanded(
            block: block,
            override: outputOverrides[block.id] ?? .automatic,
            policy: policy
        )
    }

    /// 用户点击命令块箭头：以当前实际展示状态为起点切换
    func toggleBlock(_ block: CommandBlock, index: Int, totalCount: Int) {
        let current = blockIsExpanded(block, index: index, totalCount: totalCount)
        blockOverrides[block.id] = current ? .collapsed : .expanded
    }

    func toggleOutput(_ block: CommandBlock) {
        let current = outputIsExpanded(block)
        outputOverrides[block.id] = current ? .collapsed : .expanded
    }

    func reset(_ blockID: UUID) {
        blockOverrides[blockID] = nil
        outputOverrides[blockID] = nil
    }
}
