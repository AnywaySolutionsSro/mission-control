import Foundation
import MCProtocol

/// A note the user saved for the open project, as its page lists it: one line, sanitized.
public struct ProjectNoteModel: Equatable, Sendable, Identifiable {
    public let id: UUID
    public let text: String

    /// Nil for a note with nothing left to show.
    init?(_ note: SupervisorNote) {
        let text = SupervisorText.line(note.text, maxLength: SupervisorNoteLimits.maxBytes)
        guard !text.isEmpty else { return nil }
        id = note.id
        self.text = text
    }

    /// What the host compares to find a note already saved: whitespace runs as one space,
    /// trimmed, lower-cased (`SupervisorNotesStore.add`).
    static func key(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased()
    }
}

/// Why a note can't be saved on this page now.
public enum NoteSaveBlock: Equatable, Sendable {
    /// This page sent the same note and the host has not answered yet.
    case saving
    /// The same note is saved already.
    case saved
    /// The project has `SupervisorNoteLimits.maxNotes` notes.
    case full

    /// What a card or the notes list says instead of its Save.
    public var label: String {
        switch self {
        case .saving: "Saving…"
        case .saved: "Saved"
        case .full: "\(SupervisorNoteLimits.maxNotes) notes is the limit"
        }
    }
}

extension ProjectPageStore {
    /// Why `text` can't be saved now, by the notes the host last sent and those this page is
    /// saving; nil when it can.
    public func noteBlock(_ text: String) -> NoteSaveBlock? {
        let key = ProjectNoteModel.key(text)
        if notes.contains(where: { ProjectNoteModel.key($0.text) == key }) {
            return .saved
        }
        if savingNotes.contains(key) {
            return .saving
        }
        return noteCount >= SupervisorNoteLimits.maxNotes ? .full : nil
    }

    func noteProposal(_ messageId: UUID) -> NoteProposalModel? {
        thread.first { $0.id == messageId }?.actions.note
    }
}

/// The project's notes (spec §10.3): the user adds them from the page's list or saves a
/// "Proposed note" card, and deletes them from the list. Both ask the host
/// (`addSupervisorNote`, `deleteSupervisorNote`); the list shows only what the host's next
/// `projectState` holds, never a guess.
extension AppModel {
    /// "Save note" on a proposed note: sends the card's text, as drawn, for the page's project.
    /// Nothing for a global note (this build saves project notes only), a text a sanitizer
    /// limit changed, or one the page says is saved already or does not fit.
    public func saveProposedNote(messageId: UUID) {
        guard let page = projectPage, let proposal = page.noteProposal(messageId), canSaveNote(proposal, on: page) else { return }
        page.markSaving(proposal.text)
        sendAddNote(proposal.text, on: page)
    }

    /// Connected, a project note drawn whole, and nothing on the page blocks it.
    func canSaveNote(_ proposal: NoteProposalModel, on page: ProjectPageStore) -> Bool {
        connection == .connected && !proposal.isGlobal && proposal.intact && proposal.projectPath == page.projectPath
            && page.noteBlock(proposal.text) == nil
    }

    /// The notes list's field: the same request as a card, with the user's text trimmed.
    public func addNote(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let page = projectPage, canAddNote(trimmed, on: page) else { return }
        page.markSaving(trimmed)
        sendAddNote(trimmed, on: page)
    }

    /// Sends `text` as a note of `page`'s project, signed for a host that checks it; a
    /// declined confirmation lets the note be sent again.
    func sendAddNote(_ text: String, on page: ProjectPageStore) {
        let path = page.projectPath
        sendNoteChange(.addNote(projectPath: path, text: text), reason: Self.noteAddReason, declined: { page.noteSaveFailed(path: nil) }) { proof in
            .addSupervisorNote(projectPath: path, text: text, proof: proof)
        }
    }

    /// Connected, not empty, within `SupervisorNoteLimits.maxBytes`, and not blocked.
    func canAddNote(_ trimmed: String, on page: ProjectPageStore) -> Bool {
        connection == .connected && !trimmed.isEmpty && trimmed.utf8.count <= SupervisorNoteLimits.maxBytes
            && page.noteBlock(trimmed) == nil
    }

    /// Deletes a note the page lists. The list keeps it until the host's state drops it.
    public func deleteNote(_ id: UUID) {
        guard connection == .connected, let page = projectPage, page.notes.contains(where: { $0.id == id }) else { return }
        let path = page.projectPath
        sendNoteChange(.deleteNote(projectPath: path, id: id), reason: Self.noteDeleteReason) { proof in
            .deleteSupervisorNote(projectPath: path, id: id, proof: proof)
        }
    }
}
