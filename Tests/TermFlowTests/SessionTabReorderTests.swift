import Testing
import Foundation
@testable import TermFlow

/// TF-SESSION-TAB-DRAG-REORDER：标签顺序计算（纯函数，不依赖真实连接）
@MainActor
struct SessionTabReorderTests {

    private let a = UUID(), b = UUID(), c = UUID(), d = UUID()

    @Test func moveMiddleBeforeFirst() {
        #expect(AppState.reorderedIDs([a, b, c], moving: b, before: a) == [b, a, c])
    }

    @Test func moveFirstBeforeLast() {
        #expect(AppState.reorderedIDs([a, b, c], moving: a, before: c) == [b, a, c])
    }

    @Test func moveLastBeforeFirst() {
        #expect(AppState.reorderedIDs([a, b, c], moving: c, before: a) == [c, a, b])
    }

    @Test func moveAcrossMultiple() {
        #expect(AppState.reorderedIDs([a, b, c, d], moving: a, before: d) == [b, c, a, d])
    }

    @Test func adjacentSwap() {
        #expect(AppState.reorderedIDs([a, b], moving: b, before: a) == [b, a])
    }

    @Test func invalidTargetKeepsOrder() {
        #expect(AppState.reorderedIDs([a, b], moving: a, before: UUID()) == [a, b])
    }

    @Test func sameIDKeepsOrder() {
        #expect(AppState.reorderedIDs([a, b], moving: a, before: a) == [a, b])
    }
}
