import Foundation
import Combine

/// 笔记库（TF-OPS-01 Phase 6）：Markdown 正文 + 分组 + 主机关联。
@MainActor
final class NotesStore: ObservableObject {

    @Published private(set) var notes: [OpsNote] = []
    /// 笔记 → 标签（随 reload 一次取回，列表渲染不再逐行查询）。
    @Published private(set) var tagsByNote: [UUID: [String]] = [:]
    /// 全部标签（去重排序），标签筛选栏使用。
    @Published private(set) var allTags: [String] = []
    @Published var lastError: String?

    private let repository: WorkbenchRepository

    init(repository: WorkbenchRepository) {
        self.repository = repository
        reload()
    }

    func reload() {
        do {
            notes = try repository.notes()
            tagsByNote = try repository.noteTagMap()
            allTags = try repository.allNoteTags()
        } catch {
            lastError = "加载笔记失败：\(error.localizedDescription)"
        }
    }

    func search(_ query: String) -> [OpsNote] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return notes }
        return (try? repository.notes(matching: trimmed)) ?? []
    }

    @discardableResult
    func create(group: String = "") throws -> OpsNote {
        var note = OpsNote()
        note.group = group
        note.updatedAt = Date()
        try repository.upsert(note)
        reload()
        return note
    }

    func save(_ note: OpsNote) throws {
        var value = note
        value.updatedAt = Date()
        try repository.upsert(value)
        reload()
    }

    func delete(id: UUID) throws {
        try repository.deleteNote(id: id)
        reload()
    }

    func linkedHosts(noteID: UUID) -> [UUID] {
        (try? repository.noteHosts(noteID: noteID)) ?? []
    }

    func setLinkedHosts(noteID: UUID, sessionIDs: [UUID]) throws {
        try repository.setNoteHosts(noteID: noteID, sessionIDs: sessionIDs)
    }

    /// 某主机（SessionConfig.id）关联的全部笔记（会话内工具入口使用）。
    func notes(linkedTo sessionID: UUID) -> [OpsNote] {
        guard let ids = try? repository.noteIDs(forHostID: sessionID) else { return [] }
        let allowed = Set(ids)
        return notes.filter { allowed.contains($0.id) }
    }

    /// 把一篇笔记关联到主机（已关联则幂等）。
    func link(noteID: UUID, to sessionID: UUID) throws {
        var hosts = (try? repository.noteHosts(noteID: noteID)) ?? []
        guard !hosts.contains(sessionID) else { return }
        hosts.append(sessionID)
        try repository.setNoteHosts(noteID: noteID, sessionIDs: hosts)
        objectWillChange.send()
    }

    func unlink(noteID: UUID, from sessionID: UUID) throws {
        guard var hosts = try? repository.noteHosts(noteID: noteID) else { return }
        hosts.removeAll { $0 == sessionID }
        try repository.setNoteHosts(noteID: noteID, sessionIDs: hosts)
        objectWillChange.send()
    }

    // MARK: - 标签（TF-OPS-WORKBENCH-02 §8.3）

    func tags(noteID: UUID) -> [String] {
        tagsByNote[noteID] ?? []
    }

    func setTags(noteID: UUID, tags: [String]) throws {
        try repository.setTags(noteID: noteID, tags: tags)
        tagsByNote = try repository.noteTagMap()
        allTags = try repository.allNoteTags()
    }

    /// 按标签筛选（任一命中）；空标签集返回全部。
    func notes(taggedAnyOf tags: [String]) -> [OpsNote] {
        let normalized = tags.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard !normalized.isEmpty else { return notes }
        return notes.filter { note in
            let noteTags = Set(self.tags(noteID: note.id))
            return normalized.contains { noteTags.contains($0) }
        }
    }
}
