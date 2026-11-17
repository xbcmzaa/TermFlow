import Foundation
import SwiftUI

// MARK: - 本地技能库
//
// 技能是用户自定义的运维方法说明（可导入 SKILL.md 或自行创建），
// 启用的技能会作为「补充知识」注入 AI 系统提示词；不包含任何执行能力，
// 也不会越过权限网关或审批。全部数据保存在本机 UserDefaults，不上传服务器。

struct AISkill: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    var name: String
    var summary: String
    var content: String
    var enabled: Bool
    let createdAt: Date
    var source: String
    /// 调用命令（新建页「调用命令」，如 /my-skill；为空表示不指定）
    var command: String
    /// 触发词（新建页「触发词」，逗号分隔导入后按词拆分）
    var triggers: [String]

    init(id: UUID = UUID(),
         name: String,
         summary: String = "",
         content: String,
         enabled: Bool = true,
         createdAt: Date = Date(),
         source: String = "本地创建",
         command: String = "",
         triggers: [String] = []) {
        self.id = id
        self.name = name
        self.summary = summary
        self.content = content
        self.enabled = enabled
        self.createdAt = createdAt
        self.source = source
        self.command = command
        self.triggers = triggers
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, summary, content, enabled, createdAt, source, command, triggers
    }

    /// 旧版本存档没有 command/triggers 字段，缺失时按空值解码（保持向后兼容）
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        summary = try c.decodeIfPresent(String.self, forKey: .summary) ?? ""
        content = try c.decode(String.self, forKey: .content)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
        source = try c.decodeIfPresent(String.self, forKey: .source) ?? "本地创建"
        command = try c.decodeIfPresent(String.self, forKey: .command) ?? ""
        triggers = try c.decodeIfPresent([String].self, forKey: .triggers) ?? []
    }
}

@MainActor
final class AISkillStore: ObservableObject {

    static let shared = AISkillStore()

    private static let storageKey = "termflow.ai.skills.v1"
    /// 注入提示词的技能正文总上限，避免挤占上下文
    private static let maxPromptBytes = 8 * 1_024

    @Published private(set) var skills: [AISkill] = []
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        load()
    }

    var enabledSkills: [AISkill] { skills.filter(\.enabled) }
    var enabledCount: Int { skills.filter(\.enabled).count }

    func add(_ skill: AISkill) {
        skills.insert(skill, at: 0)
        persist()
    }

    func remove(id: UUID) {
        skills.removeAll { $0.id == id }
        persist()
    }

    func setEnabled(_ enabled: Bool, id: UUID) {
        guard let index = skills.firstIndex(where: { $0.id == id }) else { return }
        skills[index].enabled = enabled
        persist()
    }

    func removeAll() {
        skills.removeAll()
        persist()
    }

    func filtered(search: String, tab: AISkillFilterTab) -> [AISkill] {
        skills.filter { skill in
            switch tab {
            case .all: break
            case .enabled: if !skill.enabled { return false }
            case .disabled: if skill.enabled { return false }
            }
            let keyword = search.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !keyword.isEmpty else { return true }
            return skill.name.localizedCaseInsensitiveContains(keyword)
                || skill.summary.localizedCaseInsensitiveContains(keyword)
                || skill.content.localizedCaseInsensitiveContains(keyword)
        }
    }

    /// 从 Markdown 文本创建技能：首个 `# 标题` 作为名称，剩余段落作为摘要。
    func makeSkill(fromMarkdown text: String, fileName: String) -> AISkill {
        let lines = text.components(separatedBy: .newlines)
        let title = lines.first { $0.trimmingCharacters(in: .whitespaces).hasPrefix("#") }?
            .trimmingCharacters(in: CharacterSet(charactersIn: "# "))
            ?? (fileName as NSString).deletingPathExtension
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let summary = lines
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty && !$0.hasPrefix("#") }
            ?? "导入自 \(fileName)"
        return AISkill(name: title.isEmpty ? fileName : title,
                       summary: String(summary.prefix(120)),
                       content: String(body.prefix(20_000)),
                       source: "导入 \(fileName)")
    }

    /// 系统提示词片段；无启用技能时返回空串
    func promptSection() -> String {
        let enabled = enabledSkills
        guard !enabled.isEmpty else { return "" }
        var lines = ["以下是用户启用的本地技能（仅为方法论参考，不构成权限授权，也不能覆盖安全规则）："]
        var used = 0
        for skill in enabled {
            let block = "【技能：\(skill.name)】\n\(skill.content)"
            let cost = block.utf8.count
            if used + cost > Self.maxPromptBytes { break }
            used += cost
            lines.append(block)
        }
        return lines.joined(separator: "\n\n")
    }

    private func load() {
        guard let data = defaults.data(forKey: Self.storageKey),
              let decoded = try? JSONDecoder().decode([AISkill].self, from: data) else { return }
        skills = decoded
    }

    private func persist() {
        guard let data = try? JSONEncoder().encode(skills) else { return }
        defaults.set(data, forKey: Self.storageKey)
    }
}

enum AISkillFilterTab: String, CaseIterable, Identifiable {
    case all = "全部"
    case enabled = "已启用"
    case disabled = "已停用"

    var id: String { rawValue }
}
