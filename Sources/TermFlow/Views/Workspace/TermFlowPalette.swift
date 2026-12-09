import SwiftUI
import AppKit

// MARK: - TermFlow 调色板（V2.0 UI Phase 1）
// 专业深色为默认，同时支持系统浅色；dyn() 跟随 appearance
// v0.9.1：旧 UI（VSCode 风格视图集）已整体清理，本文件为唯一调色板；
// Color/NSColor hex 扩展自 GlassStyle 迁入（dyn() 依赖）

enum TermFlowPalette {

    private static func dyn(_ light: UInt32, _ dark: UInt32) -> Color {
        Color(NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .vibrantDark, .accessibilityHighContrastDarkAqua]) != nil
            return isDark ? NSColor(hex: dark) : NSColor(hex: light)
        })
    }

    // 背景层次（深 → 浅）
    static let windowBackground = dyn(0xF3F4F6, 0x0F1115)      // 最底层
    static let panelBackground = dyn(0xFFFFFF, 0x16181D)       // 三栏面板
    static let panelSubBackground = dyn(0xF7F8FA, 0x1B1E24)   // 面板内层次（表头/工具行）
    static let cardBackground = dyn(0xFBFBFD, 0x1E222A)       // 监控卡片
    static let terminalBackground = dyn(0xFAFBFC, 0x0A0C10)   // 终端底色
    static let railBackground = dyn(0xE9EAEE, 0x13161B)       // 全局导航栏
    static let toolbarBackground = dyn(0xEEF0F3, 0x12141A)    // 顶部工具条
    static let bottomBarBackground = dyn(0xE9EAEE, 0x12141A)  // 底部状态条

    // 文本
    static let textPrimary = dyn(0x1F2328, 0xE6E9EF)
    static let textSecondary = dyn(0x5A6070, 0x8B93A3)
    // 辅助文字：浅色 #68707D / 深色 #8A93A3，在窗口与面板底色上对比度 ≥4.5:1
    static let textTertiary = dyn(0x68707D, 0x8A93A3)

    // 状态与强调（11.3：状态色不可只靠颜色，需配图标/文字——视图层遵守）
    /// 强调色（v0.28.14）：跟随设置「通用 › 强调色」（UserDefaults "app.accent"，默认跟随系统）。
    /// 计算属性直读 UserDefaults——设置变更后下一次视图求值即取新色，无需重启；
    /// let→var 对既有调用点源码兼容。"blue" 为 TermFlow 品牌蓝（v0.28.13 前的硬编码值）
    static var accent: Color {
        switch UserDefaults.standard.string(forKey: "app.accent") ?? "system" {
        case "blue": return dyn(0x2563EB, 0x3B82F6)
        case "purple": return dyn(0x7C3AED, 0xA78BFA)
        case "pink": return dyn(0xDB2777, 0xF472B6)
        case "orange": return dyn(0xEA580C, 0xFB923C)
        case "green": return dyn(0x16A34A, 0x4ADE80)
        case "graphite": return dyn(0x374151, 0x9CA3AF)
        default: return Color(nsColor: .controlAccentColor)
        }
    }
    static let statusOK = dyn(0x1DA75B, 0x34C77B)
    static let statusWarn = dyn(0xD98A06, 0xF5A623)
    static let statusError = dyn(0xD93A3F, 0xE5484D)
    static let statusInfo = dyn(0x1D7FB8, 0x2D9CDB)

    // 交互
    static let rowHover = dyn(0xEDF0F4, 0x232730)
    static let rowSelected = dyn(0xE1EAFB, 0x253355)
    static let divider = dyn(0xDDE0E6, 0x262B33)
    static let controlBackground = dyn(0xFFFFFF, 0x22262F)
    // 分段控件（v0.28.62）：轨道与选中滑块，浅色灰轨白块 / 深色暗轨浅块
    static let segmentTrack = dyn(0xECEEF2, 0x1B1E24)
    static let segmentSelected = dyn(0xFFFFFF, 0x2A2F39)
    /// 进度环 / 用量条轨道（v0.39.2）：分段控件的暗轨在深色面板上几乎与底色同色，
    /// 2pt 细环会「只剩一截弧、看不出总量」。轨道单独提亮到可辨识（深色 ≥2:1 图形对比）。
    static let gaugeTrack = dyn(0xDCE0E7, 0x454E5D)

    // 图表曲线（深浅同色系，蓝=下行/主指标，红=上行/告警，绿=内存）
    static let chartBlue = dyn(0x2563EB, 0x4F8EF7)
    static let chartRed = dyn(0xD93A3F, 0xEF5A5F)
    static let chartGreen = dyn(0x1DA75B, 0x3FBE7E)
    static let chartYellow = dyn(0xD98A06, 0xF5A623)
    static let chartPurple = dyn(0x7C5CD6, 0x9B7EF2)
    /// 橙（v0.28.1：监控网络上行/磁盘写入折线）
    static let chartOrange = dyn(0xD97706, 0xF59E0B)

    // 尺寸（V2.0 §2.2：全屏宽优先保中央；左右栏允许用户调整并持久化）
    /// 左侧全局导航栏宽度：仅保证红绿灯放得下 + 少量呼吸位。
    /// v0.28.140：68 → 56（用户反馈偏宽），会话面板左边界随之前移
    static let railWidth: CGFloat = 56
    /// 右侧导航栏宽度：没有红绿灯，保持紧凑。
    static let rightRailWidth: CGFloat = 42
    /// 导航项选中区域：正方形（左 46 / 右 40，与栏宽各留 5pt 边距）
    static let railSelectionSize: CGFloat = 46
    static let rightRailSelectionSize: CGFloat = 40
    // v0.28.139：会话面板默认宽度收窄（用户反馈偏宽），让主内容区向左多占一些
    static let leftPanelIdeal: CGFloat = 272    // 272–320
    static let leftPanelMin: CGFloat = 220
    static let leftPanelMax: CGFloat = 460
    // 右侧内容区 300–560：默认取可用的最窄宽度，把空间留给中央终端。
    // 300 已按监控进程表 / AI 输入卡片的最小可用布局校准（见 MonitorWorkspaceView 行宽）。
    static let rightPanelIdeal: CGFloat = 300
    static let rightPanelMin: CGFloat = 300
    static let rightPanelMax: CGFloat = 560
    static let toolbarHeight: CGFloat = 44      // v0.14.0：单行 unified toolbar（红绿灯同排）
    static let bottomBarHeight: CGFloat = 28    // 状态栏：紧凑、不抢内容
}

// MARK: - 基础扩展（v0.9.1 旧 UI 清理时自 GlassStyle 迁入；dyn() 依赖）

// MARK: - 文件图标类别色（TF-NETCATTY-01）
// 与 Netcatty 的类别划分一致，但颜色全部取 TermFlow 既有令牌，不引入新资源。

extension FileIconTint {
    var color: Color {
        switch self {
        case .folder: return TermFlowPalette.accent
        case .blue: return TermFlowPalette.chartBlue
        case .green: return TermFlowPalette.chartGreen
        case .orange: return TermFlowPalette.chartOrange
        case .red: return TermFlowPalette.chartRed
        case .yellow: return TermFlowPalette.chartYellow
        case .purple: return TermFlowPalette.chartPurple
        case .pink: return TermFlowPalette.chartPurple
        case .cyan: return TermFlowPalette.statusInfo
        case .amber: return TermFlowPalette.chartYellow
        case .gray: return TermFlowPalette.textTertiary
        case .secondary: return TermFlowPalette.textSecondary
        }
    }
}

extension Color {
    init(hex: UInt32) {
        let r = Double((hex >> 16) & 0xFF) / 255
        let g = Double((hex >> 8) & 0xFF) / 255
        let b = Double(hex & 0xFF) / 255
        self.init(.sRGB, red: r, green: g, blue: b, opacity: 1)
    }
}

extension NSColor {
    convenience init(hex: UInt32) {
        self.init(
            red: CGFloat((hex >> 16) & 0xFF) / 255,
            green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255,
            alpha: 1
        )
    }
}
