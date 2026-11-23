import Foundation
import CoreGraphics
import RoyalVNCKit

// MARK: - 分辨率策略（TF-VNC-D2）
//
// 产品行为：TermFlow 窗口大小、显示模式、backing scale 的变化一律不改变远端分辨率。
// 远端分辨率只在用户主动选择固定分辨率时请求一次；服务端不支持时保持原始分辨率。
//
// 尺寸一律使用「逻辑点（point）」计算：远端桌面 1 像素对应 1 逻辑点，
// 不在这里乘 backingScaleFactor，避免 Retina 下把远端分辨率放大 2 倍。

enum VNCResolutionPolicy: Equatable {
    /// 保持服务端原始分辨率（默认）
    case keepRemote
    /// 用户主动选择固定分辨率
    case fixed(width: Int, height: Int)

    /// 新会话及历史值（含旧版 "auto"）的默认策略。
    static let `default`: VNCResolutionPolicy = .keepRemote

    /// 持久化字符串：original / fixed:1920x1080
    var persistedValue: String {
        switch self {
        case .keepRemote: return "original"
        case .fixed(let width, let height): return "fixed:\(width)x\(height)"
        }
    }

    static func fromPersistedValue(_ raw: String?) -> VNCResolutionPolicy {
        guard let raw, !raw.isEmpty else { return .default }
        if raw.hasPrefix("fixed:") {
            let parts = raw.dropFirst("fixed:".count).split(separator: "x")
            if parts.count == 2, let width = Int(parts[0]), let height = Int(parts[1]),
               width > 0, height > 0 {
                return .fixed(width: width, height: height)
            }
        }
        // "auto" 等旧值统一回落：窗口尺寸不再驱动远端分辨率。
        return .default
    }
}

// MARK: - 尺寸计算（纯函数，可单测）

enum VNCResolutionMath {
    /// 允许的最小/最大远端尺寸。下限避免窗口收起瞬间请求过小尺寸，
    /// 上限防止异常窗口尺寸压垮服务端 framebuffer。
    static let minimumDimension = 200
    static let maximumDimension = 8192

    /// 固定分辨率请求前的取值范围裁剪。
    static func clampedSize(width: Int, height: Int) -> (width: Int, height: Int)? {
        guard width > 0, height > 0 else { return nil }
        return (min(max(width, minimumDimension), maximumDimension),
                min(max(height, minimumDimension), maximumDimension))
    }

    /// 把临时尺寸换算进允许范围（诊断/测试用）。
    static func clampedSize(for contentSize: CGSize) -> (width: Int, height: Int)? {
        guard contentSize.width.isFinite, contentSize.height.isFinite else { return nil }
        let width = Int(contentSize.width.rounded())
        let height = Int(contentSize.height.rounded())
        guard width > 0, height > 0 else { return nil }

        return (min(max(width, minimumDimension), maximumDimension),
                min(max(height, minimumDimension), maximumDimension))
    }

    /// 策略 → 目标尺寸；nil 表示“不发送调整请求”。
    /// 窗口尺寸不参与计算：只有 fixed 策略会产生请求。
    static func targetSize(policy: VNCResolutionPolicy) -> (width: Int, height: Int)? {
        switch policy {
        case .keepRemote:
            return nil
        case .fixed(let width, let height):
            return clampedSize(width: width, height: height)
        }
    }
}

// MARK: - 请求状态（TF-VNC-D3）

/// 用户主动分辨率请求的可见状态。
///
/// 产品约束：请求发出后不能立刻宣称“固定分辨率已生效”，必须等服务端在
/// ExtendedDesktopSize 中确认；失败/超时后保留当前画面并说明原因。
enum VNCDesktopSizeRequestState: Equatable {
    case idle
    case requesting(width: Int, height: Int)
    case failed(String)
    case timedOut(width: Int, height: Int)

    var isPending: Bool {
        if case .requesting = self { return true }
        return false
    }

    var statusText: String? {
        switch self {
        case .idle:
            return nil
        case .requesting(let width, let height):
            return "正在请求 \(width)×\(height)…"
        case .failed(let reason):
            return "调整失败：\(reason)"
        case .timedOut(let width, let height):
            return "\(width)×\(height) 请求超时，已保留当前画面"
        }
    }
}

// MARK: - 可选分辨率（只来自协议证据）

/// 可展示的分辨率选项。来源只允许四类：
/// 当前 Framebuffer、连接初始 Framebuffer、服务端返回的屏幕尺寸、用户上次确认的固定值。
/// RFB 的 ExtendedDesktopSize 不提供“模式列表”，因此不展示凭空编造的预设。
struct VNCResolutionOption: Equatable, Identifiable {
    enum Source: String, Equatable {
        case current = "当前"
        case original = "连接初始"
        case screen = "服务端屏幕"
        case persisted = "已选"
    }

    let width: Int
    let height: Int
    let sources: [Source]

    var id: String { "\(width)x\(height)" }
    var title: String { "\(width) × \(height)" }

    var detail: String? {
        let names = sources.map(\.rawValue).joined(separator: "、")
        return names.isEmpty ? nil : "来源：\(names)"
    }
}

enum VNCResolutionOptions {

    /// 按证据生成选项；顺序固定（当前 → 已选 → 连接初始 → 屏幕），同尺寸合并。
    static func evidenceBased(current: CGSize,
                              original: CGSize,
                              screens: [CGSize],
                              persisted: (width: Int, height: Int)?) -> [VNCResolutionOption] {
        var result: [VNCResolutionOption] = []

        func add(_ size: CGSize, source: VNCResolutionOption.Source) {
            let width = Int(size.width.rounded())
            let height = Int(size.height.rounded())
            guard width >= 1, height >= 1 else { return }
            if let index = result.firstIndex(where: { $0.width == width && $0.height == height }) {
                if !result[index].sources.contains(source) {
                    result[index] = VNCResolutionOption(width: width,
                                                        height: height,
                                                        sources: result[index].sources + [source])
                }
                return
            }
            result.append(VNCResolutionOption(width: width, height: height, sources: [source]))
        }

        add(current, source: .current)
        if let persisted {
            add(CGSize(width: persisted.width, height: persisted.height), source: .persisted)
        }
        add(original, source: .original)
        for screen in screens {
            add(screen, source: .screen)
        }
        return result
    }
}

// MARK: - 会话内分辨率状态

enum VNCDynamicResolutionMode: Equatable {
    /// 保持服务端原始分辨率 + 本地缩放
    case original
    /// 服务端拒绝调整（禁止/布局非法）→ 本会话不再尝试
    case compatibility(String)
    /// 用户选择固定分辨率
    case fixed(width: Int, height: Int)

    var label: String {
        switch self {
        case .original: return "原始分辨率"
        case .compatibility: return "兼容模式"
        case .fixed(let width, let height): return "固定 \(width)×\(height)"
        }
    }

    var detail: String? {
        switch self {
        case .compatibility(let reason) where !reason.isEmpty:
            return "服务端不支持调整：\(reason)"
        default:
            return nil
        }
    }

    /// 由能力 + 策略推导模式（纯函数，便于验证降级规则）。
    /// 未确认 ExtendedDesktopSize 时一律降级为原始分辨率，绝不让 UI 误报固定分辨率生效。
    static func resolve(capabilities: VNCCapabilities,
                        policy: VNCResolutionPolicy,
                        disabledReason: String?) -> VNCDynamicResolutionMode {
        if let disabledReason {
            return .compatibility(disabledReason)
        }

        switch policy {
        case .keepRemote:
            return .original
        case .fixed(let width, let height):
            return capabilities.supportsExtendedDesktopSize
                ? .fixed(width: width, height: height) : .original
        }
    }
}

// MARK: - 请求跟踪（防陈旧响应 / 失败降级，纯状态机，可单测）

struct VNCDesktopSizeRequestTracker {
    private(set) var pending: (width: Int, height: Int)?
    private(set) var lastApplied: (width: Int, height: Int)?
    /// 服务端明确拒绝过的尺寸（out of resources / invalid layout），不再重试
    private(set) var rejected: Set<String> = []
    /// 非 nil 表示本会话禁止继续发送 SetDesktopSize
    private(set) var disabledReason: String?
    /// 连续超时次数：服务端可能支持 EDS 但静默忽略 SetDesktopSize
    private(set) var timeoutCount = 0

    var canRequest: Bool { disabledReason == nil }

    static func key(width: Int, height: Int) -> String { "\(width)x\(height)" }

    mutating func reset() {
        pending = nil
        lastApplied = nil
        rejected = []
        disabledReason = nil
        timeoutCount = 0
    }

    mutating func markRequested(width: Int, height: Int) {
        pending = (width, height)
    }

    /// 请求超时（服务端没有回 EDS）：清空 pending。
    /// 连续两次无响应视为“服务端静默忽略”，本会话不再尝试，避免拖动窗口反复超时。
    mutating func markTimedOut() {
        pending = nil
        timeoutCount += 1
        if timeoutCount >= 2 {
            disabledReason = "服务端未响应尺寸调整请求"
        }
    }

    /// 服务端返回了尺寸变化；返回 true 表示正好兑现了当前 pending 请求。
    @discardableResult
    mutating func handleApplied(width: Int, height: Int) -> Bool {
        lastApplied = (width, height)
        timeoutCount = 0
        guard let pending else { return false }
        if pending.width == width && pending.height == height {
            self.pending = nil
            return true
        }
        return false
    }

    /// 会话内停止自动调整（例如远端是多屏布局）。
    mutating func disable(reason: String) {
        pending = nil
        disabledReason = reason
    }

    /// 服务端拒绝当前请求。
    mutating func handleFailure(result: VNCDesktopSizeRequestResult,
                                width: Int,
                                height: Int) {
        // 失败响应携带的是服务端当前布局尺寸，不是请求目标；
        // 优先用 pending 记录的目标判断哪个尺寸不可用。
        let requested = pending ?? (width, height)
        pending = nil
        switch result {
        case .administrativelyProhibited:
            disabledReason = "服务端禁止调整桌面尺寸"
        case .invalidScreenLayout:
            disabledReason = "目标尺寸不符合服务端屏幕布局"
        case .outOfResources:
            rejected.insert(Self.key(width: requested.width, height: requested.height))
        case .noError, .forwarded, .unknown:
            break
        @unknown default:
            break
        }
    }

    func shouldSend(width: Int, height: Int) -> Bool {
        guard canRequest else { return false }
        if let lastApplied,
           lastApplied.width == width, lastApplied.height == height {
            return false
        }
        if rejected.contains(Self.key(width: width, height: height)) {
            return false
        }
        return true
    }
}

// MARK: - 防抖调度（最新请求优先）

@MainActor
final class VNCResizeDebouncer {
    /// 初始 250ms（任务书建议 200～300ms）
    let interval: TimeInterval
    private var task: Task<Void, Never>?
    private(set) var scheduledTarget: (width: Int, height: Int)?
    private var onFire: ((Int, Int) -> Void)?

    init(interval: TimeInterval = 0.25) {
        self.interval = interval
    }

    func setHandler(_ handler: ((Int, Int) -> Void)?) {
        onFire = handler
    }

    /// 连续调用只保留最后一次目标。
    func schedule(width: Int, height: Int) {
        scheduledTarget = (width, height)
        task?.cancel()
        let interval = self.interval
        task = Task { @MainActor [weak self] in
            if interval > 0 {
                try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
            }
            guard !Task.isCancelled, let self else { return }
            guard let target = self.scheduledTarget else { return }
            self.scheduledTarget = nil
            self.onFire?(target.width, target.height)
        }
    }

    /// 断开连接 / 停止会话时取消待执行请求。
    func cancel() {
        task?.cancel()
        task = nil
        scheduledTarget = nil
    }
}
