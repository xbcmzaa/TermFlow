import Testing
import Foundation
@testable import TermFlow

// MARK: - 文件冲突策略（Phase 4）

@Suite struct TransferConflictResolverTests {

    @Test func 无冲突时全部照传() {
        let plan = TransferConflictResolver.plan(sourceNames: ["a.txt", "b.txt"],
                                                 existing: ["c.txt"],
                                                 policy: .overwrite)
        #expect(plan.conflicts.isEmpty)
        #expect(plan.actions == [.transfer(name: "a.txt"), .transfer(name: "b.txt")])
        #expect(plan.transferCount == 2 && plan.skipCount == 0)
    }

    @Test func 覆盖策略保留原名() {
        let plan = TransferConflictResolver.plan(sourceNames: ["a.txt"],
                                                 existing: ["a.txt"],
                                                 policy: .overwrite)
        #expect(plan.conflicts == ["a.txt"])
        #expect(plan.actions == [.transfer(name: "a.txt")])
    }

    @Test func 跳过策略只传不冲突项() {
        let plan = TransferConflictResolver.plan(sourceNames: ["a.txt", "b.txt"],
                                                 existing: ["a.txt"],
                                                 policy: .skip)
        #expect(plan.actions == [.skip(name: "a.txt"), .transfer(name: "b.txt")])
        #expect(plan.transferCount == 1 && plan.skipCount == 1)
    }

    @Test func 重命名策略避开已存在与本批次重名() {
        let plan = TransferConflictResolver.plan(sourceNames: ["报告.pdf", "报告.pdf"],
                                                 existing: ["报告.pdf", "报告 (2).pdf"],
                                                 policy: .rename)
        #expect(plan.actions == [.transfer(name: "报告 (3).pdf"), .transfer(name: "报告 (4).pdf")])
        #expect(plan.conflicts == ["报告.pdf", "报告.pdf"])
    }

    @Test func 取消策略不产生传输() {
        let plan = TransferConflictResolver.plan(sourceNames: ["a.txt", "b.txt"],
                                                 existing: ["a.txt", "b.txt"],
                                                 policy: .cancel)
        #expect(plan.isNoop)
        #expect(plan.actions.allSatisfy { if case .skip = $0 { return true } else { return false } })
    }

    @Test func 无扩展名与隐藏文件重命名() {
        #expect(TransferConflictResolver.uniqueName(for: "LICENSE", taken: ["LICENSE"]) == "LICENSE (2)")
        #expect(TransferConflictResolver.uniqueName(for: ".env", taken: [".env"]) == ".env (2)")
        #expect(TransferConflictResolver.uniqueName(for: "a.tar.gz", taken: ["a.tar.gz"])
                == "a.tar (2).gz")
    }

    @Test func 空名字被忽略() {
        let plan = TransferConflictResolver.plan(sourceNames: ["", "   ", "ok.txt"],
                                                 existing: [],
                                                 policy: .overwrite)
        #expect(plan.actions == [.transfer(name: "ok.txt")])
    }
}
