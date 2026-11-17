import XCTest
@testable import TermFlow

@MainActor
final class RightSidebarStateTests: XCTestCase {

    private var originalPage: String?

    override func setUp() async throws {
        originalPage = UserDefaults.standard.string(forKey: RightSidebarPage.storageKey)
        UserDefaults.standard.removeObject(forKey: RightSidebarPage.storageKey)
    }

    override func tearDown() async throws {
        if let originalPage {
            UserDefaults.standard.set(originalPage, forKey: RightSidebarPage.storageKey)
        } else {
            UserDefaults.standard.removeObject(forKey: RightSidebarPage.storageKey)
        }
    }

    func testColdStartIsCollapsed() {
        let state = RightSidebarState()
        XCTAssertNil(state.renderedPage)
        XCTAssertFalse(state.contentVisible)
    }

    func testUserShowSyncsActivePage() {
        let state = RightSidebarState()
        state.userShow(.assistant)
        XCTAssertEqual(state.renderedPage, .assistant)
        XCTAssertEqual(state.activePage, .assistant)
        XCTAssertEqual(UserDefaults.standard.string(forKey: RightSidebarPage.storageKey), "assistant")
    }

    func testUserCollapseIsStickyAgainstAutoExpand() {
        let state = RightSidebarState()
        state.userShow(.monitor)
        state.userCollapse()

        state.monitorConnected(attemptID: UUID(), runtimeSessionID: UUID())

        XCTAssertNil(state.renderedPage)   // 用户收起后不得自动展开
    }

    func testAutoExpandDoesNotStealAIPage() {
        let state = RightSidebarState()
        state.userShow(.assistant)

        state.monitorConnected(attemptID: UUID(), runtimeSessionID: UUID())

        XCTAssertEqual(state.renderedPage, .assistant)
    }

    func testAutoExpandOnceWhenIdle() {
        let state = RightSidebarState()
        let attempt = UUID()

        state.monitorConnected(attemptID: attempt, runtimeSessionID: UUID())
        XCTAssertEqual(state.renderedPage, .monitor)

        // 已消费的尝试不再触发；用户收起后也不能被它重新展开
        state.userCollapse()
        state.monitorConnected(attemptID: attempt, runtimeSessionID: UUID())
        XCTAssertNil(state.renderedPage)
    }

    func testSpaceProtectionCollapsesAndRestores() {
        let state = RightSidebarState()
        state.userShow(.monitor)

        state.updateAvailableCenter(500)
        XCTAssertNil(state.renderedPage)   // 空间不足，仅临时隐藏

        state.updateAvailableCenter(560)
        XCTAssertEqual(state.renderedPage, .monitor)   // 恢复用户原页面
    }

    func testSpaceProtectionDoesNotChangeUserIntent() {
        let state = RightSidebarState()
        state.userShow(.monitor)
        state.updateAvailableCenter(500)
        XCTAssertNil(state.renderedPage)

        // 空间低于硬下限 360：用户手动展开也不生效
        state.updateAvailableCenter(300)
        state.userShow(.assistant)
        XCTAssertNil(state.renderedPage)
        XCTAssertEqual(state.activePage, .monitor)   // 意图未被失败操作污染
    }

    func testReconnectWithoutAttemptDoesNotExpand() {
        let state = RightSidebarState()
        // 自动重连不生成 attemptID：即使连接成功也不得展开
        state.monitorConnected(attemptID: nil, runtimeSessionID: UUID())
        XCTAssertNil(state.renderedPage)
    }

    func testConnectionEndedCleansAttemptButKeepsExpandedPage() {
        let state = RightSidebarState()
        let runtime = UUID()
        state.monitorConnected(attemptID: UUID(), runtimeSessionID: runtime)
        XCTAssertEqual(state.renderedPage, .monitor)

        state.connectionEnded(runtimeSessionID: runtime)
        // 断开不自动收起（保留未连接态）；清理只影响去重集合
        XCTAssertEqual(state.renderedPage, .monitor)
    }
}
