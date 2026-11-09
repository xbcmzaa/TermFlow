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
    // 辅助文字：浅色 #6B7280 / 深色 #8A93A3，对比度 ≥4.5:1（HIG 可读性下限）
    static let textTertiary = dyn(0x6B7280, 0x8A93A3)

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

    // 图表曲线（深浅同色系，蓝=下行/主指标，红=上行/告警，绿=内存）
    static let chartBlue = dyn(0x2563EB, 0x4F8EF7)
    static let chartRed = dyn(0xD93A3F, 0xEF5A5F)
    static let chartGreen = dyn(0x1DA75B, 0x3FBE7E)
    static let chartYellow = dyn(0xD98A06, 0xF5A623)
    static let chartPurple = dyn(0x7C5CD6, 0x9B7EF2)
    /// 橙（v0.28.1：监控网络上行/磁盘写入折线）
    static let chartOrange = dyn(0xD97706, 0xF59E0B)

    // 尺寸（V2.0 §2.2：全屏宽优先保中央；左右栏允许用户调整并持久化）
    static let railWidth: CGFloat = 50          // 紧凑侧栏（HIG：macOS 侧栏可收起）
    static let leftPanelIdeal: CGFloat = 300    // 280–320
    static let leftPanelMin: CGFloat = 220
    static let leftPanelMax: CGFloat = 460
    static let rightPanelIdeal: CGFloat = 360   // 340–400
    static let rightPanelMin: CGFloat = 300
    static let rightPanelMax: CGFloat = 500
    static let toolbarHeight: CGFloat = 44      // v0.14.0：单行 unified toolbar（红绿灯同排）
    static let bottomBarHeight: CGFloat = 28    // 状态栏：紧凑、不抢内容
}

// MARK: - 基础扩展（v0.9.1 旧 UI 清理时自 GlassStyle 迁入；dyn() 依赖）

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

// MARK: - 主操作按钮（实心 accent；替代已清理的 VSCodePrimaryButtonStyle）

struct TermFlowPrimaryButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(.white)
            .padding(.horizontal, 12)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(configuration.isPressed ? TermFlowPalette.accent.opacity(0.8) : TermFlowPalette.accent)
            )
    }
}
