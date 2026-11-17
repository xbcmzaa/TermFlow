import SwiftUI

// MARK: - 命令知识详情（Phase B / B2 引入，B3-D 统一）
//
// 版式与 `PresetDetailView` 对齐（同一套 12pt 内边距 / 9 圆角 / infoRow）。
//
// 数据来源**只有一个**：`UnifiedCommand`（统一层已把各来源字段映射好）。
// 本视图不读 JSON、不读 Repository、不读 SQLite，不推断任何缺失值：
//   - 网络：`allowedModes` 为空 → 明确写「模式无关（任何模式可见）」；
//     参数 `defaultValue` 全为空 → 明确写「知识库未声明默认值（不推断）」（B2 审计 G-7）；
//     `softwareRange` 为空 → 该行不显示（不编造版本范围）；
//   - Shell（B3-D）：知识库**没有**「使用示例」字段 → 不显示示例，也不拿命令名拼一个假的；
//   - 来源段列 `sourceReferences` **全量**：被去重折叠的其他来源仍可追溯（任务书 §六）。
//
// B3-D 更名说明：原名 `NetworkCommandDetailView`，逻辑未变 —— 只是把「网络专属段」
// 收敛为「有 `networkAttributes` 才出现」，从而四类来源共用同一版式（ADR-024），
// 避免 Shell / 预置 / 自定义各写一套重复布局。

// MARK: - 弹窗外壳（与 PresetDetailSheet 同构）

struct CommandKnowledgeDetailSheet: View {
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
            CommandKnowledgeDetailView(command: command, vendor: vendor)
                .padding(.horizontal, 12)
                .padding(.bottom, 14)
        }
        .background(TermFlowPalette.windowBackground)
    }
}

// MARK: - 详情内容

struct CommandKnowledgeDetailView: View {
    let command: UnifiedCommand
    var vendor: DeviceVendor? = nil

    private var network: NetworkAttributes? { command.networkAttributes }
    private var shell: ShellAttributes? { command.shellAttributes }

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
            shellBlock
            sourceTraceBlock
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
            // B3-D：网络专属段（有 `networkAttributes` 才出现，Shell / 预置不显示「模式要求」）
            if network != nil {
                infoRow("模式要求", modeRequirementText)
                if let transition = modeTransitionText {
                    infoRow("模式切换", transition)
                }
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
            Text(emptyParameterText)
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

    /// 参数为空的如实说明（Shell 的开关型选项不算参数，因此不能笼统写「无需参数」）
    private var emptyParameterText: String {
        if let shell, !shell.options.isEmpty {
            return "该命令没有带值参数；开关型选项见下方「选项」"
        }
        return "该命令的可靠用法无需参数（知识库未声明参数）"
    }

    // MARK: 选项 / 别名 / 子命令（Shell 知识库专属，B3-D）

    @ViewBuilder
    private var shellBlock: some View {
        if let shell {
            VStack(alignment: .leading, spacing: 6) {
                Text("选项 / 别名（\(shell.options.count) 个选项）")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                if shell.options.isEmpty {
                    // 知识库没写就明说，不拿「常见参数」凑数
                    infoRow("选项", "知识库未声明（不推断）")
                } else {
                    ForEach(shell.options.prefix(12), id: \.name) { option in
                        HStack(alignment: .top, spacing: 6) {
                            Text(option.name)
                                .font(.system(size: 10, weight: .medium, design: .monospaced))
                                .foregroundStyle(TermFlowPalette.textPrimary)
                            Text(option.requiresValue ? "需带值" : "开关")
                                .font(.system(size: 8))
                                .foregroundStyle(TermFlowPalette.textTertiary)
                            Text(option.summary)
                                .font(.system(size: 10))
                                .foregroundStyle(TermFlowPalette.textSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 0)
                        }
                    }
                    if shell.options.count > 12 {
                        Text("另有 \(shell.options.count - 12) 个选项未展开")
                            .font(.system(size: 9))
                            .foregroundStyle(TermFlowPalette.textTertiary)
                    }
                }
                if !shell.aliases.isEmpty {
                    infoRow("别名", shell.aliases.joined(separator: "、"))
                }
                if !shell.subcommands.isEmpty {
                    infoRow("子命令", shell.subcommands.map(\.name).joined(separator: "、"))
                }
                infoRow("远端验证", command.requiresRemoteValidation
                        ? "需要（在真实主机确认命令存在后才提示）"
                        : "不需要")
                // 知识库**没有**使用示例字段 —— 明确不提供，而不是编造
                Text("使用示例：知识库未提供该字段（不编造）")
                    .font(.system(size: 9))
                    .foregroundStyle(TermFlowPalette.textTertiary)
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

    private func parameterRow(_ parameter: UnifiedCommandParameter) -> some View {        VStack(alignment: .leading, spacing: 2) {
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

    // MARK: 来源追溯（B3-D：列全量 `sourceReferences`）

    /// 多来源时逐条列出（主导来源在首位）。
    ///
    /// 为什么要有这一段：去重把 N 个来源折叠成一条展示项时，用户**看不到**其余来源。
    /// 任务书 §六 要求「保留被去重来源的反向引用、不允许因去重而丢失其他厂商的命令信息」。
    /// 单来源（常态）不显示本段，避免噪声。
    @ViewBuilder
    private var sourceTraceBlock: some View {
        if command.sourceReferences.count > 1 {
            VStack(alignment: .leading, spacing: 6) {
                Text("来源追溯（\(command.sourceReferences.count) 个来源，去重只影响展示）")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                ForEach(Array(command.sourceReferences.enumerated()), id: \.offset) { index, reference in
                    HStack(alignment: .top, spacing: 6) {
                        Text("\(index + 1).")
                            .font(.system(size: 9, design: .monospaced))
                            .foregroundStyle(TermFlowPalette.textTertiary)
                        Text(reference.source.label)
                            .font(.system(size: 9, weight: .medium))
                            .foregroundStyle(index == 0 ? TermFlowPalette.accent : TermFlowPalette.textSecondary)
                        Text(reference.originalCommand)
                            .font(.system(size: 9.5, design: .monospaced))
                            .foregroundStyle(TermFlowPalette.textSecondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        if reference.verified {
                            Text("已核实")
                                .font(.system(size: 8))
                                .foregroundStyle(TermFlowPalette.statusOK)
                        }
                        Spacer(minLength: 0)
                    }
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

    // MARK: 来源追溯

    private var provenanceBlock: some View {
        VStack(spacing: 6) {
            infoRow("来源", command.source.label)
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
