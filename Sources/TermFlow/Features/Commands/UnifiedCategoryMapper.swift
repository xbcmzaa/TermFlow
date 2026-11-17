import Foundation

// MARK: - 统一命令中心 · 分类映射（Phase A）
//
// 架构依据：`docs/COMMAND_CENTER_ARCHITECTURE.md` §3.5。
//
// 唯一原则：**不新建第二套映射规则**。
// 现有 `QuickCommandCategory.map(category:tags:)` 已是权威的单向映射，且带「未知返回 nil」的
// 保守语义；本类型**委托**它，只做两件它做不到的事：
//   ① `QuickCommandCategory` → `UnifiedCommandCategory` 的**同构转换**（rawValue 一致，无需重写 14 条规则）；
//   ② 补齐 G8：Snippet 的 4 个中文分类（运维 / 部署 / 监控 / 网络）此前全部落 `.custom`。

/// 统一分类映射入口（**集中管理，不散落在视图或 Adapter 里**）
enum UnifiedCategoryMapper {

    /// 5 套来源分类 → 统一分类。
    ///
    /// 判定顺序：
    /// 1. 委托既有 `QuickCommandCategory.map(category:tags:)`（权威映射表）；
    /// 2. 委托不到时，补 Snippet 的四个中文白名单分类（G8）；
    /// 3. 仍无法映射 → 按来源兜底（见 `fallback(for:)`），**不猜测**更细的分类。
    ///
    /// - Parameters:
    ///   - category: 来源原始分类字符串（**不改写来源数据**，仅读取）
    ///   - tags: 来源标签（参与既有映射表的标签优先规则）
    ///   - source: 来源类型（决定第 2 / 3 步的兜底路径）
    static func map(category: String,
                    tags: [String],
                    source: CommandSourceKind) -> UnifiedCommandCategory {
        // ① 权威映射表（不重写规则）
        if let quick = QuickCommandCategory.map(category: category, tags: tags),
           let unified = UnifiedCommandCategory(rawValue: quick.rawValue) {
            return unified
        }

        // ② G8：Snippet 白名单 4 类补齐
        //    `Snippet.categories` 是存量数据契约（白名单不改），缺口在映射侧补。
        if source == .userSnippet, let unified = snippetCategoryMap[category] {
            return unified
        }

        // ③ 兜底
        return fallback(for: source)
    }

    /// `QuickCommandCategory` → `UnifiedCommandCategory`（同构转换）。
    ///
    /// 两个枚举的 `rawValue` 逐一相同（有单测锁定），因此按 `rawValue` 转换，
    /// **不写第二份 14 条 switch** —— 否则就会重演审计 §6 里「多处重复实现」的同类问题。
    static func map(quick quickCategory: QuickCommandCategory) -> UnifiedCommandCategory {
        // 同构由单测保证；万一未来某一侧新增 case 而未同步，退回 `.all` 而非崩溃。
        UnifiedCommandCategory(rawValue: quickCategory.rawValue) ?? .all
    }

    // MARK: 映射明细

    /// Snippet 白名单分类（`Snippet.categories`）→ 统一分类。
    ///
    /// 这是 Phase A 的**保守默认**（四个分类在原面板里全部落到「自定义」，
    /// 用户按「运维 / 部署 / 监控 / 网络」分类后无法在别的分类下找到）：
    ///
    /// | Snippet 分类 | 统一分类 | 依据 |
    /// |---|---|---|
    /// | 运维 | `.systemInfo` | 日常运维最常用入口是系统信息 / 状态 |
    /// | 部署 | `.packages` | 部署动作涉及制品 / 软件包分发 |
    /// | 监控 | `.cpuMemory` | 监控以资源指标为主（日志另有 `.logs`） |
    /// | 网络 | `.network` | 直接对应 |
    ///
    /// 该表属**展示层分类决策**，若 Phase B 接入面板后发现不合适，
    /// 只改这一张表即可（不涉及任何来源数据、不涉及 Q-7 的网络分类决策）。
    private static let snippetCategoryMap: [String: UnifiedCommandCategory] = [
        "运维": .systemInfo,
        "部署": .packages,
        "监控": .cpuMemory,
        "网络": .network,
    ]

    /// 无法映射时的兜底（按来源区分，与现有面板行为保持一致）
    ///
    /// - 用户自定义 → `.custom`（与 `QuickCommandCatalog.makeSnippetItems` 既有兜底一致）
    /// - 系统预置 → `.systemInfo`（同上）
    /// - Shell 知识库 → `.custom`（既有 5 类枚举已全部可映射，此处仅防御）
    /// - 厂商知识库 → `.network`（节点分类恒 `.network`）
    private static func fallback(for source: CommandSourceKind) -> UnifiedCommandCategory {
        switch source {
        case .userSnippet: return .custom
        case .systemPreset: return .systemInfo
        case .vendorKnowledge: return .network
        case .shellKnowledge: return .custom
        }
    }
}
