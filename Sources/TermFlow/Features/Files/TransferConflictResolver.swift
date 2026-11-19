import Foundation

// MARK: - 文件冲突处理（TF-FMTS Phase D）
//
// 纯逻辑：给定「要传的名字」与「目标已存在的名字」，按策略产出每个文件的动作。
// UI 只负责弹窗选策略，实际改名/跳过都在这里决定，便于单测。

enum TransferConflictPolicy: String, CaseIterable, Identifiable {
    case overwrite = "覆盖"
    case skip = "跳过"
    case rename = "重命名"
    case cancel = "取消"

    var id: String { rawValue }

    var help: String {
        switch self {
        case .overwrite: return "用新文件替换目标同名文件"
        case .skip: return "保留目标文件，不传输同名项"
        case .rename: return "自动改名为「名称 (2).扩展名」后传输"
        case .cancel: return "本次不传输任何文件"
        }
    }
}

enum TransferConflictResolver {

    enum Action: Equatable {
        /// 传输，并使用给定目标名
        case transfer(name: String)
        /// 跳过（目标已有同名文件且策略为跳过）
        case skip(name: String)
    }

    struct Plan: Equatable {
        var actions: [Action]
        /// 发生冲突的名字（供 UI 提示）
        var conflicts: [String]

        var transferCount: Int {
            actions.filter { if case .transfer = $0 { return true } else { return false } }.count
        }
        var skipCount: Int { actions.count - transferCount }
        var isNoop: Bool { transferCount == 0 }
    }

    /// 计算计划。`existing` 需包含目标目录当前所有名字；重命名会同时避开
    /// `existing` 与本批次内已占用的名字。
    static func plan(sourceNames: [String],
                     existing: Set<String>,
                     policy: TransferConflictPolicy) -> Plan {
        var taken = existing
        var actions: [Action] = []
        var conflicts: [String] = []

        for raw in sourceNames {
            let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { continue }
            let hasConflict = existing.contains(name)
            if hasConflict { conflicts.append(name) }

            guard hasConflict else {
                taken.insert(name)
                actions.append(.transfer(name: name))
                continue
            }

            switch policy {
            case .overwrite:
                actions.append(.transfer(name: name))
            case .skip:
                actions.append(.skip(name: name))
            case .rename:
                let renamed = uniqueName(for: name, taken: taken)
                taken.insert(renamed)
                actions.append(.transfer(name: renamed))
            case .cancel:
                actions.append(.skip(name: name))
            }
        }
        return Plan(actions: actions, conflicts: conflicts)
    }

    /// "报告.pdf" → "报告 (2).pdf" → "报告 (3).pdf" …
    static func uniqueName(for name: String, taken: Set<String>) -> String {
        let url = URL(fileURLWithPath: name)
        let ext = url.pathExtension
        let base = ext.isEmpty ? name : String(name.dropLast(ext.count + 1))
        var index = 2
        while true {
            let candidate = ext.isEmpty ? "\(base) (\(index))" : "\(base) (\(index)).\(ext)"
            if !taken.contains(candidate) { return candidate }
            index += 1
            if index > 9_999 { return candidate }   // 防御性上限，避免异常目录卡死
        }
    }
}
