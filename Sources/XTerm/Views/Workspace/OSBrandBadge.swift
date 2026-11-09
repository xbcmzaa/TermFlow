import SwiftUI

// MARK: - 操作系统品牌徽标（v0.28.5：中央服务器表格名称列图标）
//
// 依据：最近一次监控采集回写库的 osName（/etc/os-release PRETTY_NAME，
// 如 "Ubuntu 22.04.4 LTS"）；RDP 会话无 SSH 监控采集，按协议推断 Windows。
// 未连接过且非 RDP → unknown（沿用橙色 server.rack 徽标，不伪造）。
//
// 视觉：沿用表格既有语言——20pt 圆形品牌色底 + 白色简化标记。
// Windows（4 圆角窗格）、Ubuntu（Circle of Friends 环+3点）、Debian（开螺旋）、
// macOS（苹果轮廓）绘制真实徽标的简化形；CentOS/RHEL/Rocky/Alma/Fedora/
// openSUSE/Arch 用品牌色圆 + 白色首字母；通用 Linux 用简笔企鹅（浅底保黑白对比）。
// 商标用于识别主机系统（nominative use），非品牌宣传。

enum OSBrand: String, CaseIterable {
    case windows
    case ubuntu
    case debian
    case centos
    case rhel        // Red Hat Enterprise Linux
    case rocky       // Rocky Linux
    case alma        // AlmaLinux
    case fedora
    case suse        // openSUSE / SLES
    case arch
    case macos
    case linux       // 识别不出的具体发行版但明确是 Linux
    case unknown

    /// 由采集到的系统名（PRETTY_NAME 等）+ 会话协议推断品牌
    /// - RDP 协议基本只有 Windows 主机使用：osName 未知时按 Windows 展示
    static func detect(osName: String?, proto: SessionProtocol?) -> OSBrand {
        let name = (osName ?? "").lowercased()
        if !name.isEmpty {
            if name.contains("ubuntu") { return .ubuntu }
            if name.contains("debian") { return .debian }
            if name.contains("centos") { return .centos }
            if name.contains("rocky") { return .rocky }
            if name.contains("almalinux") { return .alma }
            if name.contains("red hat") || name.contains("rhel") { return .rhel }
            if name.contains("fedora") { return .fedora }
            if name.contains("suse") { return .suse }
            if name.contains("arch") { return .arch }
            if name.contains("windows") || name.contains("microsoft") { return .windows }
            if name.contains("darwin") || name.contains("macos") || name.contains("mac os") { return .macos }
            if name.contains("linux") { return .linux }
        }
        if proto == .rdp { return .windows }
        return .unknown
    }

    /// 品牌主色（徽标圆底）
    var brandColor: Color {
        switch self {
        case .windows: return Color(red: 0, green: 0.47, blue: 0.84)       // #0078D6
        case .ubuntu: return Color(red: 0.914, green: 0.329, blue: 0.125)  // #E95420
        case .debian: return Color(red: 0.843, green: 0.04, blue: 0.325)   // #D70A53
        case .centos: return Color(red: 0.576, green: 0.133, blue: 0.475)  // #932279
        case .rhel: return Color(red: 0.933, green: 0, blue: 0)             // #EE0000
        case .rocky: return Color(red: 0.106, green: 0.663, blue: 0.522)    // #1BA98D
        case .alma: return Color(red: 0.208, green: 0.357, blue: 0.796)     // #355BCB
        case .fedora: return Color(red: 0.318, green: 0.635, blue: 0.855)   // #51A2DA
        case .suse: return Color(red: 0.451, green: 0.729, blue: 0.145)    // #73BA25
        case .arch: return Color(red: 0.09, green: 0.576, blue: 0.82)       // #1793D1
        case .macos: return Color(red: 0.23, green: 0.23, blue: 0.25)
        case .linux: return Color(white: 0.94)   // 企鹅专用浅底（见 PenguinMarkHolder）
        case .unknown: return TermFlowPalette.chartOrange.opacity(0.85)
        }
    }

    /// 简要名称（无障碍/提示用）
    var label: String {
        switch self {
        case .windows: return "Windows"
        case .ubuntu: return "Ubuntu"
        case .debian: return "Debian"
        case .centos: return "CentOS"
        case .rhel: return "Red Hat Enterprise Linux"
        case .rocky: return "Rocky Linux"
        case .alma: return "AlmaLinux"
        case .fedora: return "Fedora"
        case .suse: return "SUSE"
        case .arch: return "Arch Linux"
        case .macos: return "macOS"
        case .linux: return "Linux"
        case .unknown: return "未知系统"
        }
    }
}

// MARK: - 徽标视图（20pt 圆底 + 白色标记）

struct OSBrandBadge: View {
    let kind: OSBrand
    /// 徽标直径（默认 20pt，与表格行既有图标一致）
    var size: CGFloat = 20

    var body: some View {
        ZStack {
            Circle().fill(kind.brandColor)
            mark
        }
        .frame(width: size, height: size)
        .accessibilityLabel(kind.label)
    }

    @ViewBuilder
    private var mark: some View {
        switch kind {
        case .windows: WindowsMark()
        case .ubuntu: UbuntuMark()
        case .debian: DebianMark()
        case .macos: AppleMark()
        case .linux: PenguinMark()          // 浅底圆（brandColor 已是浅色）
        case .centos: LetterMark("C")
        case .rhel: LetterMark("R")
        case .rocky: LetterMark("R")
        case .alma: LetterMark("A")
        case .fedora: LetterMark("f")
        case .suse: LetterMark("S")
        case .arch: LetterMark("A")
        case .unknown: serverRackGlyph
        }
    }

    /// unknown 沿用原 server.rack 图标
    private var serverRackGlyph: some View {
        Image(systemName: "server.rack")
            .font(.system(size: size * 0.45, weight: .semibold))
            .foregroundStyle(.white)
    }
}

// MARK: - Windows：4 圆角窗格（Windows 11 平面窗格形）

private struct WindowsMark: View {
    var body: some View {
        let gap: CGFloat = 1.4
        let pane = (13.5 - gap) / 2   // 总宽 13.5pt（20pt 徽标内）
        VStack(spacing: gap) {
            HStack(spacing: gap) {
                RoundedRectangle(cornerRadius: 1.2).frame(width: pane, height: pane)
                RoundedRectangle(cornerRadius: 1.2).frame(width: pane, height: pane)
            }
            HStack(spacing: gap) {
                RoundedRectangle(cornerRadius: 1.2).frame(width: pane, height: pane)
                RoundedRectangle(cornerRadius: 1.2).frame(width: pane, height: pane)
            }
        }
        .foregroundStyle(.white)
    }
}

// MARK: - Ubuntu：Circle of Friends（圆环 + 环上均布 3 点；点略突出环外）

private struct UbuntuMark: View {
    var body: some View {
        let ringRadius: CGFloat = 4.6
        let dot: CGFloat = 3.2
        ZStack {
            Circle()
                .stroke(.white, lineWidth: 1.5)
                .frame(width: ringRadius * 2, height: ringRadius * 2)
            ForEach(0..<3, id: \.self) { i in
                // 点心位于环线外侧一点（官方 heads-on-ring 意象；
                // offset 后 rotationEffect 绕原中心旋转 → 120° 均布）
                Circle()
                    .fill(.white)
                    .frame(width: dot, height: dot)
                    .offset(y: -(ringRadius + dot * 0.42))
                    .rotationEffect(.degrees(Double(i) * 120))
            }
        }
    }
}

// MARK: - Debian：开螺旋（白色弧线，两段半径递增）

private struct DebianMark: View {
    var body: some View {
        ZStack {
            // 内弧：大半圈
            Circle()
                .trim(from: 0.28, to: 0.95)
                .stroke(.white, style: StrokeStyle(lineWidth: 1.7, lineCap: .round))
                .frame(width: 10.4, height: 10.4)
            // 外弧：不到半圈，与内弧首尾呼应形成螺旋展开
            Circle()
                .trim(from: 0.9, to: 1.18)
                .stroke(.white, style: StrokeStyle(lineWidth: 1.7, lineCap: .round))
                .frame(width: 13.4, height: 13.4)
            // 中心点
            Circle()
                .fill(.white)
                .frame(width: 1.9, height: 1.9)
                .offset(x: 1.1, y: -1.1)
        }
    }
}

// MARK: - macOS：苹果轮廓（简笔形：双瓣底 + 顶部凹口 + 叶片）

private struct AppleMark: View {
    var body: some View {
        AppleBody()
            .fill(.white)
            .frame(width: 10.4, height: 11.2)
            .offset(y: 0.8)
        // 叶片（旋转椭圆；叶根贴近凹口右上方）
        Ellipse()
            .fill(.white)
            .frame(width: 3.4, height: 1.9)
            .rotationEffect(.degrees(40))
            .offset(x: 1.9, y: -5.5)
    }

    private struct AppleBody: Shape {
        func path(in rect: CGRect) -> Path {
            // 比例坐标（w/h 归一化）：顶部中央凹口 → 左肩 → 左侧鼓圆 →
            // 左底瓣 → 底部中央微凹 → 右底瓣 → 右侧 → 右肩 → 回凹口
            let w = rect.width, h = rect.height
            func pt(_ fx: Double, _ fy: Double) -> CGPoint {
                CGPoint(x: rect.minX + w * fx, y: rect.minY + h * fy)
            }
            var p = Path()
            p.move(to: pt(0.50, 0.15))                                    // A 凹口底
            p.addQuadCurve(to: pt(0.32, 0.07), control: pt(0.41, 0.02))   // A→B 左凹口壁
            p.addQuadCurve(to: pt(0.17, 0.12), control: pt(0.24, 0.00))   // B→C 左肩圆顶
            p.addQuadCurve(to: pt(0.00, 0.36), control: pt(0.02, 0.13))    // C→D 左侧
            p.addQuadCurve(to: pt(0.15, 0.91), control: pt(-0.06, 0.65))  // D→E 左外鼓到底瓣
            p.addQuadCurve(to: pt(0.50, 0.87), control: pt(0.25, 1.03))   // E→F 底瓣到中央微凹
            p.addQuadCurve(to: pt(0.85, 0.91), control: pt(0.75, 1.03))   // F→G
            p.addQuadCurve(to: pt(1.00, 0.36), control: pt(1.06, 0.65))   // G→H 右外鼓
            p.addQuadCurve(to: pt(0.83, 0.12), control: pt(0.98, 0.13))   // H→I 右侧
            p.addQuadCurve(to: pt(0.68, 0.07), control: pt(0.76, 0.00))   // I→J 右肩圆顶
            p.addQuadCurve(to: pt(0.50, 0.15), control: pt(0.59, 0.02))   // J→A 右凹口壁
            p.closeSubpath()
            return p
        }
    }
}

// MARK: - 通用 Linux：Tux 简笔（黑头黑身 + 白腹白脸 + 橙喙橙脚；浅底圆）

private struct PenguinMark: View {
    var body: some View {
        // 身体（黑蛋形）
        Ellipse()
            .fill(Color(white: 0.12))
            .frame(width: 8.2, height: 9.6)
            .offset(y: 0.6)
        // 头（黑色，与身连体）
        Circle()
            .fill(Color(white: 0.12))
            .frame(width: 6.4, height: 6.4)
            .offset(y: -2.4)
        // 白脸（头下半部，喙坐其上）
        Ellipse()
            .fill(.white)
            .frame(width: 4.6, height: 3.4)
            .offset(y: -1.6)
        // 喙（橙）
        RoundedRectangle(cornerRadius: 0.7)
            .fill(Color(red: 1.0, green: 0.6, blue: 0.08))
            .frame(width: 2.6, height: 1.5)
            .offset(y: -1.1)
        // 白腹（下半身）
        Ellipse()
            .fill(.white)
            .frame(width: 5.2, height: 6.4)
            .offset(y: 1.6)
        // 双脚（橙）
        ForEach([-1.7, 1.7], id: \.self) { x in
            RoundedRectangle(cornerRadius: 0.8)
                .fill(Color(red: 1.0, green: 0.6, blue: 0.08))
                .frame(width: 2.3, height: 1.3)
                .offset(x: x, y: 4.9)
        }
    }
}

// MARK: - 首字母徽标（CentOS/RHEL/Rocky/Alma/Fedora/SUSE/Arch）

private struct LetterMark: View {
    let letter: String
    init(_ letter: String) { self.letter = letter }

    var body: some View {
        Text(letter)
            .font(.system(size: 9, weight: .bold, design: .rounded))
            .foregroundStyle(.white)
            .minimumScaleFactor(0.7)
    }
}
