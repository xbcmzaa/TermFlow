import Foundation
import CoreGraphics
import RoyalVNCKit

// MARK: - 分辨率策略
//
// 尺寸一律使用「逻辑点（point）」计算：
// - 远端桌面 1 像素对应 1 逻辑点，Metal/CALayer 负责到物理像素的映射；
// - 不在这里乘 backingScaleFactor，避免 Retina 下把远端分辨率放大 2 倍；
// - 窗口布局与全屏计算都来自 AppKit 的点坐标系。

enum VNCResolutionPolicy: Equatable {
    /// 自动匹配 VNC 内容区域（默认）
    case matchWindow
    /// 匹配全屏显示区域（进入沉浸式全屏时自动启用）
    case matchDisplay
    /// 保持服务端原始分辨率（不支持动态分辨率时的降级策略）
    case keepRemote
    /// 固定分辨率
    case fixed(width: Int, height: Int)

    /// 持久化字符串：auto / original / fixed:1920x1080
    var persistedValue: String {
        switch self {
        case .matchWindow, .matchDisplay: return "auto"
        case .keepRemote: return "original"
        case .fixed(let w, let h): return "fixed:\(w)x\(h)"
        }
    }

    static func fromPersistedValue(_ raw: String?) -> VNCResolutionPolicy {
        guard let raw, !raw.isEmpty else { return .matchWindow }
        if raw == "original" { return .keepRemote }
        if raw.hasPrefix("fixed:") {
            let parts = raw.dropFirst("fixed:".count).split(separator: "x")
            if parts.count == 2, let w = Int(parts[0]), let h = Int(parts[1]), w > 0, h > 0 {
                return .fixed(width: w, height: h)
            }
        }
        return .matchWindow
    }
}

// MARK: - 尺寸计算（纯函数，可单测）

enum VNCResolutionMath {
    /// 允许的最小/最大远端尺寸。下限避免窗口收起瞬间请求过小尺寸，
    /// 上限防止异常窗口尺寸压垮服务端 framebuffer。
    static let minimumDimension = 200
    static let maximumDimension = 8192

    /// 把内容区域尺寸换算为远端桌面目标尺寸。
    /// - Parameter contentSize: 逻辑点尺寸（已排除标题栏/工具栏/状态栏）
    static func targetSize(for contentSize: CGSize) -> (width: Int, height: Int)? {
        guard contentSize.width.isFinite, contentSize.height.isFinite else { return nil }
        let rawWidth = Int(contentSize.width.rounded())
        let rawHeight = Int(contentSize.height.rounded())
        guard rawWidth > 0, rawHeight > 0 else { return nil }

        let width = min(max(rawWidth, minimumDimension), maximumDimension)
        let height = min(max(rawHeight, minimumDimension), maximumDimension)
        return (width, height)
    }

    /// 策略 → 目标尺寸；nil 表示“不发送调整请求”。
    static func targetSize(policy: VNCResolutionPolicy,
                           contentSize: CGSize,
                           displaySize: CGSize) -> (width: Int, height: Int)? {
        switch policy {
        case .keepRemote:
            return nil
        case .matchWindow:
            return targetSize(for: contentSize)
        case .matchDisplay:
            return targetSize(for: displaySize) ?? targetSize(for: contentSize)
        case .fixed(let width, let height):
            guard width > 0, height > 0 else { return nil }
            return (min(width, maximumDimension), min(height, maximumDimension))
        }
    }
}

// MARK: - 会话内分辨率状态

enum VNCDynamicResolutionMode: Equatable {
    /// 尚未收到服务端能力证据
    case detecting
    /// ExtendedDesktopSize 已确认，可主动调整
    case dynamic
    /// 服务端未声明扩展能力：保持原始分辨率 + 本地缩放
    case original
    /// 服务端拒绝调整（禁止/布局非法）→ 本会话不再尝试
    case compatibility(String)
    /// 用户选择固定分辨率
    case fixed(width: Int, height: Int)

    var label: String {
        switch self {
        case .detecting: return "检测分辨率能力…"
        case .dynamic: return "动态分辨率"
        case .original: return "原始分辨率"
        case .compatibility: return "兼容模式"
        case .fixed(let w, let h): return "固定 \(w)×\(h)"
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
    /// 未确认 ExtendedDesktopSize 时一律降级为原始分辨率，绝不让 UI 误报动态生效。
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
        case .matchWindow, .matchDisplay:
            return capabilities.supportsExtendedDesktopSize ? .dynamic : .original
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
