import Foundation

// MARK: - 用户自定义命令 Adapter（Phase A）
//
// 架构依据：`docs/COMMAND_CENTER_ARCHITECTURE.md` §4.2.1。
//
// 数据来源：`SnippetStore.snippets`（SQLite `snippet` 表）。
// **只读快照**：由调用方在主线程取 `[Snippet]` 后传入，Adapter 自身不触碰 Store / 数据库，
// 因此是纯值类型，可用于后台索引构建。
//
// 红线（一行都不做）：
//   - 不修改 `Snippet` / `SnippetStore` / `snippet` 表；
//   - 不重写 `Snippet.isVisible(in:)` 的协议 / 环境 / 厂商三道门；
//   - 不改变 `snippet:<UUID>` 的 ID 形态（收藏与最近使用依赖它）。

/// 用户自定义命令来源适配器
struct UserSnippetAdapter: CommandSourceAdapter {

    let kind: CommandSourceKind = .userSnippet

    /// 自定义命令快照（是否 `showInQuickBar` 由调用方过滤，与既有面板一致）
    let snippets: [Snippet]

    init(snippets: [Snippet]) {
        self.snippets = snippets
    }

    /// 读取条目。
    ///
    /// 上下文过滤**完全委托** `Snippet.isVisible(in:)`：
    /// 旧命令仅 SSH；新命令按协议 / 环境 / 厂商过滤，且 `appliesToVendors` 为空 = **不限厂商**。
    /// 统一层**不得**收紧该行为（Q-4 结论 / ADR-016）。
    func entries(context: CommandCenterContext) -> [UnifiedCommand] {
        snippets
            .filter { $0.isVisible(in: context) }
            .map { makeCommand(from: $0) }
    }

    /// 目录条目（B4）：跳过 `isVisible(in:)` 会话过滤，字段映射与 `entries(context:)` 完全一致。
    ///
    /// 「这条自定义命令能不能用于当前会话」仍由 `entries(context:)` 判定 ——
    /// 目录里能看见 ≠ 能在当前会话里用。
    func catalogEntries() -> [UnifiedCommand] {
        snippets.map { makeCommand(from: $0) }
    }

    // MARK: 字段映射

    private func makeCommand(from snippet: Snippet) -> UnifiedCommand {
        // 两个可选字段**显式兜底**（未标注 ≠ 高风险；未标注 ≠ 敏感输出）
        // B3-F：非法标注不得被兜底成 `.readOnly`（那等于把「读不懂的声明」当成「已确认安全」）。
        // `riskForExecution` 对非法值给 `.high`（从严），未标注仍给 `.readOnly`（既有行为）。
        let risk = snippet.riskForExecution ?? .readOnly
        let outputSensitivity = snippet.outputSensitivity ?? .normal
        let safety = CommandSafety(risk: risk, outputSensitivity: outputSensitivity)
        let execution = CommandExecutionPolicy.derived(from: risk)

        // Snippet 厂商语义：空 = 用户**未限定**厂商 = 不限厂商（既有 `isVisible` 语义）
        let vendorScope = VendorScope.userDeclared(snippet.appliesToVendors)
        let platformScope = PlatformScope.normalized(protocols: snippet.appliesToProtocols,
                                                     environments: snippet.appliesToEnvironments)
        let category = UnifiedCategoryMapper.map(category: snippet.category,
                                                tags: [],
                                                source: .userSnippet)

        let reference = CommandSourceReference(
            source: .userSnippet,
            originalID: snippet.id.uuidString,
            originalCommand: snippet.content,
            rawCategory: snippet.category,
            parameters: [],
            safety: safety,
            // 未标注 ≠ 显式只读：`safety.risk` 是兜底值，这里保留用户是否真的标注过
            declaredRisk: snippet.risk,
            execution: execution,
            // Snippet 无 verified 字段 → false（不推断为「已验证」）
            verified: false,
            versionConstraint: nil,
            vendorScope: vendorScope,
            presetAttributes: nil,
            shellAttributes: nil,
            networkAttributes: nil
        )

        return UnifiedCommand(
            id: CommandID.snippet(snippet.id),
            source: .userSnippet,
            sourceReferences: [reference],
            kind: UnifiedCommandKind.projected(from: risk, isInteractive: false),
            title: snippet.name,
            command: snippet.content,
            summary: snippet.note.isEmpty ? nil : snippet.note,
            category: category,
            // Snippet 侧暂无标签概念（架构 §3.1：暂为空数组）
            tags: [],
            platformScope: platformScope,
            vendorScope: vendorScope,
            parameters: [],
            safety: safety,
            availability: .insertAllowed,
            execution: execution,
            verification: .unverified,
            provenance: .unspecified,
            requiresRemoteValidation: false,
            presetAttributes: nil,
            shellAttributes: nil,
            networkAttributes: nil
        )
    }
}
