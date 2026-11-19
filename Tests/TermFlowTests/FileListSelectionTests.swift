import Foundation
import Testing
@testable import TermFlow

/// 文件列表多选语义（Phase 6-B）
///
/// 只测纯模型：Command 切换、Shift 区间（含反向与锚点缺失）、⌘⇧ 并入、
/// 列表刷新后的剪枝。UI 层的点击事件读取 NSApp.currentEvent，无法在此环境驱动。
@Suite("FileListSelection", .serialized)
struct FileListSelectionTests {

    private let order = ["a", "b", "c", "d", "e"]

    @Test func 单击仅选中一项并重置锚点() {
        var selection = FileListSelection<String>()
        selection.click("b", in: order, modifiers: [])
        #expect(selection.selected == ["b"])
        selection.click("d", in: order, modifiers: [])
        #expect(selection.selected == ["d"], "无修饰键点击应替换选择")
        #expect(selection.anchor == "d")
    }

    @Test func Command点击切换单项() {
        var selection = FileListSelection<String>()
        selection.click("a", in: order, modifiers: [])
        selection.click("c", in: order, modifiers: .command)
        #expect(selection.selected == ["a", "c"])
        selection.click("a", in: order, modifiers: .command)
        #expect(selection.selected == ["c"], "再次 Command 点击应取消该项")
    }

    @Test func Shift点击按锚点做区间选择() {
        var selection = FileListSelection<String>()
        selection.click("b", in: order, modifiers: [])
        selection.click("d", in: order, modifiers: .shift)
        #expect(selection.selected == ["b", "c", "d"])
    }

    @Test func Shift反向区间同样成立() {
        var selection = FileListSelection<String>()
        selection.click("d", in: order, modifiers: [])
        selection.click("b", in: order, modifiers: .shift)
        #expect(selection.selected == ["b", "c", "d"])
    }

    @Test func CommandShift把区间并入已有选择() {
        var selection = FileListSelection<String>()
        selection.click("a", in: order, modifiers: [])
        selection.click("e", in: order, modifiers: [.command, .shift])
        #expect(selection.selected == ["a", "b", "c", "d", "e"])
    }

    @Test func 锚点缺失时Shift退化为单选() {
        var selection = FileListSelection<String>()
        selection.click("c", in: order, modifiers: .shift)
        #expect(selection.selected == ["c"])
    }

    @Test func 全选与清空() {
        var selection = FileListSelection<String>()
        selection.selectAll(order)
        #expect(selection.count == 5)
        selection.clear()
        #expect(selection.isEmpty)
        #expect(selection.anchor == nil)
    }

    @Test func 刷新后剪枝移除已消失条目() {
        var selection = FileListSelection<String>()
        selection.selectAll(order)
        selection.prune(to: ["a", "c", "e"])
        #expect(selection.selected == ["a", "c", "e"])
    }

    @Test func 锚点消失后区间重新开始() {
        var selection = FileListSelection<String>()
        selection.click("b", in: order, modifiers: [])
        selection.prune(to: ["a", "c", "d", "e"])
        #expect(selection.anchor == nil)
        selection.clear()
        selection.click("d", in: ["a", "c", "d", "e"], modifiers: [.shift])
        #expect(selection.selected == ["d"], "锚点已失效时 Shift 退化为单选，不会误选幽灵区间")
    }

    @Test func 顺序稳定便于批量入队() {
        var selection = FileListSelection<String>()
        selection.click("d", in: order, modifiers: [])
        selection.click("b", in: order, modifiers: .command)
        #expect(selection.ordered(in: order) == ["b", "d"])
    }

    @Test func 点击列表外条目被忽略() {
        var selection = FileListSelection<String>()
        selection.click("z", in: order, modifiers: [])
        #expect(selection.isEmpty)
    }
}

/// 拖拽载荷批次编解码（Phase 6-B/6-C）
@Suite("RemoteDragPayload 批次")
struct RemoteDragPayloadBatchTests {

    @Test func 数组载荷可解码为批次() throws {
        let items = [
            RemoteDragPayload(name: "a.txt", absolutePath: "/a.txt", isDirectory: false),
            RemoteDragPayload(name: "dir", absolutePath: "/dir", isDirectory: true),
        ]
        let data = try JSONEncoder().encode(items)
        let json = String(decoding: data, as: UTF8.self)
        #expect(RemoteDragPayload.decodeBatch(json) == items)
    }

    @Test func 旧单条载荷仍兼容() {
        let single = RemoteDragPayload(name: "a.txt", absolutePath: "/a.txt", isDirectory: false)
        #expect(RemoteDragPayload.decodeBatch(single.jsonString) == [single])
    }

    @Test func 非法载荷返回空批次() {
        #expect(RemoteDragPayload.decodeBatch("not json").isEmpty)
        #expect(RemoteDragPayload.decodeBatch("{}").isEmpty)
    }
}
