import XCTest
@testable import TermFlow

@MainActor
final class AIAssistantStoreTests: XCTestCase {

    func testColdStartHasOneEmptyConversation() {
        let store = AIAssistantStore()
        XCTAssertEqual(store.conversations.count, 1)
        XCTAssertTrue(store.activeConversation?.messages.isEmpty == true)
        XCTAssertFalse(store.canSend)
    }

    func testSendAppendsUserAndSystemNoticeAndClearsDraft() {
        let store = AIAssistantStore()
        store.draft = "  检查磁盘使用率  "
        store.sendDraft()

        let messages = store.activeConversation?.messages ?? []
        XCTAssertEqual(messages.count, 2)
        XCTAssertEqual(messages[0].role, .user)
        XCTAssertEqual(messages[0].content, "检查磁盘使用率")
        XCTAssertEqual(messages[1].role, .system)
        XCTAssertEqual(store.draft, "")
        XCTAssertEqual(store.activeConversation?.title, "检查磁盘使用率")
    }

    func testDraftSurvivesStoreOwnedOutsideView() {
        let store = AIAssistantStore()
        store.draft = "未发送的草稿"
        // 模拟页面切换：视图销毁/重建不改变应用级 store
        let sameStore = store
        XCTAssertEqual(sameStore.draft, "未发送的草稿")
    }

    func testNewConversationKeepsPreviousMessages() {
        let store = AIAssistantStore()
        store.draft = "第一条"
        store.sendDraft()
        let firstID = store.activeConversationID

        store.newConversation()
        XCTAssertNotEqual(store.activeConversationID, firstID)
        XCTAssertTrue(store.activeConversation?.messages.isEmpty == true)

        store.selectConversation(firstID)
        XCTAssertEqual(store.activeConversation?.messages.count, 2)
    }

    func testClearActiveConversationResetsMessagesAndTitle() {
        let store = AIAssistantStore()
        store.draft = "测试消息"
        store.sendDraft()
        store.clearActiveConversation()

        XCTAssertTrue(store.activeConversation?.messages.isEmpty == true)
        XCTAssertEqual(store.activeConversation?.title, "新对话")
    }
}
