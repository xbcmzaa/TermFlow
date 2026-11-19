import Foundation

// MARK: - 传输历史的日期分组（TF-FMTS Phase H）
//
// 纯函数，便于单测：输入按时间排好序的任务，输出「今天 / 昨天 / M月d日 / yyyy年M月d日」
// 分组。不改动任务顺序（调用方决定新→旧还是旧→新）。

enum TransferDateGrouping {

    struct Group: Identifiable, Equatable {
        let id: String
        let title: String
        let jobs: [TransferJob]

        static func == (lhs: Group, rhs: Group) -> Bool {
            lhs.id == rhs.id && lhs.jobs.map(\.id) == rhs.jobs.map(\.id)
        }
    }

    static func groups(_ jobs: [TransferJob],
                       now: Date = Date(),
                       calendar: Calendar = .current) -> [Group] {
        guard !jobs.isEmpty else { return [] }
        var order: [Date] = []
        var buckets: [Date: [TransferJob]] = [:]

        for job in jobs {
            let day = calendar.startOfDay(for: job.createdAt)
            if buckets[day] == nil { order.append(day) }
            buckets[day, default: []].append(job)
        }

        return order.map { day in
            Group(id: title(for: day, now: now, calendar: calendar),
                  title: title(for: day, now: now, calendar: calendar),
                  jobs: buckets[day] ?? [])
        }
    }

    /// 分组标题：今天 / 昨天 / 同年 M月d日 / 跨年 yyyy年M月d日
    static func title(for day: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        let today = calendar.startOfDay(for: now)
        if calendar.isDate(day, inSameDayAs: today) { return "今天" }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: today),
           calendar.isDate(day, inSameDayAs: yesterday) { return "昨天" }

        let components = calendar.dateComponents([.year, .month, .day], from: day)
        let currentYear = calendar.component(.year, from: today)
        let month = components.month ?? 1
        let date = components.day ?? 1
        if components.year == currentYear {
            return "\(month)月\(date)日"
        }
        return "\(components.year ?? 0)年\(month)月\(date)日"
    }
}
