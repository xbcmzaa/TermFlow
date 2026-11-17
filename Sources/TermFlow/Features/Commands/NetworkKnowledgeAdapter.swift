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
//   - 厂商文件缺失或解析失败 → 该厂商返回空数组，**不回退到其它厂商**（防串库）；
//   - `tags` 仅承载「CLI 模式 + 参数」检索投影（B2 新增，见 `searchTags(from:)`），
//     不参与展示、不参与分类判定、不参与去重。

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
        append(commands, path: [], isVisible: { $0.isVisible(in: context.currentCLIMode) },
               into: &result)
        return result
    }

    /// 目录条目（B4）：跳过厂商门与模式门。
    ///
    /// 为什么可以跳过厂商门：**本 Adapter 持有的树本身就是本厂商的** ——
    /// 厂商隔离由**数据来源**保证（`NetworkCommandRepository.loadCommands(for:)` 只读本厂商那一份 JSON），
    /// 与 `entries(context:)` 里那道门互为冗余，而不是绕过隔离。
    /// 命令中心展示四家厂商的命令时，每家各建一个本 Adapter，条目天然按来源分开。
    ///
    /// 模式门（`allowedModes`）在目录里**不隐藏条目**，而是**如实展示在详情里**
    /// （`CommandKnowledgeDetailView` 的「模式要求」区块）—— 目录回答「有哪些命令」，
    /// 「当前能不能用」交给 `entries(context:)`。
    func catalogEntries() -> [UnifiedCommand] {
        var result: [UnifiedCommand] = []
        append(commands, path: [], isVisible: { _ in true }, into: &result)
        return result
    }

    // MARK: 树遍历

    private func append(_ nodes: [NetworkCommandNode],
                        path: [String],
                        isVisible: (NetworkCommandNode) -> Bool,
                        into result: inout [UnifiedCommand]) {
        for node in nodes {
            // 防串库：条目自校验（与 `NetworkCommandRepository` 的校验同源，不替代它）
            guard node.vendor == vendor else { continue }
            let fullPath = (path + [node.name]).joined(separator: " ")
            if isVisible(node) {
                result.append(makeCommand(from: node, fullPath: fullPath))
            }
            // 子节点独立判断可见性：父命令不可见不代表子命令都不可见
            // （例如父节点 allowedModes 受限而子节点模式无关）。
            if !node.children.isEmpty {
                append(node.children, path: path + [node.name], isVisible: isVisible, into: &result)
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
            tags: searchTags(from: node),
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

    // MARK: 搜索标签（B2）

    /// 把「CLI 模式」与「参数名称 / 说明」投影成**可搜索文本**（`tags` 是面板搜索唯一能看到的通道）。
    ///
    /// 背景：网络命令的检索维度里有两维是面板看不到的 —— CLI 模式（用户会按「系统视图」
    /// 「接口配置模式」找命令）与参数（用户会按 `interface` / 「接口地址」找命令）。
    /// 面板搜索读 `QuickCommandItem.searchableText = name + detail + content + category + tags`，
    /// 读不到 `networkAttributes` 与 `parameters`。类型化存储仍是那两处
    /// （**不复制、不替换**），这里只补检索投影。
    ///
    /// 三条约束：
    /// 1. 一律带「模式：」/「切换到：」前缀 —— 与 `QuickCommandCategory.map(category:tags:)`
    ///    的标签键（`docker` / `cpu` / `日志` / `用户` / `权限` / `包管理`）**绝不相等**，
    ///    因此不参与、也不可能改变分类判定；
    /// 2. 不参与展示（面板不渲染 `tags`）、不参与去重（去重键 = 归一命令 + 厂商分量）；
    /// 3. 只表达「允许出现在哪些模式」；模式切换目标单独标注，
    ///    **不得**让「切换后的模式」被误读成「当前模式」。
    private func searchTags(from node: NetworkCommandNode) -> [String] {
        // 厂商：面板条的 `vendorLabel` 不参与搜索（`searchableText` 不含它），
        // 而任务书 §六-4 要求「搜索覆盖厂商」——同样只补检索投影，`vendorScope` 仍是唯一事实源。
        var tags: [String] = ["厂商：" + node.vendor.label]
        if node.allowedModes.isEmpty {
            // 空集合 = 模式无关（与 `NetworkCommandNode.isVisible(in:)` 的既有语义一致）
            tags.append("模式无关")
        } else {
            for mode in node.allowedModes where mode != .unknown {
                tags.append("模式：" + mode.label)
            }
        }
        if let target = node.modeTransition?.targetMode {
            tags.append("切换到：" + target.label)
        }
        // 参数名称与说明：面板搜索要求覆盖「参数名称和说明」（任务书 §六-4）。
        // 统一层的类型化存储仍是 `parameters`（`UnifiedCommandParameter`），此处只补检索投影。
        for parameter in node.parameters {
            let summary = parameter.summary.trimmingCharacters(in: .whitespacesAndNewlines)
            tags.append(summary.isEmpty ? "参数：" + parameter.name
                                        : "参数：" + parameter.name + " " + summary)
        }
        return tags
    }
}
