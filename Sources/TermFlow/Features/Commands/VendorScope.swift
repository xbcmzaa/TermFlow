import Foundation

// MARK: - 统一命令中心 · 适用范围类型（Phase A）
//
// 架构依据：`docs/COMMAND_CENTER_ARCHITECTURE.md` §3.7（1.1 第 3 轮定稿，ADR-016 / ADR-018）。
//
// 两条贯穿本文件的铁律：
//   ① `PlatformScope` / `VendorScope` 都是**描述性元数据**，不是过滤机制；
//      实际可见性一律由各来源的既有实现（`Snippet.isVisible(in:)` /
//      `PresetCommand.matches(_:)` / `NetworkCommandNode.isVisible(in:)`）负责。
//   ② 统一层**不做统一厂商过滤**——不得用本文件的类型去收紧或放宽任何来源的既有行为。

// MARK: - 平台范围

/// 适用范围（平台维度）：协议 / 操作系统环境。
///
/// `nil` 一律表示「该维度不限」，与「空集合」等价处理——
/// 四条来源都没有「显式声明不限」与「未声明」的语义区分需求
/// （这一点与厂商维度**不同**，厂商维度的空集合语义因来源而异，见 `VendorScope`）。
struct PlatformScope: Hashable, Sendable {
    /// 适用协议（nil = 不限）
    let protocols: Set<SessionProtocol>?
    /// 适用操作系统 / 设备环境（nil = 不限）
    let environments: Set<TargetEnvironment>?

    init(protocols: Set<SessionProtocol>? = nil,
         environments: Set<TargetEnvironment>? = nil) {
        self.protocols = protocols
        self.environments = environments
    }

    /// 归一化构造：**两个维度都为空 → `nil`**（= 该命令无平台限制）。
    ///
    /// 这样「无平台限制」只有一种表示（`nil`），查询层不必再区分
    /// 「`PlatformScope(nil, nil)`」与「`nil`」两种等价形态。
    static func normalized(protocols: Set<SessionProtocol>,
                           environments: Set<TargetEnvironment>) -> PlatformScope? {
        guard !protocols.isEmpty || !environments.isEmpty else { return nil }
        return PlatformScope(protocols: protocols.isEmpty ? nil : protocols,
                             environments: environments.isEmpty ? nil : environments)
    }
}

// MARK: - 厂商范围

/// 适用范围（厂商维度）—— **描述性元数据，不是过滤机制**（ADR-016）。
///
/// 本类型只表达「该来源自己声明了什么」，**不**表达
/// 「这条命令在当前上下文能不能看到」。可见性判定一律由各来源既有实现负责。
///
/// ## 为什么不能退化为 `Set<DeviceVendor>?`
///
/// 两个来源对「空集合」给出**相反**语义（既有代码事实，只读核实）：
///
/// | 来源 | 厂商门实现 | 空集合语义 |
/// |---|---|---|
/// | 系统预置 | `PresetCommand.matches(_:)`：`guard vendors.contains(context.vendor)`（严格包含） | **永不匹配** |
/// | 用户自定义 | `Snippet.isVisible(in:)`：`if !vendors.isEmpty { guard ... }`（空则跳过） | **不限厂商** |
///
/// 单一可选集合无法同时表达这两种相反语义，因此必须携带 `emptySetSemantics`。
struct VendorScope: Hashable, Sendable {

    /// 空集合在**该来源**中的含义（**因来源而异，不可跨来源推断**）
    enum EmptySetSemantics: Hashable, Sendable {
        /// 空集合 = 不限厂商（`Snippet.isVisible(in:)`：空则跳过厂商门）
        case unrestricted
        /// 空集合 = 永不匹配（`PresetCommand.matches(_:)`：厂商门为严格包含，空集恒失败）
        case matchesNothing
    }

    /// 厂商声明本身
    enum Declaration: Hashable, Sendable {
        /// 来源层面**无厂商维度**（Shell 知识库：`CommandSpec` 无 vendor 字段）
        case notDeclared
        /// 来源**显式声明**了厂商集合
        /// - Parameters:
        ///   - vendors: 声明的厂商集合（可为空，含义由 `emptySetSemantics` 决定）
        ///   - emptySetSemantics: 空集合在该来源中的确切含义
        case declared(Set<DeviceVendor>, emptySetSemantics: EmptySetSemantics)
    }

    /// 厂商声明
    let declaration: Declaration

    /// 是否为**显式标注**的通用命令。
    ///
    /// **与 `declaration` 完全独立**：
    /// - **不得**从 `declaration` 推导（尤其**不得**因集合含 `.unknown` 就判为通用）；
    /// - **不得**从「上下文厂商未知」推导；
    /// - 只能由 Adapter **显式**给出。
    let isGeneric: Bool

    init(declaration: Declaration, isGeneric: Bool) {
        self.declaration = declaration
        self.isGeneric = isGeneric
    }

    // MARK: 便捷构造（四个来源各自一种，语义写在构造函数名里，避免调用点猜）

    /// 用户自定义：`Snippet.vendorsRaw` 为空 = 用户**未限定**厂商 = 不限厂商
    /// （既有 `Snippet.isVisible(in:)` 的实际语义）。
    ///
    /// `isGeneric` 显式取 `vendors.isEmpty`：与既有可见性行为结果重合，
    /// 但**语义不同**——「用户未限定」不等于「命令本身通用」（Q-4 结论）。
    static func userDeclared(_ vendors: Set<DeviceVendor>) -> VendorScope {
        VendorScope(declaration: .declared(vendors, emptySetSemantics: .unrestricted),
                    isGeneric: vendors.isEmpty)
    }

    /// 系统预置：`PresetCommand.matches(_:)` 的厂商门是**严格包含**，空集合恒不匹配。
    static func strict(_ vendors: Set<DeviceVendor>) -> VendorScope {
        VendorScope(declaration: .declared(vendors, emptySetSemantics: .matchesNothing),
                    isGeneric: false)
    }

    /// 厂商知识库：单厂商严格过滤（非本厂商条目由懒加载挡在候选集之外）。
    static func singleVendor(_ vendor: DeviceVendor) -> VendorScope {
        VendorScope(declaration: .declared([vendor], emptySetSemantics: .matchesNothing),
                    isGeneric: false)
    }

    /// Shell 知识库：来源层面无厂商维度。
    /// `isGeneric` 为 `true` —— 但**不代表**「已核实通用」，只代表「该来源不谈厂商」。
    static let notApplicable = VendorScope(declaration: .notDeclared, isGeneric: true)
}

// MARK: - 派生读取（只读便利属性，不参与过滤）

extension VendorScope {
    /// 声明的厂商集合（`.notDeclared` → 空集合）。
    /// **仅供展示 / 排序 / 追溯**，不得用于过滤（ADR-016）。
    var declaredVendors: Set<DeviceVendor> {
        switch declaration {
        case .notDeclared:
            return []
        case let .declared(vendors, _):
            return vendors
        }
    }

    /// 声明的厂商集合中是否含「未识别」占位。
    /// 用于**展示与追溯**（如详情页标注「含未识别厂商」），**不得**据此判为通用。
    var declaresUnknownVendor: Bool {
        declaredVendors.contains(.unknown)
    }
}
