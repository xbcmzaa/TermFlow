import Testing
import Foundation
@testable import XTerm

/// TermFlow UI Phase 1：布局状态模型测试
/// 覆盖：WorkspaceLayoutState 编解码往返（持久化格式兼容）/ 面板宽度钳制（V2.0 §2.2 最小值约束）

@Suite(.serialized)
@MainActor
struct LayoutStateTests {

    // MARK: - 持久化格式（UserDefaults 存 JSON；字段增删须向后兼容）

    @Test("布局状态编解码往返")
    func layoutStateCodableRoundTrip() throws {
        var state = WorkspaceLayoutState()
        state.leftPanelVisible = false
        state.rightPanelVisible = true
        state.leftPanelWidth = 260
        state.rightPanelWidth = 420

        let data = try JSONEncoder().encode(state)
        let decoded = try JSONDecoder().decode(WorkspaceLayoutState.self, from: data)

        #expect(decoded == state)
        #expect(decoded.leftPanelVisible == false)
        #expect(decoded.rightPanelWidth == 420)
    }

    @Test("旧版本布局数据缺字段 → 默认值")
    func layoutStateLegacyDecode() throws {
        // Phase 2 若新增字段，旧 JSON 解码应回退默认值；当前字段集的旧数据即全字段
        let legacyJSON = """
        {"leftPanelVisible":true,"rightPanelVisible":false,"leftPanelWidth":300,"rightPanelWidth":360}
        """
        let decoded = try JSONDecoder().decode(WorkspaceLayoutState.self, from: Data(legacyJSON.utf8))
        #expect(decoded.leftPanelVisible == true)
        #expect(decoded.rightPanelVisible == false)
        #expect(decoded.leftPanelWidth == 300)
    }

    // MARK: - 宽度钳制（左 ≥220 / 右 ≥300，上限各 460/500）

    @Test("左栏宽度钳制到 220–460")
    func leftWidthClamp() {
        let model = WorkspaceContextModel()

        model.setLeftPanelWidth(80)
        #expect(model.layout.leftPanelWidth == Double(TermFlowPalette.leftPanelMin), "不得低于 220pt")

        model.setLeftPanelWidth(9_999)
        #expect(model.layout.leftPanelWidth == Double(TermFlowPalette.leftPanelMax), "不得超过 460pt")

        model.setLeftPanelWidth(320)
        #expect(model.layout.leftPanelWidth == 320, "区间内原样生效")
    }

    @Test("右栏宽度钳制到 300–500")
    func rightWidthClamp() {
        let model = WorkspaceContextModel()

        model.setRightPanelWidth(120)
        #expect(model.layout.rightPanelWidth == Double(TermFlowPalette.rightPanelMin), "不得低于 300pt（V2.0 §2.2）")

        model.setRightPanelWidth(6000)
        #expect(model.layout.rightPanelWidth == Double(TermFlowPalette.rightPanelMax))

        model.setRightPanelWidth(380)
        #expect(model.layout.rightPanelWidth == 380)
    }

    @Test("重置布局恢复默认")
    func resetLayout() {
        let model = WorkspaceContextModel()
        model.setLeftPanelWidth(400)
        model.setRightPanelWidth(480)

        model.resetLayout()

        #expect(model.layout == WorkspaceLayoutState())
    }
}
