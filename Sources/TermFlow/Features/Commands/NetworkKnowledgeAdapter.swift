import Foundation

// MARK: - 网络设备知识库 Adapter（Phase A）
//
// 架构依据：`docs/COMMAND_CENTER_ARCHITECTURE.md` §4.2.4。
//
// 数据来源：`NetworkCommandRepository.loadCommands(for:)` —— **四厂商各自独立 JSON**。
// **只读快照**：调用方只加载**当前厂商**那一份，本 Adapter 再按 `context.vendor` 做一次硬门，
// 两道防线共同保证「Huawei 会话物理上拿不到 H3C 条目」。
//
// 红线：
//   - **懒加载**：Shell / VNC / RDP / 运维中心会话永不加载网络 JSON —— 由调用方保证；
//   - **不重写** `NetworkCommandNode.isVisible(in:)` 的模式门；
//   - 不修改 `NetworkCommandRepository` / 任何知识库 JSON / 厂商自校验逻辑；
//   - 厂商文件缺失或解析失败 → 该厂商返回空数组，**不回退到其它厂商**（防串库）。

/// 网络设备知识库来源适配器（单厂商）
struct NetworkKnowledgeAdapter: CommandSourceAdapter {

    let kind: CommandSourceKind = .vendorKnowledge

    /// 本 Adapter 所属厂商
    let vendor: DeviceVendor
    /// 该厂商的知识树根层（**只含本厂商**；调用方负责懒加载）
    let commands: [NetworkCommandNode]

    init(vendor: DeviceVendor, commands: [NetworkCommandNode]) {
        self.vendor = vendor
        self.commands = commands
    }

    /// 读取条目。
    ///
    /// 两道过滤：
    /// 1. **厂商硬门**：上下文厂商不是本 Adapter 的厂商 → 空数组（非本厂商条目根本不进入候选集）；
    /// 2. **模式门**：委托 `NetworkCommandNode.isVisible(in:)`
    ///    （`allowedModes` 空 = 模式无关；`cliMode == .unknown` 时仅模式无关且无模式切换的条目可见）。
    func entries(context: CommandCenterContext) -> [UnifiedCommand] {
        guard context.vendor == vendor else { return [] }

        var result: [UnifiedCommand] = []
        append(commands, path: [], context: context, into: &result)
        return result
    }

    // MARK: 树遍历

    private func append(_ nodes: [NetworkCommandNode],
                        path: [String],
                        context: CommandCenterContext,
                        into result: inout [UnifiedCommand]) {
        for node in nodes {
            // 防串库：条目自校验（与 `NetworkCommandRepository` 的校验同源，不替代它）
            guard node.vendor == vendor else { continue }
            let fullPath = (path + [node.name]).joined(separator: " ")
            if node.isVisible(in: context.currentCLIMode) {
                result.append(makeCommand(from: node, fullPath: fullPath))
            }
            // 子节点独立判断可见性：父命令不可见不代表子命令都不可见
            // （例如父节点 allowedModes 受限而子节点模式无关）。
            if !node.children.isEmpty {
                append(node.children, path: path + [node.name], context: context, into: &result)
            }
        }
    }

    // MARK: 字段映射

    private func makeCommand(from node: NetworkCommandNode, fullPath: String) -> UnifiedCommand {
        let safety = CommandSafety(risk: node.risk,
                                   // 节点无输出敏感度字段 → `.normal`（不推断为敏感）
                                   outputSensitivity: .normal)
        let execution = CommandExecutionPolicy.derived(from: node.risk)

        let vendorScope = VendorScope.singleVendor(node.vendor)
        let category = UnifiedCategoryMapper.map(category: node.category.rawValue,
                                                tags: [],
                                                source: .vendorKnowledge)
        let parameters = node.parameters.map { UnifiedCommandParameter.from($0) }
        let networkAttributes = NetworkAttributes(allowedModes: node.allowedModes,
                                                  modeTransition: node.modeTransition,
                                                  platform: node.platform,
                                                  softwareRange: node.softwareRange)

        let reference = CommandSourceReference(
            source: .vendorKnowledge,
            originalID: fullPath,
            originalCommand: fullPath,
            rawCategory: node.category.rawValue,
            parameters: parameters,
            safety: safety,
            // 节点 `risk` 非可选（知识库显式声明）→ 视为已标注
            declaredRisk: node.risk,
            execution: execution,
            verified: node.verified,
            versionConstraint: node.softwareRange,
            vendorScope: vendorScope,
            presetAttributes: nil,
            shellAttributes: nil,
            networkAttributes: networkAttributes
        )

        return UnifiedCommand(
            id: CommandID.vendorKnowledge(vendor: node.vendor, path: fullPath),
            source: .vendorKnowledge,
            sourceReferences: [reference],
            kind: UnifiedCommandKind.projected(from: node.risk, isInteractive: false),
            // 展示名取**完整命令路径**：叶子名（如 `interface`）单独看不出归属，
            // 且同厂商内可重名；完整路径才是网络 CLI 里唯一的「命令名」。
            title: fullPath,
            command: fullPath,
            summary: node.summary.isEmpty ? nil : node.summary,
            category: category,
            tags: [],
            platformScope: nil,
            vendorScope: vendorScope,
            parameters: parameters,
            safety: safety,
            availability: .insertAllowed,
            execution: execution,
            verification: node.verified ? .verified : .unverified,
            provenance: CommandProvenance(source: node.knowledgeSource.isEmpty ? nil : node.knowledgeSource),
            requiresRemoteValidation: false,
            presetAttributes: nil,
            shellAttributes: nil,
            networkAttributes: networkAttributes
        )
    }
}
