import Foundation

/// AI 访问模式（Phase 7A）。
///
/// 三种模式在本次实现中全部真实生效，由 `AIPermissionPolicy` 与执行网关强制检查：
/// - 只读：只允许只读工具与只读命令，变更操作在网关层直接拒绝；
/// - 手动批准：每个变更操作执行前必须由用户逐条批准；
/// - 完全访问：普通变更操作可自主执行，高风险/不可逆/权限提升仍需单独批准。
///
/// 兼容性：历史数据中的「普通批准」持久化值为 `standard`，显示名称已调整为「手动批准」，
/// rawValue 保持不变，避免已有数据与历史对话失效。
enum AIApprovalMode: String, CaseIterable, Identifiable, Sendable, Codable {
    case readOnly
    /// 手动批准；rawValue 保持 `standard` 以兼容既有数据
    case manual = "standard"
    case fullAccess

    static let `default`: AIApprovalMode = .readOnly

    /// 解析外部存储值；未知或旧值一律回落到只读，绝不默认放宽权限。
    init(persisted: String?) {
        guard let persisted, let mode = AIApprovalMode(rawValue: persisted) else {
            self = .readOnly
            return
        }
        self = mode
    }

    var id: String { rawValue }

    var label: String {
        switch self {
        case .readOnly: return "只读"
        case .manual: return "手动批准"
        case .fullAccess: return "完全访问"
        }
    }

    var systemImage: String {
        switch self {
        case .readOnly: return "eye"
        case .manual: return "hand.raised"
        case .fullAccess: return "bolt"
        }
    }

    /// 菜单中的一行说明
    var detail: String {
        switch self {
        case .readOnly: return "仅允许只读查询与诊断，禁止修改服务器"
        case .manual: return "每项变更操作在执行前均需用户单独批准"
        case .fullAccess: return "授权范围内自主执行普通运维操作；高风险与 sudo 仍需确认"
        }
    }

    /// 菜单中的权限说明（不夸大实际能力）
    var permissionSummary: String {
        switch self {
        case .readOnly: return "仅允许只读查询，禁止任何变更"
        case .manual: return "每项变更均需单独批准后执行"
        case .fullAccess: return "授权范围内自主执行；高风险仍需确认"
        }
    }

    /// 是否允许变更类操作进入执行流程（仍需策略/审批判断）
    var allowsMutatingOperations: Bool {
        self != .readOnly
    }

    /// 是否允许普通变更操作无需逐条批准（仅完全访问）
    var allowsAutonomousMutatingOperations: Bool {
        self == .fullAccess
    }
}
