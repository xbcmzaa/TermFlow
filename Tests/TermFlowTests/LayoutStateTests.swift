import Testing
import Foundation
@testable import TermFlow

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

    @Test("重置布局恢复默认（v0.28.4：无连接权限时右栏收敛为不展示）")
    func resetLayout() {
        // 无展开权限（无已连接会话）：重置后右栏不得展开（其余字段恢复默认）
        let model = WorkspaceContextModel()
        model.setLeftPanelWidth(400)
        model.setRightPanelWidth(480)

        model.resetLayout()

        var expected = WorkspaceLayoutState()
        expected.rightPanelVisible = false
        #expect(model.layout == expected, "无连接权限时重置后右栏应收敛为不展示")

        // 有展开权限：重置后右栏恢复默认可见
        let allowed = WorkspaceContextModel()
        allowed.rightPanelExpandAllowed = true
        allowed.resetLayout()
        #expect(allowed.layout == WorkspaceLayoutState())
    }

    // MARK: - v0.28.4 右栏监控展开权限（有已连接会话才允许展开，默认不展示）

    @Test("右栏展开守卫：无权限时不可展开、收起不受限")
    func rightPanelExpandGuard() {
        let model = WorkspaceContextModel()
        // 不依赖初始持久化状态：先收敛到已知态（收起永远允许）
        model.setRightPanel(visible: false)
        #expect(model.layout.rightPanelVisible == false)

        // 无权限时反复 toggle / setRightPanel(true) 均不生效
        model.toggleRightPanel()
        #expect(model.layout.rightPanelVisible == false, "无连接时展开动作不得生效")
        model.setRightPanel(visible: true)
        #expect(model.layout.rightPanelVisible == false, "无连接时显式展开不得生效")

        // 授权后可展开；再收起仍可（收起不受权限限制）
        model.rightPanelExpandAllowed = true
        model.setRightPanel(visible: true)
        #expect(model.layout.rightPanelVisible == true)
        model.toggleRightPanel()
        #expect(model.layout.rightPanelVisible == false, "有连接时收起仍允许")
        model.toggleRightPanel()
        #expect(model.layout.rightPanelVisible == true, "有连接时重新展开允许")

        // 面板已展开但权限撤销（断开）：保持展开（等待重连，不闪烁）；仅新展开被拦
        model.rightPanelExpandAllowed = false
        #expect(model.layout.rightPanelVisible == true, "断开不自动收起")
        model.toggleRightPanel()
        #expect(model.layout.rightPanelVisible == false, "断开后收起允许")
        model.toggleRightPanel()
        #expect(model.layout.rightPanelVisible == false, "断开后再次展开被拦")
    }
}
