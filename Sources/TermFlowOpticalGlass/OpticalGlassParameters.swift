import SwiftUI

// MARK: - TF-LIQUID-GLASS-02：Liquid Glass 光学参数
//
// 所有可调项集中在这里：玻璃透射档位、折射、边缘厚度、表面反射、形变弹性。
// 各个 View 不再持有自己的魔法数字；暗色 / 浅色是两套独立参数（不是简单取反）。

/// 系统玻璃材质档位。
///
/// 用枚举而不是直接存 `Glass`，是为了让整个参数类型在 macOS 15 上可编译：
/// `.clear` 更通透（暗色首选），`.regular` 带更多系统染色（浅色保证可读性）。
public enum OpticalGlassMaterial: Sendable, Equatable {
    case clear
    case regular
}

/// 玻璃所处状态：决定"要不要出光学、出多少"。
public enum OpticalGlassPhase: Sendable, Equatable {
    /// 闲置：只有一层安静的系统玻璃
    case resting
    /// 悬停：略微提亮边缘
    case hovering
    /// 按住：进入可交互玻璃，折射开启
    case pressed
    /// 拖动：折射 + 形变全开
    case dragging

    /// 是否处于"手在玻璃上"的状态
    public var isEngaged: Bool {
        self == .pressed || self == .dragging
    }
}

/// Liquid Glass 的全部光学参数。
public struct OpticalGlassParameters: Sendable, Equatable {
    // MARK: 玻璃主体（透射）

    /// 系统材质档位
    public var material: OpticalGlassMaterial = .clear
    /// 极淡染色（禁止用灰色填充假装玻璃，染色只用于校正明暗，不用于遮罩背景）
    public var tintColor: Color = .white
    /// 染色不透明度：暗色 ≤ 0.05，浅色 ≤ 0.06
    public var tintOpacity: Double = 0
    /// 玻璃下方投影强度（投影画在玻璃之外，避免系统材质离屏合成）
    public var shadowOpacity: Double = 0.18
    public var shadowRadius: CGFloat = 5
    public var shadowOffsetY: CGFloat = 1.5

    // MARK: 折射（背景透射 + 局部放大）

    /// 是否启用折射；关闭后内容层保持原样
    public var refractionEnabled: Bool = true
    /// 发生折射的边缘带宽度（pt）
    public var refractionEdgeBand: CGFloat = 9
    /// 边缘处最大外推位移（pt）：读成玻璃边缘的曲面压缩
    public var refractionBend: CGFloat = 3.6
    /// 玻璃中心对背景的放大倍率（1 = 不放大）
    public var refractionMagnification: CGFloat = 1.08

    // MARK: 边缘厚度（逐像素光照）

    /// 边缘高光带宽度（pt）
    public var rimBand: CGFloat = 5.5
    /// 顶部边缘高光强度（0…1）
    public var rimHighlight: Double = 0.55
    /// 底部边缘反射强度（0…1）
    public var rimShade: Double = 0.3
    /// 边缘高光颜色（顶部 / 底部）
    public var rimTopColor: Color = .white
    public var rimBottomColor: Color = .white
    /// 光来自上方多少（1 = 正上方，0 = 完全漫射）
    public var rimLightVerticality: Double = 0.85

    // MARK: 表面反射

    /// 表面反射强度（0…1，克制使用，禁止塑料高光）
    public var sheenOpacity: Double = 0.1
    /// 反射覆盖的高度比例（从顶边往下）
    public var sheenReach: CGFloat = 0.62
    /// 反射沿横向的跨度（占宽度比例）
    public var sheenSpan: CGFloat = 0.85

    // MARK: 形变弹性

    /// 每 1 pt/s 横向速度换算的拉伸量（pt）
    public var stretchPerVelocity: CGFloat = 0.0026
    /// 最大拉伸量（pt）
    public var maxStretch: CGFloat = 4.2
    /// 拉伸时高度回缩比例
    public var squashRatio: CGFloat = 0.4
    /// 拉伸弹簧角频率（rad/s）
    public var stretchFrequency: CGFloat = 24
    /// 拉伸弹簧阻尼比（<1 有一次克制回弹）
    public var stretchDamping: CGFloat = 0.62
    /// 速度平滑时间常数（s）
    public var velocityTau: CGFloat = 0.045

    // MARK: 青音接入（环境色 / 接触光 / 方向高光 / 表面不透明度）

    /// 贴合背景的环境色（仅极淡染色，默认不启用）
    public var ambientTintColor: Color = .white
    /// 环境色不透明度（青音按反光档位给出，上限 0.08）
    public var ambientTintOpacity: Double = 0
    /// 接触点附近的局部提亮强度（0…1）
    public var contactHighlight: Double = 0
    /// 接触光半径（相对短边的比例）
    public var contactRadius: CGFloat = 0.62
    /// 方向性高光强度（0…1，crystal 档位使用）
    public var glintOpacity: Double = 0
    /// 方向性高光宽度（占横向比例）
    public var glintWidth: CGFloat = 0.16
    /// 玻璃表面层不透明度（只作用于玻璃，不淡出文字与图标）
    public var surfaceOpacity: Double = 1

    public init() {}

    public init(material: OpticalGlassMaterial,
                tintColor: Color,
                tintOpacity: Double,
                shadowOpacity: Double,
                shadowRadius: CGFloat,
                shadowOffsetY: CGFloat,
                refractionEnabled: Bool,
                refractionEdgeBand: CGFloat,
                refractionBend: CGFloat,
                refractionMagnification: CGFloat,
                rimBand: CGFloat,
                rimHighlight: Double,
                rimShade: Double,
                rimTopColor: Color,
                rimBottomColor: Color,
                rimLightVerticality: Double,
                sheenOpacity: Double,
                sheenReach: CGFloat,
                sheenSpan: CGFloat,
                stretchPerVelocity: CGFloat,
                maxStretch: CGFloat,
                squashRatio: CGFloat,
                stretchFrequency: CGFloat,
                stretchDamping: CGFloat,
                velocityTau: CGFloat,
                ambientTintColor: Color = .white,
                ambientTintOpacity: Double = 0,
                contactHighlight: Double = 0,
                contactRadius: CGFloat = 0.62,
                glintOpacity: Double = 0,
                glintWidth: CGFloat = 0.16,
                surfaceOpacity: Double = 1) {
        self.material = material
        self.tintColor = tintColor
        self.tintOpacity = tintOpacity
        self.shadowOpacity = shadowOpacity
        self.shadowRadius = shadowRadius
        self.shadowOffsetY = shadowOffsetY
        self.refractionEnabled = refractionEnabled
        self.refractionEdgeBand = refractionEdgeBand
        self.refractionBend = refractionBend
        self.refractionMagnification = refractionMagnification
        self.rimBand = rimBand
        self.rimHighlight = rimHighlight
        self.rimShade = rimShade
        self.rimTopColor = rimTopColor
        self.rimBottomColor = rimBottomColor
        self.rimLightVerticality = rimLightVerticality
        self.sheenOpacity = sheenOpacity
        self.sheenReach = sheenReach
        self.sheenSpan = sheenSpan
        self.stretchPerVelocity = stretchPerVelocity
        self.maxStretch = maxStretch
        self.squashRatio = squashRatio
        self.stretchFrequency = stretchFrequency
        self.stretchDamping = stretchDamping
        self.velocityTau = velocityTau
        self.ambientTintColor = ambientTintColor
        self.ambientTintOpacity = ambientTintOpacity
        self.contactHighlight = contactHighlight
        self.contactRadius = contactRadius
        self.glintOpacity = glintOpacity
        self.glintWidth = glintWidth
        self.surfaceOpacity = surfaceOpacity
    }

    // MARK: 明暗两套

    /// 暗色：最高优先级场景。玻璃保持通透，靠边缘光与折射定义形状，不靠灰度填充。
    ///
    /// 实测（纹理背景，捕获窗口合成像素）：玻璃内部亮度 0.243 vs 背景 0.154，
    /// 去掉白色 sheen 与灰色填充后，抬升只剩系统材质自身的一层极薄提亮。
    public static let dark = OpticalGlassParameters(
        material: .clear,
        tintColor: .black,
        tintOpacity: 0.02,
        shadowOpacity: 0.42,
        shadowRadius: 6,
        shadowOffsetY: 2,
        refractionEnabled: true,
        refractionEdgeBand: 9,
        refractionBend: 4.0,
        refractionMagnification: 1.09,
        rimBand: 6,
        rimHighlight: 0.55,
        rimShade: 0.28,
        rimTopColor: .white,
        rimBottomColor: .white,
        rimLightVerticality: 0.9,
        sheenOpacity: 0.03,
        sheenReach: 0.28,
        sheenSpan: 0.9,
        stretchPerVelocity: 0.0026,
        maxStretch: 4.2,
        squashRatio: 0.4,
        stretchFrequency: 24,
        stretchDamping: 0.62,
        velocityTau: 0.045
    )

    /// 浅色：不得泛白、不得过曝。玻璃以极淡的中性染色 + 边缘厚度建立层次。
    ///
    /// 顶部白边给高光，底部改走暗边（rimBottomColor = black）形成玻璃厚度，
    /// 因此不需要任何白色填充层；实测玻璃内部 0.926 vs 背景 0.986。
    public static let light = OpticalGlassParameters(
        material: .clear,
        tintColor: .black,
        tintOpacity: 0.02,
        shadowOpacity: 0.16,
        shadowRadius: 5,
        shadowOffsetY: 1.5,
        refractionEnabled: true,
        refractionEdgeBand: 8,
        refractionBend: 2.8,
        refractionMagnification: 1.06,
        rimBand: 5.5,
        rimHighlight: 0.85,
        rimShade: 0.18,
        rimTopColor: .white,
        rimBottomColor: .black,
        rimLightVerticality: 0.8,
        sheenOpacity: 0.04,
        sheenReach: 0.3,
        sheenSpan: 0.85,
        stretchPerVelocity: 0.0026,
        maxStretch: 4.2,
        squashRatio: 0.4,
        stretchFrequency: 24,
        stretchDamping: 0.62,
        velocityTau: 0.045
    )

    /// 按状态派生：手放上去时边缘更亮、折射更明显，但仍在克制范围内。
    public func engaged() -> OpticalGlassParameters {
        var result = self
        result.rimHighlight = min(1, rimHighlight * 1.22)
        result.rimShade = min(1, rimShade * 1.1)
        result.sheenOpacity = min(0.35, sheenOpacity * 1.35)
        result.refractionBend = refractionBend * 1.15
        result.shadowOpacity = min(0.6, shadowOpacity * 1.15)
        result.shadowRadius = shadowRadius + 1
        result.contactHighlight = min(1, contactHighlight * 1.25)
        result.glintOpacity = min(0.35, glintOpacity * 1.2)
        return result
    }

    /// 悬停：只在闲置与操作之间插值一点点
    public func hovering() -> OpticalGlassParameters {
        var result = self
        result.rimHighlight = min(1, rimHighlight * 1.1)
        result.sheenOpacity = min(0.35, sheenOpacity * 1.12)
        result.contactHighlight = min(1, contactHighlight * 1.08)
        result.glintOpacity = min(0.35, glintOpacity * 1.05)
        return result
    }

    /// 按状态选参数
    public func resolved(for phase: OpticalGlassPhase) -> OpticalGlassParameters {
        switch phase {
        case .resting: return self
        case .hovering: return hovering()
        case .pressed, .dragging: return engaged()
        }
    }
}
