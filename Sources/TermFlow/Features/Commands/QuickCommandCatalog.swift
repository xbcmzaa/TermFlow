import Foundation

// MARK: - 快捷命令面板展示模型 / 适配层（v0.36.0）
//
// 面板 UI 只依赖这里的 QuickCommandItem，不直接依赖 SnippetStore / snippet 表 / 补全知识库。
// 未来统一命令中心接入时，只需在 makeItems 增加新的来源适配，UI 无需重写。
// 本适配层不修改任何既有模型、不迁移任何数据。

/// 命令来源（对应任务书 §9.3 的来源标识预留，不新增无关字段）
enum QuickCommandSource: String, Sendable {
    case system      // 系统内置预置命令（PresetCommand）
    case custom      // 用户自定义命令（Snippet）
    case vendor      // 厂商知识库（预留，当前未接入面板）

    var label: String {
        switch self {
        case .system: return "内置"
        case .custom: return "自定义"
        case .vendor: return "厂商知识库"
        }
    }
}

/// 面板列表项：值类型快照，与任何 Store / 表解耦
struct QuickCommandItem: Identifiable, Hashable, Sendable {
    /// 稳定 ID：preset:<业务ID> / snippet:<UUID>
    let id: String
    let name: String
    /// 简短描述（PresetCommand.description / Snippet.note）
    let detail: String
    /// 命令内容预览（未渲染参数时含 {PARAM} 占位符）
    let content: String
    let category: QuickCommandCategory
    let tags: [String]
    let source: QuickCommandSource
    /// 适用平台 / 环境标签（如 linux.posix、cisco.ios）
    let platformLabel: String?
    let vendorLabel: String?
    let riskLabel: String?
    let isSensitive: Bool
    let requiresParameters: Bool
    /// 内置命令的 verified；自定义命令视为 true（无"待验证"语义）
    let verified: Bool

    var sourceLabel: String { source.label }

    var searchableText: String {
        [name, detail, content, category.label, tags.joined(separator: " ")]
            .joined(separator: " ")
    }

    /// 从 ID 反查 PresetCommand 的稳定业务 ID（nil = 非预置项）
    var presetID: String? {
        guard id.hasPrefix("preset:") else { return nil }
        return String(id.dropFirst("preset:".count))
    }

    /// 从 ID 反查 Snippet UUID 字符串（nil = 非自定义项）
    var snippetID: String? {
        guard id.hasPrefix("snippet:") else { return nil }
        return String(id.dropFirst("snippet:".count))
    }
}

enum QuickCommandCatalog {

    /// 从两个既有数据源组装面板列表。
    /// - snippets: 已经过滤 showInQuickBar 的自定义命令（由调用方负责）
    /// - presets: 已经过上下文匹配与启停过滤的预置命令（PresetCommandLibrary.visible）
    static func makeItems(snippets: [Snippet],
                          presets: [PresetCommand],
                          context: CommandCenterContext?) -> [QuickCommandItem] {
        var items: [QuickCommandItem] = []

        for snippet in snippets {
            if let context, !snippet.isVisible(in: context) { continue }
            let platforms = snippet.appliesToEnvironments.map(\.rawValue).sorted()
            items.append(QuickCommandItem(
                id: "snippet:\(snippet.id.uuidString)",
                name: snippet.name,
                detail: snippet.note,
                content: snippet.content,
                category: QuickCommandCategory.map(category: snippet.category, tags: []) ?? .custom,
                tags: [],
                source: .custom,
                platformLabel: platforms.isEmpty ? nil : platforms.joined(separator: "/"),
                vendorLabel: snippet.appliesToVendors.first?.rawValue,
                riskLabel: snippet.risk?.label,
                isSensitive: snippet.outputSensitivity == .sensitive,
                requiresParameters: false,
                verified: true
            ))
        }

        for preset in presets {
            let platforms = preset.environments.map(\.rawValue).sorted()
            let vendorLabel: String?
            if preset.vendors.isEmpty {
                vendorLabel = nil
            } else if preset.vendors.count == 1 {
                vendorLabel = preset.vendors.first?.rawValue
            } else {
                vendorLabel = "多厂商"
            }
            items.append(QuickCommandItem(
                id: "preset:\(preset.id)",
                name: preset.name,
                detail: preset.description,
                content: preset.commandTemplate,
                category: QuickCommandCategory.map(category: preset.category, tags: preset.tags)
                    ?? .systemInfo,
                tags: preset.tags,
                source: .system,
                platformLabel: platforms.isEmpty ? nil : platforms.joined(separator: "/"),
                vendorLabel: vendorLabel,
                riskLabel: preset.risk.label,
                isSensitive: preset.outputSensitivity == .sensitive,
                requiresParameters: preset.requiresParameters,
                verified: preset.verified
            ))
        }

        return items
    }

    /// 分类 + 搜索的单一过滤入口（面板 UI 与测试共用，逻辑不散落在视图里）
    static func filter(items: [QuickCommandItem],
                       category: QuickCommandCategory,
                       searchText: String,
                       favoriteIDs: Set<String>,
                       recentIDs: [String]) -> [QuickCommandItem] {
        var result: [QuickCommandItem]
        switch category {
        case .all:
            result = items
        case .recent:
            result = recentIDs.compactMap { id in items.first { $0.id == id } }
        case .favorites:
            result = items.filter { favoriteIDs.contains($0.id) }
        case .custom:
            result = items.filter { $0.source == .custom }
        default:
            result = items.filter { $0.category == category }
        }

        let keyword = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !keyword.isEmpty {
            result = result.filter { $0.searchableText.localizedStandardContains(keyword) }
        }
        return result
    }
}
