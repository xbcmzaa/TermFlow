import Foundation
import Combine

/// 笔记库（TF-OPS-01 Phase 6）：Markdown 正文 + 分组 + 主机关联。
@MainActor
final class NotesStore: ObservableObject {

    @Published private(set) var notes: [OpsNote] = []
    @Published var lastError: String?

    private let repository: WorkbenchRepository

    init(repository: WorkbenchRepository) {
        self.repository = repository
        reload()
    }

    func reload() {
        do {
            notes = try repository.notes()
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
}
