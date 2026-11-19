import Testing
import Foundation
@testable import TermFlow

// MARK: - 传输历史日期分组（Phase H）

@Suite struct TransferDateGroupingTests {

    private func job(_ name: String, at date: Date) -> TransferJob {
        var job = TransferJob(kind: .upload, sourceName: name, destination: "/tmp/\(name)", totalBytes: 1)
        job.createdAt = date
        job.state = .done
        return job
    }

    private let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai") ?? .current
        return calendar
    }()

    @Test func 今天昨天与更早分组() throws {
        let now = calendar.date(from: DateComponents(year: 2026, month: 11, day: 19, hour: 15))!
        let today = job("today.bin", at: now.addingTimeInterval(-3600))
        let yesterday = job("yesterday.bin", at: now.addingTimeInterval(-26 * 3600))
        let older = job("older.bin", at: calendar.date(from: DateComponents(year: 2026, month: 10, day: 2))!)
        let lastYear = job("last-year.bin", at: calendar.date(from: DateComponents(year: 2025, month: 12, day: 31))!)

        let groups = TransferDateGrouping.groups([today, yesterday, older, lastYear],
                                                 now: now, calendar: calendar)
        #expect(groups.map(\.title) == ["今天", "昨天", "10月2日", "2025年12月31日"])
        #expect(groups[0].jobs.map(\.sourceName) == ["today.bin"])
        #expect(groups[2].jobs.map(\.sourceName) == ["older.bin"])
    }

    @Test func 同一天的任务落在同一组且保持原顺序() throws {
        let now = calendar.date(from: DateComponents(year: 2026, month: 11, day: 19, hour: 9))!
        let a = job("a.bin", at: now.addingTimeInterval(-60))
        let b = job("b.bin", at: now.addingTimeInterval(-120))
        let c = job("c.bin", at: now.addingTimeInterval(-180))

        let groups = TransferDateGrouping.groups([a, b, c], now: now, calendar: calendar)
        #expect(groups.count == 1)
        #expect(groups[0].jobs.map(\.sourceName) == ["a.bin", "b.bin", "c.bin"])
    }

    @Test func 空输入返回空分组() {
        #expect(TransferDateGrouping.groups([], calendar: calendar).isEmpty)
    }
}
