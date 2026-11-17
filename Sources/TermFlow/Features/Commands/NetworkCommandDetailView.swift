import SwiftUI

// MARK: - 网络命令详情（Phase B / B2）
//
// 版式与 `PresetDetailView` 对齐（同一套 12pt 内边距 / 9 圆角 / infoRow），
// **只做最小增量**：不重做面板 UI，只补齐网络命令独有的四类信息 ——
// CLI 模式要求、模式切换、参数表（含必填 / 格式 / 枚举）、资料来源。
//
// 数据来源**只有一个**：`UnifiedCommand`（统一层已把 `NetworkCommandNode` 全字段映射好）。
// 本视图不读 JSON、不读 Repository、不推断任何缺失值：
//   - `allowedModes` 为空 → 明确写「模式无关（任何模式可见）」；
//   - 参数 `defaultValue` 全为空 → 明确写「知识库未声明默认值（不推断）」（审计 G-7）；
//   - `softwareRange` 为空 → 该行不显示（不编造版本范围）。

// MARK: - 弹窗外壳（与 PresetDetailSheet 同构）

struct NetworkCommandDetailSheet: View {
    @Environment(\.dismiss) private var dismiss
    let command: UnifiedCommand
    /// 当前会话厂商（用于 CLI 模式映射展示；nil = 无厂商语境）
    var vendor: DeviceVendor?

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Spacer()
                TermFlowIconButton(systemImage: "xmark", help: "关闭") { dismiss() }
            }
            .padding(.horizontal, 12)
            .padding(.top, 10)
            NetworkCommandDetailView(command: command, vendor: vendor)
                .padding(.horizontal, 12)
                .padding(.bottom, 14)
        }
        .background(TermFlowPalette.windowBackground)
    }
}

// MARK: - 详情内容

struct NetworkCommandDetailView: View {
    let command: UnifiedCommand
    var vendor: DeviceVendor? = nil

    private var network: NetworkAttributes? { command.networkAttributes }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header

            // 命令文本（完整路径；网络 CLI 里这就是"命令名"）
            Text(command.command)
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

            if let summary = command.summary, !summary.isEmpty {
                Text(summary)
                    .font(.system(size: 11))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            infoBlock
            parameterBlock
            provenanceBlock
        }
        .padding(12)
        .frame(maxWidth: 460, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(TermFlowPalette.windowBackground)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(TermFlowPalette.divider)
        )
    }

    // MARK: 标题行

    private var header: some View {
        HStack(spacing: 8) {
            Text(command.title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(TermFlowPalette.textPrimary)
                .lineLimit(2)
            riskBadge
            if command.safety.outputSensitivity == .sensitive {
                Text("敏感输出")
                    .font(.system(size: 9, weight: .medium))
                    .foregroundStyle(TermFlowPalette.statusWarn)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(TermFlowPalette.statusWarn.opacity(0.12)))
            }
            if command.verification != .verified {
                Text("未实机核实")
                    .font(.system(size: 9, weight: .medium))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(TermFlowPalette.panelBackground))
                    .overlay(Capsule().strokeBorder(TermFlowPalette.divider))
            }
        }
    }

    private var riskBadge: some View {
        Text(command.safety.risk.label)
            .font(.system(size: 9, weight: .medium))
            .foregroundStyle(riskColor)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(Capsule().fill(riskColor.opacity(0.12)))
    }

    private var riskColor: SwiftUI.Color {
        switch command.safety.risk {
        case .readOnly: return TermFlowPalette.statusOK
        case .low: return TermFlowPalette.accent
        case .medium: return TermFlowPalette.statusWarn
        case .high: return TermFlowPalette.statusError
        }
    }

    // MARK: 适用范围 / 模式

    private var infoBlock: some View {
        VStack(spacing: 6) {
            if !vendorLabels.isEmpty {
                infoRow("适用厂商", vendorLabels)
            }
            infoRow("模式要求", modeRequirementText)
            if let transition = modeTransitionText {
                infoRow("模式切换", transition)
            }
            if let platform = network?.platform, !platform.isEmpty {
                infoRow("适用平台", platform)
            }
            if let range = network?.softwareRange, !range.isEmpty {
                infoRow("版本范围", range)
            }
            if let source = command.provenance.source, !source.isEmpty {
                infoRow("资料来源", source)
            }
            infoRow("验证状态", command.verification == .verified ? "已实机核实" : "未实机核实")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(TermFlowPalette.panelSubBackground)
        )
    }

    /// 厂商标签取**声明集合**（描述性元数据，不做过滤）；`isGeneric` 不据此推断
    private var vendorLabels: String {
        let vendors = command.vendorScope?.declaredVendors ?? []
        guard !vendors.isEmpty else { return "" }
        return vendors.map(\.label).sorted().joined(separator: "、")
    }

    /// 模式要求：空集合 = 模式无关（与 `NetworkCommandNode.isVisible(in:)` 同语义）
    private var modeRequirementText: String {
        let modes = (network?.allowedModes ?? []).filter { $0 != .unknown }
        guard !modes.isEmpty else { return "模式无关（任何模式可见）" }
        return modes.map(localizedModeLabel).joined(separator: "、")
    }

    /// 模式切换：`enter` / `exit` 与目标模式分开表达，**不把目标模式当成当前模式**
    private var modeTransitionText: String? {
        guard let transition = network?.modeTransition else { return nil }
        let action = transition.type == .enter ? "进入" : "退出"
        guard let target = transition.targetMode else {
            return "\(action)（逐层退出，目标模式不定）"
        }
        return "\(action) → \(localizedModeLabel(target))"
    }

    /// 模式名按**当前厂商语境**展示（Cisco 特权 EXEC / 华为系统视图）；无映射时退回统一名称
    private func localizedModeLabel(_ mode: CLIMode) -> String {
        if let vendor, let mapped = vendor.cliModeLabels[mode], !mapped.isEmpty {
            return mapped
        }
        return mode.label
    }

    // MARK: 参数

    @ViewBuilder
    private var parameterBlock: some View {
        if command.parameters.isEmpty {
            Text("该命令的可靠用法无需参数（知识库未声明参数）")
                .font(.system(size: 10))
                .foregroundStyle(TermFlowPalette.textTertiary)
                .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            VStack(alignment: .leading, spacing: 6) {
                Text("参数（\(command.parameters.count)）")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                ForEach(command.parameters, id: \.name) { parameter in
                    parameterRow(parameter)
                }
                if command.parameters.allSatisfy({ $0.defaultValue == nil }) {
                    // 审计 G-7：知识库数据模型无 default 字段 —— 如实说明，不编造默认值
                    Text("参数默认值：知识库未声明（不推断）")
                        .font(.system(size: 9))
                        .foregroundStyle(TermFlowPalette.textTertiary)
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
    }

    private func parameterRow(_ parameter: UnifiedCommandParameter) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Text(parameter.name)
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundStyle(TermFlowPalette.textPrimary)
                Text(requirementLabel(parameter.isRequired))
                    .font(.system(size: 8))
                    .foregroundStyle(parameter.isRequired == true
                                     ? TermFlowPalette.statusWarn
                                     : TermFlowPalette.textTertiary)
                Text(kindLabel(parameter.kind))
                    .font(.system(size: 8))
                    .foregroundStyle(TermFlowPalette.textTertiary)
            }
            if let summary = parameter.summary, !summary.isEmpty {
                Text(summary)
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let format = parameter.formatHint, !format.isEmpty {
                Text("格式：\(format)")
                    .font(.system(size: 9))
                    .foregroundStyle(TermFlowPalette.textTertiary)
            }
            if let values = parameter.allowedValues, !values.isEmpty {
                Text("可选值：\(values.joined(separator: " / "))")
                    .font(.system(size: 9))
                    .foregroundStyle(TermFlowPalette.textTertiary)
            }
        }
    }

    /// 必填性是三态：nil = 来源未表达，**不得**显示成"可选"
    private func requirementLabel(_ required: Bool?) -> String {
        switch required {
        case .some(true): return "必填"
        case .some(false): return "可选"
        case .none: return "必填性未声明"
        }
    }

    private func kindLabel(_ kind: CommandParameterKind) -> String {
        switch kind {
        case .text: return "文本"
        case .ipAddress: return "IP 地址"
        case .host: return "主机名"
        case .serviceName: return "服务名"
        case .path: return "路径"
        case .port: return "端口"
        case .interface: return "接口名"
        case .optionValue: return "选项值"
        case .enumValue: return "枚举值"
        }
    }

    // MARK: 来源追溯

    private var provenanceBlock: some View {
        VStack(spacing: 6) {
            infoRow("来源", CommandSourceKind.vendorKnowledge.label)
            infoRow("命令 ID", command.id)
            if let original = command.sourceReferences.first?.originalCommand,
               original != command.command {
                infoRow("原始路径", original)
            }
            infoRow("执行策略", executionText)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(TermFlowPalette.panelSubBackground)
        )
    }

    /// 执行策略：知识库命令**只插入、不自动执行**（任务书 §七）
    private var executionText: String {
        if command.permitsAutomaticExecution {
            return "可自动执行"   // 当前无任何来源可达此分支（AutoExecutionGrant 无实例）
        }
        return command.requiresUserConfirmation
            ? "插入终端；执行前必须用户确认"
            : "插入终端（不自动执行）"
    }

    // MARK: 行

    private func infoRow(_ title: String, _ value: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(title)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(TermFlowPalette.textTertiary)
                .frame(width: 60, alignment: .leading)
            Text(value)
                .font(.system(size: 10))
                .foregroundStyle(TermFlowPalette.textSecondary)
                .textSelection(.enabled)
            Spacer(minLength: 0)
        }
    }
}
