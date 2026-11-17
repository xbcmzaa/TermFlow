import SwiftUI

// MARK: - 系统预置命令详情（v0.31.0）
//
// 展示任务书 §9 要求的全部字段：名称、内容、功能说明、适用设备（环境/厂商）、
// 适用协议、风险等级、CLI 模式（经厂商映射展示）、参数说明；
// 敏感命令显示警告横幅；未实机验证命令标注「待验证」。

struct PresetDetailView: View {
    let preset: PresetCommand
    /// 命令中心上下文的厂商（用于 CLI 模式映射展示；nil = 无厂商语境）
    var vendor: DeviceVendor? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text(preset.name)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(TermFlowPalette.textPrimary)
                riskBadge
                sensitivityBadge
                if !preset.verified {
                    Text("待验证")
                        .font(.system(size: 9, weight: .medium))
                        .foregroundStyle(TermFlowPalette.textSecondary)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(TermFlowPalette.panelBackground))
                        .overlay(Capsule().strokeBorder(TermFlowPalette.divider))
                }
                if preset.isInteractive {
                    Text("交互式")
                        .font(.system(size: 9, weight: .medium))
                        .foregroundStyle(TermFlowPalette.statusWarn)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(TermFlowPalette.statusWarn.opacity(0.12)))
                }
            }

            Text(preset.commandTemplate)
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(TermFlowPalette.accent)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(TermFlowPalette.panelBackground)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(TermFlowPalette.divider)
                )

            Text(preset.description)
                .font(.system(size: 11))
                .foregroundStyle(TermFlowPalette.textSecondary)

            if let warning = preset.outputSensitivity.warningText {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.shield.fill")
                        .font(.system(size: 11))
                    Text(warning)
                        .font(.system(size: 10))
                }
                .foregroundStyle(TermFlowPalette.statusWarn)
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(TermFlowPalette.statusWarn.opacity(0.10))
                )
            }

            VStack(spacing: 6) {
                infoRow("适用协议", preset.protocols.map(\.label).sorted().joined(separator: "、"))
                infoRow("适用环境", preset.environments.map(\.label).sorted().joined(separator: "、"))
                infoRow("适用厂商", preset.vendors.map(\.label).sorted().joined(separator: "、"))
                infoRow("所需模式", cliModeText)
                if !preset.parameters.isEmpty {
                    infoRow("参数", preset.parameters.map(\.name).joined(separator: "、"))
                }
                if preset.requiresSystemd {
                    infoRow("依赖", "systemd（BusyBox 环境自动过滤）")
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(TermFlowPalette.panelSubBackground)
            )
        }
        .padding(12)
        .frame(maxWidth: 420, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(TermFlowPalette.windowBackground)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(TermFlowPalette.divider)
        )
    }

    /// CLI 模式展示：厂商语境映射优先（如 Cisco 特权 EXEC / 华为系统视图）；
    /// 该厂商无此模式语义时退回统一名称 + 通用说明。
    private var cliModeText: String {
        guard let mode = preset.requiredCLIMode else { return "不限" }
        if let vendor, let mapped = vendor.cliModeLabels[mode], !mapped.isEmpty {
            return mapped
        }
        return mode.label
    }

    private var riskBadge: some View {
        Text(preset.risk.label)
            .font(.system(size: 9, weight: .medium))
            .foregroundStyle(riskColor)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(Capsule().fill(riskColor.opacity(0.12)))
    }

    private var sensitivityBadge: some View {
        Group {
            if preset.outputSensitivity == .sensitive {
                Text("敏感输出")
                    .font(.system(size: 9, weight: .medium))
                    .foregroundStyle(TermFlowPalette.statusWarn)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(TermFlowPalette.statusWarn.opacity(0.12)))
            }
        }
    }

    private var riskColor: SwiftUI.Color {
        switch preset.risk {
        case .readOnly: return TermFlowPalette.statusOK
        case .low: return TermFlowPalette.accent
        case .medium: return TermFlowPalette.statusWarn
        case .high: return TermFlowPalette.statusError
        }
    }

    private func infoRow(_ title: String, _ value: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(title)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(TermFlowPalette.textTertiary)
                .frame(width: 52, alignment: .leading)
            Text(value)
                .font(.system(size: 10))
                .foregroundStyle(TermFlowPalette.textSecondary)
            Spacer(minLength: 0)
        }
    }
}
