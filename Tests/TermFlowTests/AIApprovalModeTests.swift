import Testing
@testable import TermFlow

/// Phase 7：三种访问模式全部真实生效；「手动批准」沿用历史持久化值 standard。
struct AIApprovalModeTests {

    @Test("三种模式均可用，默认只读")
    func defaultIsReadOnly() {
        #expect(AIApprovalMode.default == .readOnly)
        #expect(AIApprovalMode.allCases.count == 3)
        #expect(AIApprovalMode.allCases.map(\.label) == ["只读", "手动批准", "完全访问"])
    }

    @Test("手动批准沿用历史持久化值 standard")
    func manualKeepsLegacyRawValue() {
        #expect(AIApprovalMode.manual.rawValue == "standard")
        #expect(AIApprovalMode(persisted: "standard") == .manual)
        #expect(AIApprovalMode(persisted: "manual") == .readOnly, "未知值必须回落到只读")
        #expect(AIApprovalMode(persisted: nil) == .readOnly)
        #expect(AIApprovalMode(persisted: "fullAccess") == .fullAccess)
    }

    @Test("权限摘要如实描述三种模式")
    func permissionSummaries() {
        #expect(AIApprovalMode.readOnly.permissionSummary == "仅允许只读查询，禁止任何变更")
        #expect(AIApprovalMode.manual.permissionSummary == "每项变更均需单独批准后执行")
        #expect(AIApprovalMode.fullAccess.permissionSummary == "授权范围内自主执行；高风险仍需确认")

        #expect(!AIApprovalMode.readOnly.allowsMutatingOperations)
        #expect(AIApprovalMode.manual.allowsMutatingOperations)
        #expect(!AIApprovalMode.manual.allowsAutonomousMutatingOperations)
        #expect(AIApprovalMode.fullAccess.allowsAutonomousMutatingOperations)
    }
}
