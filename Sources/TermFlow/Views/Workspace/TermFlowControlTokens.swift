import SwiftUI

/// 控件语义尺寸与光学参数。
///
/// 原生尺寸基线：macOS 27.2.1 / Xcode 27.2，使用真实 NSWindow + NSHostingView 实测。
/// 不同原生控件保留各自比例；视觉高度与点击区域分离，不为取整或统一而拉伸系统控件。
enum TermFlowControlTokens {
    // MARK: 原生实测视觉高度（中文“连接”、系统默认字体）
    static let buttonMini: CGFloat = 13
    static let buttonSmall: CGFloat = 20
    static let buttonRegular: CGFloat = 24

    static let segmentedMini: CGFloat = 16
    static let segmentedSmall: CGFloat = 20
    static let segmentedRegular: CGFloat = 24

    static let fieldMini: CGFloat = 19
    static let fieldSmall: CGFloat = 22
    static let fieldRegular: CGFloat = 24

    // MARK: 自绘控件语义尺寸（参照对应原生控件，而非全局硬性等高）
    static let controlCompact = segmentedMini
    static let controlStandard = buttonSmall
    static let controlEmphasis = buttonRegular

    // MARK: 独立点击区域（视觉尺寸与点击区域分离）
    static let hitCompact: CGFloat = 28
    static let hitStandard: CGFloat = 30
    static let hitToolbar: CGFloat = 30
    /// 图标按钮目标点击区域：视觉 28–30，四周适度外扩（不再强制 44 视觉尺寸）
    static let hitTarget: CGFloat = 36

    // MARK: 页面按钮（v0.28.82 紧凑型桌面规范）
    /// 标准按钮 29pt / 主要按钮 30pt
    static let pageButtonHeight: CGFloat = 29
    static let pageButtonHeightPrimary: CGFloat = 30
    static let pageButtonFont: CGFloat = 13
    static let pageButtonIconFont: CGFloat = 14
    static let pageButtonPaddingH: CGFloat = 11
    static let pageButtonPaddingV: CGFloat = 4.5
    static let pageButtonRadius: CGFloat = 7.5
    static let pageButtonIconGap: CGFloat = 5.5

    // MARK: 圆角
    static let radiusXS: CGFloat = 4
    static let radiusSM: CGFloat = 6
    static let radiusMD: CGFloat = 8
    static let radiusLG: CGFloat = 10
    static let radiusXL: CGFloat = 12

    // MARK: 图标光学尺寸
    static let iconInline: CGFloat = 13
    static let iconRegular: CGFloat = 15
    static let iconToolbar: CGFloat = 13
    static let iconNav: CGFloat = 16

    // MARK: 间距与选中填充
    static let gapXS: CGFloat = 4
    static let gapSM: CGFloat = 6
    static let gapMD: CGFloat = 8
    static let gapLG: CGFloat = 12
    static let fillAlpha: Double = 0.12
}
