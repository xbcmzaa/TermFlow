import Foundation

// MARK: - 传输错误分类（TF-SFTP-REDESIGN-01 Phase 5 §6.5）
//
// SFTP 客户端抛出的错误往往是一长串底层文本（"SFTP error 2: No such file"）。
// 这里把常见文本归到用户可以理解的类别上，用于传输列表的短标签；
// **不吞掉原始错误** —— 完整文本仍通过 tooltip 展示。
//
// 纯函数，可单测；不做本地化字符串匹配之外的任何假设。

enum TransferErrorCategory: String, CaseIterable, Sendable, Equatable {
    case network
    case permission
    case notFound
    case invalidPath
    case noSpace
    case conflict
    case localIO
    case remoteService
    case cancelled
    case unknown

    /// 列表里显示的短标签
    var label: String {
        switch self {
        case .network: return "网络断开"
        case .permission: return "权限不足"
        case .notFound: return "文件不存在"
        case .invalidPath: return "目标路径无效"
        case .noSpace: return "空间不足"
        case .conflict: return "文件冲突"
        case .localIO: return "本地读写错误"
        case .remoteService: return "远端服务错误"
        case .cancelled: return "已取消"
        case .unknown: return "传输失败"
        }
    }

    /// 按优先级匹配：越具体的越先判断（空间/权限/不存在优先于泛化的网络/远端错误）
    static func classify(_ message: String) -> TransferErrorCategory {
        let text = message.lowercased()
        if text.isEmpty { return .unknown }

        let rules: [(keys: [String], category: TransferErrorCategory)] = [
            (["no space left", "disk quota", "quota exceeded"], .noSpace),
            (["permission denied", "access denied", "not permitted", "eacces", "eperm"], .permission),
            (["no such file", "not found", "enoent", "does not exist"], .notFound),
            (["already exists", "eexist", "conflict"], .conflict),
            (["cancelled", "canceled", "operation aborted"], .cancelled),
            (["host is down", "connection reset", "connection refused", "broken pipe",
              "network is unreachable", "timed out", "timeout", "econnreset",
              "connection closed", "channel closed", "socket"], .network),
            (["invalid path", "bad path", "path is empty", "enoinvalid", "einval"], .invalidPath),
            (["posix error", "sftp error", "sftp status", "server", "protocol"], .remoteService),
            (["no such device", "input/output error", "eio", "read failed", "write failed",
              "open failed", "local"], .localIO),
        ]

        for rule in rules where rule.keys.contains(where: { text.contains($0) }) {
            return rule.category
        }
        return .unknown
    }

    /// 面向用户的完整描述（短标签 + 原始原因）
    static func describe(_ message: String) -> String {
        let category = classify(message)
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return category.label }
        return "\(category.label)：\(trimmed)"
    }
}
