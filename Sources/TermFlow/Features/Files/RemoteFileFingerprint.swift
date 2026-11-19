import Foundation
import Crypto

// MARK: - 远程文件内容指纹（TF-FMTS Phase 7-1 / D-1）
//
// 历史缺陷：编辑会话在 `load()` 用「全量 SHA-256 的十六进制串」记基线，
// 保存前却用「sampled:<size>:<摘要>」另一种格式，两者永不相等 —— 512KB~4MB
// 的文件因此恒定误报冲突，实际无法保存。
//
// 根因不是「比较写错了」，而是**没有把指纹当成有类型的东西**：两种算法产出
// 同一个 String，靠调用方自觉保证口径一致，迟早会错。这里把算法、范围、大小
// 一起编码进类型，比较时先比算法再比摘要，不同算法的指纹永远不会被当成相等。

/// 文件内容指纹：算法 + 覆盖范围 + 文件大小 + 摘要
struct RemoteFileFingerprint: Equatable, Hashable, Sendable {

    enum Strategy: String, Sendable, CaseIterable {
        /// 全量 SHA-256：覆盖 [0, size)
        case fullSHA256
        /// 采样 SHA-256：覆盖 [0, window) ∪ [size - window, size)
        case sampledSHA256
    }

    let strategy: Strategy
    /// 计算指纹时使用的文件大小（字节）。大小不同即不同版本，无需再看摘要。
    let size: UInt64
    /// 采样窗口（单侧字节数）；全量策略为 0。
    let window: Int
    /// 十六进制摘要（不含任何前缀，前缀信息由 strategy/window 承载）
    let digest: String

    /// 指文字描述：冲突提示与诊断日志用，明确写出算法与覆盖范围
    var algorithmDescription: String {
        switch strategy {
        case .fullSHA256:
            return "全量 SHA-256（0–\(size) 字节）"
        case .sampledSHA256:
            let head = "0–\(window)"
            let tail = "\(size > UInt64(window) ? size - UInt64(window) : 0)–\(size)"
            return "采样 SHA-256（\(head) + \(tail) 字节，共 \(window * 2) 字节）"
        }
    }

    // MARK: 构造

    /// 全量指纹：调用方已持有完整内容
    static func full(data: Data) -> RemoteFileFingerprint {
        RemoteFileFingerprint(strategy: .fullSHA256,
                              size: UInt64(data.count),
                              window: 0,
                              digest: hex(data))
    }

    /// 采样指纹：首尾各 `window` 字节
    /// - Important: 采样必然存在盲区（中间区域改写不可见）。Phase 7-1 之后
    ///   **生产路径不再使用它**：编辑上限本身是 4MB，全量 SHA-256 的代价有界，
    ///   而混合口径正是 D-1 的根因。保留此类型只为记录能力边界（并有测试固化盲区），
    ///   任何新代码都不得用采样结果与全量结果互相比较。
    static func sampled(size: UInt64, window: Int, head: Data, tail: Data) -> RemoteFileFingerprint {
        var material = Data("termflow-sampled-v1|\(size)|\(window)|".utf8)
        material.append(head)
        material.append(tail)
        return RemoteFileFingerprint(strategy: .sampledSHA256,
                                     size: size,
                                     window: window,
                                     digest: hex(material))
    }

    /// 按大小选择策略：超过全量阈值才采样
    /// - Note: 供诊断/测试描述口径；编辑会话不按大小切换策略（见 `sampled` 的说明）。
    static func strategy(for size: UInt64) -> Strategy {
        size <= UInt64(TransferTuning.fingerprintWindow * 2) ? .fullSHA256 : .sampledSHA256
    }

    /// 从一段完整内容按「大小阈值」构造指纹（仅用于能力边界演示与测试）
    static func from(content: Data) -> RemoteFileFingerprint {
        let size = UInt64(content.count)
        guard strategy(for: size) == .sampledSHA256 else { return .full(data: content) }
        let window = Int(TransferTuning.fingerprintWindow)
        return .sampled(size: size,
                        window: window,
                        head: Data(content.prefix(window)),
                        tail: Data(content.suffix(window)))
    }

    private static func hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - 远程文件身份（冲突检测）

/// 编辑前记录的身份：大小 + 修改时间 + 内容指纹。
/// 只比大小/时间是历史缺陷（同秒改写、等长替换都发现不了），故指纹是必需的。
struct RemoteFileSnapshot: Equatable, Sendable {
    let size: UInt64
    let modified: Date?
    let fingerprint: RemoteFileFingerprint

    /// 宽容比较：mtime 只到秒（SFTP 属性精度），1 秒内视为同一版本，其余严格比对。
    ///
    /// 指纹比较**先比算法**：不同算法的摘要字符串不可比（D-1 的根因），
    /// 这里用类型强制保证，而不是靠注释约定。
    func matches(_ other: RemoteFileSnapshot) -> Bool {
        guard size == other.size else { return false }
        guard fingerprint.strategy == other.fingerprint.strategy,
              fingerprint.window == other.fingerprint.window,
              fingerprint.digest == other.fingerprint.digest else { return false }
        switch (modified, other.modified) {
        case (nil, nil): return true
        case let (lhs?, rhs?): return abs(lhs.timeIntervalSince(rhs)) < 1.0
        default: return false
        }
    }
}
