import Testing
import Foundation
@testable import TermFlow

/// 跳板链拓扑解析纯函数测试（SSHHopChain.resolve / canJump）
/// 覆盖：无跳板 / 单级 / 多级顺序 / 环 / 自环 / 引用缺失 / 编辑器过滤
struct JumpChainTests {

    private func makeConfig(_ name: String, host: String = "10.0.0.1") -> SessionConfig {
        var c = SessionConfig()
        c.name = name
        c.host = host
        c.username = "root"
        return c
    }

    // MARK: - resolve（拓扑 → 外→内链）

    @Test func 无跳板返回空链() {
        let target = makeConfig("A")
        let chain = SSHHopChain.resolve(allSessions: [target], target: target)
        #expect(chain == [])
    }

    @Test func 单级跳板() {
        let bastion = makeConfig("B")
        var target = makeConfig("A")
        target.jumpSessionID = bastion.id

        let chain = SSHHopChain.resolve(allSessions: [target, bastion], target: target)
        #expect(chain?.map(\.id) == [bastion.id], "单级跳板链应只含 B")
    }

    @Test func 多级跳板外层在前() {
        // A 经 B，B 经 C → 链 = [C, B]（先连 C 再跳到 B 再跳到 A）
        let bastion1 = makeConfig("B")
        let bastion2 = makeConfig("C")
        var target = makeConfig("A")
        target.jumpSessionID = bastion1.id
        var b = bastion1
        b.jumpSessionID = bastion2.id

        let chain = SSHHopChain.resolve(allSessions: [target, b, bastion2], target: target)
        #expect(chain?.map(\.id) == [bastion2.id, bastion1.id], "多级链应外→内 [C, B]")
    }

    @Test func 双节点环返回nil() {
        var a = makeConfig("A")
        var b = makeConfig("B")
        a.jumpSessionID = b.id
        b.jumpSessionID = a.id

        #expect(SSHHopChain.resolve(allSessions: [a, b], target: a) == nil)
        #expect(SSHHopChain.resolve(allSessions: [a, b], target: b) == nil)
    }

    @Test func 三节点环返回nil() {
        var a = makeConfig("A")
        var b = makeConfig("B")
        var c = makeConfig("C")
        a.jumpSessionID = b.id
        b.jumpSessionID = c.id
        c.jumpSessionID = a.id

        #expect(SSHHopChain.resolve(allSessions: [a, b, c], target: a) == nil)
        #expect(SSHHopChain.resolve(allSessions: [a, b, c], target: c) == nil)
    }

    @Test func 自环返回nil() {
        var a = makeConfig("A")
        a.jumpSessionID = a.id

        #expect(SSHHopChain.resolve(allSessions: [a], target: a) == nil)
    }

    @Test func 引用的跳板已被删除返回nil() {
        var target = makeConfig("A")
        target.jumpSessionID = UUID() // 不存在于库

        #expect(SSHHopChain.resolve(allSessions: [target], target: target) == nil)
    }

    // MARK: - canJump（编辑器过滤）

    @Test func 编辑器排除自身() {
        let a = makeConfig("A")
        #expect(!SSHHopChain.canJump(via: a, to: a, allSessions: [a]))
    }

    @Test func 编辑器允许无环跳板() {
        let b = makeConfig("B")
        var a = makeConfig("A")
        a.jumpSessionID = b.id

        // B 可作为 A 的跳板
        #expect(SSHHopChain.canJump(via: b, to: a, allSessions: [a, b]))
        // A 不能作为 B 的跳板（B→A→B 成环）
        #expect(!SSHHopChain.canJump(via: a, to: b, allSessions: [a, b]))
    }

    @Test func 编辑器链上环不可达目标仍可判() {
        // X→Y、Y→X 互相成环：X 自身连不上（链断），既不能作为 Y 的跳板（成环），也不该作为 Z 的跳板（Z 经它会必然 broken）
        var x = makeConfig("X")
        var y = makeConfig("Y")
        let z = makeConfig("Z")
        x.jumpSessionID = y.id
        y.jumpSessionID = x.id

        #expect(!SSHHopChain.canJump(via: x, to: z, allSessions: [x, y, z]),
               "X 链路成环自身不可达，不应出现在任何会话的跳板候选里")
        #expect(!SSHHopChain.canJump(via: x, to: y, allSessions: [x, y, z]), "Y 在 X 的链上，选 X 跳 Y 会成环")
    }
}
