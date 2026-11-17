import Foundation
@testable import TermFlow

// MARK: - B1-C：旧面板双来源组装方法的**冻结基线**
//
// 本文件是 B1-C 清理前 `QuickCommandCatalog.makeItems(snippets:presets:context:)` 的
// **逐行副本**，一行逻辑都没改。它的唯一用途是作为统一查询通路的**独立参照**：
//   - TCR-1：完整 ID 数组逐位相等（含顺序）
//   - TCR-5：13 个展示字段逐字段相等
//
// **禁止在生产代码中引用**（也不会被生产代码引用 —— 测试目标不参与 App 构建）。
// 生产侧的两个等价入口是：
//   - 上下文可用：`QuickCommandCatalog.items(from:)`（统一查询）
//   - 上下文不可用：`QuickCommandCatalog.makeSnippetItems(snippets:context:)`（回退通路）
//
// 之所以冻结而不直接删除：删掉它，TCR-1 就只剩硬编码 ID 比对，
// 分类 / 标签 / 风险徽标 / verified / 厂商文案这些字段的漂移将不再有任何独立参照。

enum LegacyPanelReference {

    /// 清理前的完整实现：自定义命令在前、预置在后，逐条映射 13 个字段。
    /// - Parameters:
    ///   - snippets: 已过滤 `showInQuickBar` 的自定义命令
    ///   - presets: 已按上下文匹配与启停过滤的预置命令
    ///   - context: `nil` 时不做任何上下文过滤
    static func items(snippets: [Snippet],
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
}
