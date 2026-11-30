import Foundation
import MCProtocol

/// The user's notes beyond adding and deleting them (S8): editing and confirming a note by
/// id, project or global, the global notes on the panel, and a proposed note or retirement
/// carried out by id. Editing and confirming are the user's own requests and need no
/// proposal (spec §9). After each change the note's clients get it: the project page's
/// `projectState`, or the panel's `globalNotes`.
extension SupervisorService {
    /// The user's new text for a note: cleaned and checked like a new note's, the note
    /// confirmed with it (`SupervisorNotesStore.replace`).
    func editNote(_ id: UUID, text: String) -> [ServerMessage] {
        guard text.utf8.count <= SupervisorNoteLimits.maxBytes else { return [.error(Self.longNoteRefusal)] }
        return changeNote { notes in try notes.replace(id, with: text, at: clock()).projectPath }
    }

    /// The user vouches for a note again: it is no longer "unconfirmed since …".
    func confirmNote(_ id: UUID) -> [ServerMessage] {
        changeNote { notes in
            guard let scope = try notes.scope(of: id), try notes.confirm(id, at: clock()) else {
                throw SupervisorNotesStore.MemoryFailure.unknownNote
            }
            return scope
        }
    }

    /// Runs `change`, which returns the scope of the note it changed, then pushes that scope's
    /// notes. A refusal is answered with its reason.
    private func changeNote(_ change: (SupervisorNotesStore) throws -> String) -> [ServerMessage] {
        do {
            pushNotes(of: try change(SupervisorNotesStore(store: sessions)))
            return []
        } catch let failure as SupervisorNotesStore.Failure {
            return [.error(Self.message(for: failure))]
        } catch let failure as SupervisorNotesStore.MemoryFailure {
            return [.error(Self.message(for: failure))]
        } catch {
            log("supervisor: cannot change a note: \(error)")
            return [.error(HostErrorText.storeFailure)]
        }
    }

    /// Sends a scope's notes to the clients that show them: the panel's for the global notes,
    /// else the project page's state; and every note to the memory view's. Every writer of a
    /// note ends here. False when a project's state cannot be read.
    @discardableResult
    func pushNotes(of scope: String) -> Bool {
        schedulePushMemory()
        if scope == SupervisorNotesStore.globalScope {
            broadcast(.globalNotes(memoryNotes(projectPath: scope)), to: Self.globalKey)
            return true
        }
        return pushState(scope)
    }

    /// The global notes for a client opening the panel; nothing when there are none.
    func globalNotesReply() -> [ServerMessage] {
        let notes = memoryNotes(projectPath: SupervisorNotesStore.globalScope)
        return notes.isEmpty ? [] : [.globalNotes(notes)]
    }

    // MARK: - Proposed notes

    /// Saves a proposed note with its kind, reason and scope (`scope`: a project's path or
    /// `globalScope`), noting the message it came from.
    func saveProposedNote(
        _ text: String, kind: MemoryKind, reason: String?, scope: String, _ record: ProposalStore.Record
    ) async -> [ServerMessage] {
        if scope != SupervisorNotesStore.globalScope, await project(scope) == nil { return [.error(HostErrorText.unknownProject)] }
        return carryOut(record) { notes in
            _ = try notes.add(
                text, kind: kind, reason: reason, scope: scope, source: record.proposal.messageId, id: UUID(), at: clock())
            return scope
        }
    }

    /// Deletes the note, or replaces its text, as the retirement proposed. The note must still
    /// be saved, in the proposal's project or the global notes; otherwise the proposal is stale.
    func retireNote(_ noteId: UUID, replacement: String?, _ record: ProposalStore.Record) -> [ServerMessage] {
        carryOut(record) { notes in
            guard let scope = try notes.scope(of: noteId),
                  scope == record.thread || scope == SupervisorNotesStore.globalScope
            else {
                settle(record, to: .stale)
                throw SupervisorNotesStore.MemoryFailure.unknownNote
            }
            if let replacement {
                _ = try notes.replace(noteId, with: replacement, at: clock())
            } else {
                _ = try notes.delete(noteId, projectPath: scope)
            }
            return scope
        }
    }

    /// Reads the record again (it must still be open), runs `change`, marks the record done and
    /// pushes the notes of the scope `change` returns.
    private func carryOut(_ record: ProposalStore.Record, _ change: (SupervisorNotesStore) throws -> String) -> [ServerMessage] {
        let current: ProposalStore.Record
        switch openRecord(record.proposal.id) {
        case .failure(let refusal): return [.error(refusal.reason)]
        case .success(let found): current = found
        }
        let replies = changeNote(change)
        if replies.isEmpty { settle(current, to: .done) }
        return replies
    }
}

extension SupervisorNotesStore {
    /// The scope of the note with that id: its project's path, or `globalScope`; nil when no
    /// note has that id.
    func scope(of id: UUID) throws -> String? {
        // Reading the global notes first makes the table and its columns exist.
        _ = try memory(projectPath: Self.globalScope)
        return try store.withDatabase { db in
            try db.query("SELECT project_path FROM supervisor_notes WHERE id = ?", [.text(id.uuidString)]) { try $0.text(0) }
        }.first
    }
}
