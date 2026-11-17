import Foundation

// MARK: - 系统预置命令 Adapter（Phase A）
//
// 架构依据：`docs/COMMAND_CENTER_ARCHITECTURE.md` §4.2.2。
//
// 数据来源：`PresetCommandLibrary.all` + 启停状态（`CommandPresetStateStore.isEnabled(_:)`）。
// 启停状态以 **停用集合**（值快照）传入 —— 预置默认启用（无记录 = enabled），
// 因此「停用集合」与 `isEnabled` 语义等价且无需 Adapter 触碰 @MainActor 的 Store。
//
// 红线：
//   - 不修改 `PresetCommand` 结构、不迁移 `command_preset_state` 表；
//   - **不重写** `PresetCommand.matches(_:)` 的五道门（协议 / 环境 / 厂商 / Shell / systemd）；
//   - **不重写** `allowsDirectExecution(context:)` 的模式门（本阶段不接执行路径）；
//   - `preset:<业务ID>` 的 ID 一字不改。

/// 系统预置命令来源适配器
struct PresetCommandAdapter: CommandSourceAdapter {

    let kind: CommandSourceKind = .systemPreset

    /// 预置命令快照（`PresetCommandLibrary.all`）
    let presets: [PresetCommand]
    /// 被用户停用的预置 ID（裸业务 ID，不带 `preset:` 前缀）
    let disabledPresetIDs: Set<String>

    init(presets: [PresetCommand] = PresetCommandLibrary.all,
         disabledPresetIDs: Set<String> = []) {
        self.presets = presets
        self.disabledPresetIDs = disabledPresetIDs
    }

    /// 读取条目。
    ///
    /// 上下文过滤与 `PresetCommandLibrary.visible(in:isEnabled:)` **同一条表达式**
    /// （`isEnabled($0.id) && $0.matches(context)`）：
    /// 这里不调用该函数，是因为它固定作用于 `PresetCommandLibrary.all`，
    /// 会忽略本 Adapter 注入的快照（不可注入就无法单测）。
    /// **规则本身仍委托 `PresetCommand.matches(_:)`，未复制任何一道门。**
    func entries(context: CommandCenterContext) -> [UnifiedCommand] {
        presets
            .filter { !disabledPresetIDs.contains($0.id) && $0.matches(context) }
            .map { makeCommand(from: $0) }
    }

    /// 目录条目（B4）：跳过 `matches(context:)` 五道门与停用过滤，字段映射与 `entries(context:)` 完全一致。
    ///
    /// 为什么**包含已停用的预置**：命令中心要承担「管理」职责，用户必须能看见被自己停用的命令
    /// 并重新启用 —— 旧管理页正是这么做的（置灰展示 + 开关）。
    /// **停用状态由 UI 层用 `CommandPresetStateStore` 标注**（本 Adapter 不携带该状态，
    /// 与既有「预置内容在代码、启停在表」的分离原则一致）。
    func catalogEntries() -> [UnifiedCommand] {
        presets.map { makeCommand(from: $0) }
    }

    // MARK: 字段映射

    private func makeCommand(from preset: PresetCommand) -> UnifiedCommand {
        // 均非 optional，直接直读（不做兜底推断）
        let safety = CommandSafety(risk: preset.risk,
                                   outputSensitivity: preset.outputSensitivity)
        // 执行策略**由 risk 派生**，Adapter 不自由赋值（ADR-008）
        let execution = CommandExecutionPolicy.derived(from: preset.risk)

        let vendorScope = VendorScope.strict(preset.vendors)
        let platformScope = PlatformScope.normalized(protocols: preset.protocols,
                                                     environments: preset.environments)
        let category = UnifiedCategoryMapper.map(category: preset.category,
                                                tags: preset.tags,
                                                source: .systemPreset)
        let parameters = preset.parameters.map { UnifiedCommandParameter.from($0) }
        let presetAttributes = PresetAttributes(requiredCLIMode: preset.requiredCLIMode,
                                               requiresSystemd: preset.requiresSystemd,
                                               isInteractive: preset.isInteractive,
                                               isShellSpecific: preset.isShellSpecific)

        let reference = CommandSourceReference(
            source: .systemPreset,
            originalID: preset.id,
            originalCommand: preset.commandTemplate,
            rawCategory: preset.category,
            parameters: parameters,
            safety: safety,
            // 预置命令的 `risk` 非可选（代码内置，恒为显式值）
            declaredRisk: preset.risk,
            execution: execution,
            verified: preset.verified,
            versionConstraint: nil,
            vendorScope: vendorScope,
            presetAttributes: presetAttributes,
            shellAttributes: nil,
            networkAttributes: nil
        )

        return UnifiedCommand(
            id: CommandID.preset(preset.id),
            source: .systemPreset,
            sourceReferences: [reference],
            kind: UnifiedCommandKind.projected(from: preset.risk,
                                               isInteractive: preset.isInteractive),
            title: preset.name,
            command: preset.commandTemplate,
            summary: preset.description.isEmpty ? nil : preset.description,
            category: category,
            tags: preset.tags,
            platformScope: platformScope,
            vendorScope: vendorScope,
            parameters: parameters,
            safety: safety,
            availability: .insertAllowed,
            execution: execution,
            verification: preset.verified ? .verified : .unverified,
            provenance: .unspecified,
            requiresRemoteValidation: false,
            presetAttributes: presetAttributes,
            shellAttributes: nil,
            networkAttributes: nil
        )
    }
}
