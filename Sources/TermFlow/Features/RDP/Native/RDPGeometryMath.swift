import CoreGraphics
import Foundation

/// RDP 尺寸四域换算层（v0.28.38，用户批复方案——本文件为唯一事实源）。
///
/// 域定义与关系：
/// - L Logical：macOS 逻辑点（`NSView.bounds`）
/// - B Backing：macOS 物理像素（L × backingScaleFactor）
/// - R Remote：Windows 远程桌面像素（连接建立或用户显式应用时确定的会话尺寸）
/// - T Texture：Metal 纹理像素（= R，1:1 重建，见 RDPMetalView.rebuildTexture）
///
/// 呈现：T → drawable(=当前 B) 经画面缩放模式（Fit/Fill/100%）映射（本地呈现层）。
/// 窗口缩放/全屏/跨屏 backingScale 变化会自动重算 R 并请求远端调整；
/// C 层 500ms 去抖 + 尺寸/缩放去重保证拖动期间只发最后一次。
/// 状态条「应用窗口尺寸」保留为手动兜底。
///
/// Windows 逻辑像素 = R ÷ (DesktopScaleFactor/100)；物理观感目标：
/// 1 个 Windows 逻辑像素 ≈ 1 个 Mac 逻辑点 ⇔ DesktopScaleFactor = backingScale×100。
/// `DesktopScaleFactor` = Windows UI 缩放（本层唯一缩放杠杆）；
/// `DeviceScaleFactor` = 设备物理 DPI，恒 100（与 UI 缩放无关，不得混用）。
///
/// 自动档按 **RDP 窗口当前所在显示器** 的 backingScaleFactor 计算
/// （NSWindow.backingScaleFactor 随窗口所在屏变化）。
enum RDPGeometryMath {
    // MARK: - 域转换

    /// L → B（逻辑点 × backing 缩放）
    static func backingSize(logical: CGSize, backingScale: CGFloat) -> CGSize {
        CGSize(width: max(1, logical.width * backingScale),
               height: max(1, logical.height * backingScale))
    }

    /// B → R（远程桌面像素 = backing 像素；方案核心）
    static func remoteSize(backing: CGSize) -> CGSize { backing }

    /// R 钳制（与 C 侧 settings 赋值同款：宽 200..8192 / 高 150..8192）
    ///
    /// 取整方向与历史实现一致：**截断**（`terms->desktop_width = (uint32_t)w` 即截断）。
    /// 11/11 实测初始桌面 3072×1857 即 1327×0.7×2 = 1857.8 截断所得——改成四舍五入
    /// 会得到 1858，与实测不符。
    static func clampRemote(size: CGSize) -> CGSize {
        CGSize(width: min(max(size.width.rounded(.down), 200), 8192),
               height: min(max(size.height.rounded(.down), 150), 8192))
    }

    // MARK: - Windows UI 缩放档位（经 Display Control Monitor Layout 传递）

    enum UIScaleOption: Int, CaseIterable, Identifiable {
        case auto = 0     // = backingScaleFactor × 100（跟随当前显示器）
        case s125 = 125
        case s150 = 150
        case s175 = 175
        case s200 = 200
        var id: Int { rawValue }
        var label: String {
            self == .auto ? "自动" : "\(rawValue)%"
        }
    }

    /// 档位 → DesktopScaleFactor（自动档 = backingScale×100；
    /// MS-RDPEDISP DISPLAY_CONTROL_MONITOR_LAYOUT 合法范围 100..500）
    static func desktopScaleFactor(option: UIScaleOption, backingScale: CGFloat) -> Int {
        let percent = option == .auto ? Int((backingScale * 100).rounded()) : option.rawValue
        return min(max(percent, 100), 500)
    }

    /// 一次换算的完整目标（R + 两个缩放参数——随 SendMonitorLayout 下发）
    struct RemoteTarget {
        let size: CGSize              // R
        let desktopScaleFactor: Int   // Windows UI 缩放 %
        let deviceScaleFactor: Int    // 恒 100（设备物理 DPI，非 UI 缩放）
    }

    /// L + 档位 → R + 缩放请求（动态分辨率唯一入口）。
    /// `maxDimension > 0` 时按长边等比限制远端像素，用于动态自适应的清晰度取舍。
    static func remoteTarget(logical: CGSize, backingScale: CGFloat,
                             option: UIScaleOption,
                             maxDimension: Int = 0) -> RemoteTarget {
        var size = backingSize(logical: logical, backingScale: backingScale)
        let longEdge = max(size.width, size.height)
        if maxDimension > 0, longEdge > CGFloat(maxDimension) {
            let scale = CGFloat(maxDimension) / longEdge
            size = CGSize(width: size.width * scale, height: size.height * scale)
        }
        return RemoteTarget(size: clampRemote(size: size),
                            desktopScaleFactor: desktopScaleFactor(option: option, backingScale: backingScale),
                            deviceScaleFactor: 100)
    }

    // MARK: - 初始连接估算（连接期无视图尺寸——中央区占比估计）
    // 连接建立后首帧/布局会按真实视图尺寸自动精化。

    /// 0.6/0.7 = 主工作区中央区占比（Phase 2 起的估计系数，收敛于此处统一管理）
    static func initialRemoteEstimate(visibleFrame: CGRect, backingScale: CGFloat) -> CGSize {
        let central = CGSize(width: visibleFrame.width * 0.6,
                             height: visibleFrame.height * 0.7)
        return clampRemote(size: backingSize(logical: central, backingScale: backingScale))
    }

    // MARK: - 画面缩放模式（本地呈现，不影响远程分辨率）

    enum ZoomMode: String, CaseIterable, Identifiable {
        case fit       // 适应窗口：保持比例完整显示（letterbox，默认本地模式）
        case fill      // 拉伸填充：填满视图并裁切（cover）
        case original  // 1:1 原始尺寸：按原始像素 1:1（超出 drawable 居中裁剪）
        var id: String { rawValue }
    }
}
