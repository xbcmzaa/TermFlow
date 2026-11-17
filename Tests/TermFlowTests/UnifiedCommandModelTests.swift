import Foundation
import Testing
@testable import TermFlow

// MARK: - Phase A 统一模型 / 分类映射 / 类型级判定
//
// 覆盖迁移计划 Phase A「测试要求」：
//   - 统一模型字段语义与三个类型级判定
//   - 分类映射（5 套来源分类 → 统一 14 类，含 G8 补齐）
//   - 命令 ID 规则（现有两个前缀一字不改）

@Suite("统一命令模型与分类映射")
struct UnifiedCommandModelTests {

    // MARK: 分类映射

    @Test("UnifiedCommandCategory 与 QuickCommandCategory 结构同构（14 类 rawValue 逐一相同）")
    func categoryRawValuesParity() {
        #expect(UnifiedCommandCategory.allCases.count == QuickCommandCategory.allCases.count)
        for category in QuickCommandCategory.allCases {
            #expect(UnifiedCommandCategory(rawValue: category.rawValue) != nil,
                    "统一分类缺少与 QuickCommandCategory.\(category) 对应的 case")
        }
        for category in QuickCommandCategory.allCases {
            #expect(UnifiedCategoryMapper.map(quick: category).rawValue == category.rawValue)
        }
    }

    @Test("Snippet 四个白名单分类不再全部落到 custom（G8）")
    func snippetCategoriesMapped() {
        let expected: [(String, UnifiedCommandCategory)] = [
            ("运维", .systemInfo),
            ("部署", .packages),
            ("监控", .cpuMemory),
            ("网络", .network),
        ]
        for (raw, unified) in expected {
            let mapped = UnifiedCategoryMapper.map(category: raw, tags: [], source: .userSnippet)
            #expect(mapped == unified, "Snippet 分类「\(raw)」应映射到 \(unified)，实际 \(mapped)")
            #expect(mapped != .custom)
        }
        // 白名单 4 类全覆盖（不回退）
        for raw in Snippet.categories {
            #expect(UnifiedCategoryMapper.map(category: raw, tags: [], source: .userSnippet) != .custom)
        }
    }

    @Test("预置 8 类分类全部可映射（无一条落到兜底）")
    func presetCategoriesMapped() {
        let categories = ["基础信息", "接口与网络", "文件与磁盘", "服务与日志",
                          "系统状态", "网络诊断", "设备信息", "进程与资源"]
        let expected: [String: UnifiedCommandCategory] = [
            "基础信息": .systemInfo,
            "接口与网络": .network,
            "文件与磁盘": .diskFiles,
            "服务与日志": .services,
            "系统状态": .systemInfo,
            "网络诊断": .network,
            "设备信息": .systemInfo,
            "进程与资源": .processes,
        ]
        for raw in categories {
            let mapped = UnifiedCategoryMapper.map(category: raw, tags: [], source: .systemPreset)
            #expect(mapped == expected[raw], "预置分类「\(raw)」映射错误：\(mapped)")
        }
    }

    @Test("Shell 5 类分类全部可映射")
    func shellCategoriesMapped() {
        let expected: [String: UnifiedCommandCategory] = [
            "basic": .systemInfo,
            "system": .systemInfo,
            "network": .network,
            "service": .services,
            "devops": .docker,
        ]
        for raw in CommandCategory.allCases.map(\.rawValue) {
            let mapped = UnifiedCategoryMapper.map(category: raw, tags: [], source: .shellKnowledge)
            #expect(mapped == expected[raw], "Shell 分类「\(raw)」映射错误：\(mapped)")
        }
    }

    @Test("网络知识库恒 network 分类")
    func networkCategoryMapped() {
        #expect(UnifiedCategoryMapper.map(category: "network", tags: [], source: .vendorKnowledge) == .network)
    }

    @Test("未知分类按来源兜底（不猜测）")
    func unknownCategoryFallback() {
        #expect(UnifiedCategoryMapper.map(category: "不存在的分类", tags: [], source: .userSnippet) == .custom)
        #expect(UnifiedCategoryMapper.map(category: "不存在的分类", tags: [], source: .systemPreset) == .systemInfo)
        #expect(UnifiedCategoryMapper.map(category: "不存在的分类", tags: [], source: .vendorKnowledge) == .network)
        #expect(UnifiedCategoryMapper.map(category: "不存在的分类", tags: [], source: .shellKnowledge) == .custom)
    }

    @Test("标签优先规则沿用既有映射表（不重写第二套）")
    func tagPriorityDelegated() {
        // 既有 QuickCommandCategory.map 中 docker 标签优先于分类字符串
        let viaTags = UnifiedCategoryMapper.map(category: "基础信息", tags: ["docker"], source: .systemPreset)
        #expect(viaTags == .docker)
        let viaExisting = QuickCommandCategory.map(category: "基础信息", tags: ["docker"])
        #expect(viaExisting == .docker)
    }

    @Test("分类展示名委托既有文案（不复制第二份 14 条）")
    func categoryLabelsDelegated() {
        for category in QuickCommandCategory.allCases {
            let unified = UnifiedCategoryMapper.map(quick: category)
            #expect(unified.label == category.label, "分类 \(category) 展示名与既有面板不一致")
        }
    }

    // MARK: 命令 ID 规则

    @Test("四类来源 ID 前缀与既有约定一致")
    func commandIDPrefixes() {
        #expect(CommandID.snippetPrefix == "snippet:")
        #expect(CommandID.presetPrefix == "preset:")
        #expect(CommandID.shellKnowledgePrefix == "knowledge:shell:")

        let uuid = UUID(uuidString: "3F2504E0-4F89-11D3-9A0C-0305E82C3301")!
        #expect(CommandID.snippet(uuid) == "snippet:3F2504E0-4F89-11D3-9A0C-0305E82C3301")
        #expect(CommandID.preset("linux.posix.uptime") == "preset:linux.posix.uptime")
        #expect(CommandID.shellKnowledge("free") == "knowledge:shell:free")
        #expect(CommandID.vendorKnowledge(vendor: .cisco, path: "show version")
                == "knowledge:vendor:cisco:show version")
    }

    @Test("命令 ID 可反查来源与本地 ID")
    func commandIDRoundTrip() {
        let snippetID = CommandID.snippet(UUID())
        #expect(CommandID.sourceKind(of: snippetID) == .userSnippet)
        #expect(CommandID.localID(of: snippetID).count == 36)

        let presetID = CommandID.preset("linux.posix.uptime")
        #expect(CommandID.sourceKind(of: presetID) == .systemPreset)
        #expect(CommandID.localID(of: presetID) == "linux.posix.uptime")

        let shellID = CommandID.shellKnowledge("free")
        #expect(CommandID.sourceKind(of: shellID) == .shellKnowledge)
        #expect(CommandID.localID(of: shellID) == "free")

        let vendorID = CommandID.vendorKnowledge(vendor: .huawei, path: "display version")
        #expect(CommandID.sourceKind(of: vendorID) == .vendorKnowledge)
        #expect(CommandID.localID(of: vendorID) == "display version")

        #expect(CommandID.sourceKind(of: "unknown:thing") == nil)
    }

    @Test("来源优先级：自定义 > 预置 > 厂商知识库 > Shell 知识库")
    func sourcePriority() {
        #expect(CommandSourceKind.userSnippet.dedupPriority < CommandSourceKind.systemPreset.dedupPriority)
        #expect(CommandSourceKind.systemPreset.dedupPriority < CommandSourceKind.vendorKnowledge.dedupPriority)
        #expect(CommandSourceKind.vendorKnowledge.dedupPriority < CommandSourceKind.shellKnowledge.dedupPriority)
    }

    // MARK: 类型级判定

    @Test("三个判定正交：可插入 ≠ 可自动执行")
    func judgmentsAreOrthogonal() {
        let command = Self.makeCommand(risk: .readOnly, execution: .neverAutoExecute)
        #expect(command.permitsInsertion)
        #expect(!command.requiresUserConfirmation)
        #expect(!command.permitsAutomaticExecution)
    }

    @Test("高风险命令即使 execution 为 neverAutoExecute 也必须确认（风险确认义务独立）")
    func highRiskAlwaysRequiresConfirmation() {
        let command = Self.makeCommand(risk: .high, execution: .neverAutoExecute)
        #expect(command.requiresUserConfirmation)
        // 「不是自动执行」不等于「不需要风险确认」
        #expect(!command.permitsAutomaticExecution)
    }

    @Test("displayOnly 不构成插入许可")
    func displayOnlyBlocksInsertion() {
        let command = Self.makeCommand(risk: .readOnly,
                                       execution: .neverAutoExecute,
                                       availability: .displayOnly)
        #expect(!command.permitsInsertion)
        #expect(!command.permitsAutomaticExecution)
    }

    @Test("execution 由 risk 派生：仅高风险为 requireConfirmation")
    func executionDerivedFromRisk() {
        #expect(CommandExecutionPolicy.derived(from: .readOnly) == .neverAutoExecute)
        #expect(CommandExecutionPolicy.derived(from: .low) == .neverAutoExecute)
        #expect(CommandExecutionPolicy.derived(from: .medium) == .neverAutoExecute)
        #expect(CommandExecutionPolicy.derived(from: .high) == .requireConfirmation)

        // 派生值永不携带凭证
        for risk in CommandRisk.allCases {
            #expect(!CommandExecutionPolicy.derived(from: risk).permitsAutomaticExecution)
        }
    }

    @Test("requiresConfirmation 的语义来源仍是 CommandRisk（不产生第二套规则）")
    func confirmationSemantics() {
        for risk in CommandRisk.allCases {
            let safety = CommandSafety(risk: risk, outputSensitivity: .normal)
            #expect(safety.requiresConfirmation == risk.requiresConfirmation)
        }
    }

    // MARK: 厂商语义

    @Test("厂商空集合语义按来源区分（unrestricted ≠ matchesNothing）")
    func vendorEmptySetSemantics() {
        let snippet = VendorScope.userDeclared([])
        guard case let .declared(vendors, semantics) = snippet.declaration else {
            Issue.record("Snippet 应为 .declared")
            return
        }
        #expect(vendors.isEmpty)
        #expect(semantics == .unrestricted)
        #expect(snippet.isGeneric, "用户未限定厂商 → isGeneric 为 true（结果重合、语义不同）")

        let preset = VendorScope.strict([])
        guard case let .declared(presetVendors, presetSemantics) = preset.declaration else {
            Issue.record("预置应为 .declared")
            return
        }
        #expect(presetVendors.isEmpty)
        #expect(presetSemantics == .matchesNothing)
        #expect(!preset.isGeneric)
    }

    @Test("isGeneric 不由声明里的 .unknown 推导")
    func isGenericNotDerivedFromUnknownVendor() {
        let scope = VendorScope.userDeclared([.unknown])
        #expect(!scope.isGeneric, "含 .unknown 不等于通用命令")
        #expect(scope.declaresUnknownVendor)

        let preset = VendorScope.strict([.unknown])
        #expect(!preset.isGeneric)
        #expect(preset.declaresUnknownVendor)
    }

    @Test("Shell 来源的厂商声明为 notDeclared")
    func shellVendorScope() {
        let scope = VendorScope.notApplicable
        #expect(scope.declaration == .notDeclared)
        #expect(scope.declaredVendors.isEmpty)
        #expect(!scope.declaresUnknownVendor)
    }

    @Test("平台范围：两维皆空归一为 nil")
    func platformScopeNormalization() {
        #expect(PlatformScope.normalized(protocols: [], environments: []) == nil)
        let scope = PlatformScope.normalized(protocols: [.ssh], environments: [])
        #expect(scope?.protocols == [.ssh])
        #expect(scope?.environments == nil)
    }

    // MARK: 参数三态

    @Test("参数必填三态：true / false / nil 均被保留，不推断")
    func parameterRequiredTriState() {
        let required = UnifiedCommandParameter(name: "p", displayName: "p", kind: .text, isRequired: true)
        let optional = UnifiedCommandParameter(name: "p", displayName: "p", kind: .text, isRequired: false)
        let unspecified = UnifiedCommandParameter(name: "p", displayName: "p", kind: .text, isRequired: nil)
        #expect(required.isRequired == true)
        #expect(optional.isRequired == false)
        #expect(unspecified.isRequired == nil)
    }

    @Test("预置参数映射：占位符与类型原样保留")
    func presetParameterMapping() {
        let parameter = CommandParameter(name: "目标 IP", placeholder: "{IP}", type: .ip,
                                        description: "要探测的地址", defaultValue: nil,
                                        isRequired: true)
        let unified = UnifiedCommandParameter.from(parameter)
        #expect(unified.placeholder == "{IP}")
        #expect(unified.displayName == "目标 IP")
        #expect(unified.kind == .ipAddress)
        #expect(unified.isRequired == true)
        #expect(unified.summary == "要探测的地址")
    }

    @Test("网络参数映射：format 优先归类，formatHint 原样保留")
    func networkParameterMapping() {
        let parameter = NetworkCommandParameter(name: "interface", type: "interface",
                                                summary: "接口名称", required: true,
                                                enumValues: nil,
                                                format: "interface-name",
                                                remoteEnumeration: "reserved")
        let unified = UnifiedCommandParameter.from(parameter)
        #expect(unified.kind == .interface)
        #expect(unified.isRequired == true)
        #expect(unified.formatHint == "interface-name")
        #expect(unified.remoteEnumeration == "reserved")
        #expect(unified.remoteEnumerationPolicy == .reserved)
        #expect(unified.placeholder == nil)
    }

    @Test("网络参数：未知 format/type 退回 text（不猜测）")
    func networkParameterUnknownType() {
        let parameter = NetworkCommandParameter(name: "x", type: "some-free-text",
                                                summary: "", required: false)
        let unified = UnifiedCommandParameter.from(parameter)
        #expect(unified.kind == .text)
        #expect(unified.isRequired == false)
        #expect(unified.summary == nil)
    }

    @Test("Shell 选项映射：isRequired 恒为 nil（来源不表达必填性）")
    func shellOptionMapping() {
        let option = OptionSpec(name: "-A", summary: "显示命中后 N 行", requiresValue: true, valueType: nil)
        let unified = UnifiedCommandParameter.from(option)
        #expect(unified.kind == .optionValue)
        #expect(unified.isRequired == nil, "不得用 requiresValue 反推必填性")
        #expect(unified.name == "-A")
    }

    // MARK: 辅助

    static func makeCommand(risk: CommandRisk,
                            execution: CommandExecutionPolicy,
                            availability: CommandAvailabilityPolicy = .insertAllowed) -> UnifiedCommand {
        let safety = CommandSafety(risk: risk, outputSensitivity: .normal)
        let reference = CommandSourceReference(
            source: .shellKnowledge,
            originalID: "probe",
            originalCommand: "probe",
            rawCategory: "basic",
            parameters: [],
            safety: safety,
            declaredRisk: risk,
            execution: execution,
            verified: false,
            versionConstraint: nil,
            vendorScope: .notApplicable,
            presetAttributes: nil,
            shellAttributes: nil,
            networkAttributes: nil
        )
        return UnifiedCommand(id: CommandID.shellKnowledge("probe"),
                              source: .shellKnowledge,
                              sourceReferences: [reference],
                              kind: .readOnlyQuery,
                              title: "probe",
                              command: "probe",
                              category: .systemInfo,
                              safety: safety,
                              availability: availability,
                              execution: execution)
    }
}
