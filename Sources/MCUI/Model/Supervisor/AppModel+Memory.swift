import Foundation
import MCProtocol

/// The memory view (spec §9, "Seeing and editing"): every note the host lists, filtered by
/// kind and scope here, edited inline, confirmed and deleted by id. Every request goes only
/// to a host that serves it (`ClientMessage.isServed(by:)`), and each once: a request waiting
/// for its answer is not sent again. A host without the list (`HostFeature.memoryView`) shows
/// the global notes the thread brought instead.
extension AppModel {
    // MARK: The list

    /// The notes the view lists, before its filters.
    public var memoryNotes: [MemoryNoteModel] {
        guard ClientMessage.openMemory.isServed(by: hostFeatures) else {
            let now = clock()
            return assistantCards.globalNotes.map { MemoryNoteModel($0, now: now) }
        }
        return supervisorPage.memory.notes
    }

    /// The notes the view lists, filtered.
    public var shownMemoryNotes: [MemoryNoteModel] {
        supervisorPage.memory.shown(memoryNotes)
    }

    /// Every note as Markdown ("Copy as Markdown"): each one, whatever the filters, no ids.
    public var memoryMarkdown: String {
        MemoryStore.markdown(memoryNotes)
    }

    /// A memory view appears: the host is asked for the list once.
    public func openMemory() {
        supervisorPage.memory.wanting += 1
        syncMemorySubscription()
    }

    /// The view went: with none left, the host stops sending.
    public func closeMemory() {
        let memory = supervisorPage.memory
        guard memory.wanting > 0 else { return }
        memory.wanting -= 1
        guard memory.wanting == 0 else { return }
        if memory.isOpenOnHost { _ = sendAssistant(.closeMemory) }
        memory.isOpenOnHost = false
        memory.reset()
    }

    /// Asks for the list when a view wants it and the link and host allow it (again after a
    /// reconnect or a later feature announcement).
    func syncMemorySubscription() {
        let memory = supervisorPage.memory
        guard memory.wanting > 0, !memory.isOpenOnHost, sendAssistant(.openMemory) else { return }
        memory.isOpenOnHost = true
    }

    /// The link went down: what waited is dropped; the list is asked for again when it is back.
    func memoryLinkLost() {
        supervisorPage.memory.isOpenOnHost = false
        supervisorPage.memory.dropPending()
        supervisorPage.memory.editor = nil
    }

    // MARK: Keys

    /// The list takes the keyboard (a click on a row, or ⌘K "Memory"), on `row` when given.
    public func takeMemory(row: UUID? = nil) {
        if let row { supervisorPage.memory.selection = row }
        supervisorPage.memory.hasKeyboard = true
    }

    public func leaveMemory() {
        supervisorPage.memory.hasKeyboard = false
        blurToken += 1
    }

    /// A key while the list has the keyboard. True when it was one of the list's keys.
    public func memoryKey(_ input: KeyInput) -> Bool {
        guard let intent = AssistantKeys.intent(for: input, in: .memory) else { return false }
        let rows = shownMemoryNotes
        let note = rows.first { $0.id == supervisorPage.memory.selection }
        switch intent {
        case .moveNext: supervisorPage.memory.move(by: 1, in: rows)
        case .movePrevious: supervisorPage.memory.move(by: -1, in: rows)
        case .openNote: note.map { $0.isStale ? confirmNote($0) : beginEditNote($0) }
        case .editNote: note.map(beginEditNote)
        case .deleteNote: note.map(deleteNote)
        default: leaveMemory()
        }
        return true
    }

    // MARK: Requests

    /// The user can change notes now: the link is up and the host takes note edits.
    public var canEditMemory: Bool {
        connection == .connected && ClientMessage.confirmNote(id: UUID()).isServed(by: hostFeatures)
    }

    /// Return on a note marked "check": the user vouches for it again, sent once.
    public func confirmNote(_ note: MemoryNoteModel) {
        let memory = supervisorPage.memory
        guard !memory.confirming.contains(note.id), memoryNotes.contains(note),
              sendAssistant(.confirmNote(id: note.id)) else { return }
        memory.confirming.insert(note.id)
    }

    /// `e`, or Return on a note that needs no check: its text in the field. A note drawn with
    /// something hidden or cut is not edited from its text.
    public func beginEditNote(_ note: MemoryNoteModel) {
        guard canEditMemory, note.intact, !supervisorPage.memory.saving.contains(note.id) else { return }
        supervisorPage.memory.editor = NoteEditor(noteId: note.id, text: note.text)
    }

    /// The field changed. A long paste is cut, long enough to be refused for its length, never
    /// longer, so the field never grows without bound.
    public func updateNoteEditor(_ text: String) {
        guard supervisorPage.memory.editor != nil else { return }
        supervisorPage.memory.editor?.text = Self.cut(text, bytes: SupervisorNoteLimits.maxBytes + 1)
    }

    /// The longest prefix of whole characters within `bytes` UTF-8 bytes.
    static func cut(_ text: String, bytes: Int) -> String {
        guard text.utf8.count > bytes else { return text }
        var used = 0
        return String(text.prefix { character in
            used += character.utf8.count
            return used <= bytes
        })
    }

    /// Escape in the field: the note stays as it was, the list has the keyboard again.
    public func cancelNoteEditor() {
        let id = supervisorPage.memory.editor?.noteId
        supervisorPage.memory.editor = nil
        takeMemory(row: id)
    }

    /// Return in the field: the new text, trimmed, 1 to 500 bytes, sent once; an unchanged
    /// text sends nothing. Anything else keeps the field open.
    public func commitNoteEditor() {
        let memory = supervisorPage.memory
        guard let editor = memory.editor else { return }
        let text = editor.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.utf8.count <= SupervisorNoteLimits.maxBytes else { return }
        memory.editor = nil
        if memoryNotes.first(where: { $0.id == editor.noteId })?.text != text, sendAssistant(.editNote(id: editor.noteId, text: text)) {
            memory.saving.insert(editor.noteId)
        }
        takeMemory(row: editor.noteId)
    }

    /// ⌫ on a note: hidden at once with an Undo toast; deleted, by its id, when the toast goes.
    public func deleteNote(_ note: MemoryNoteModel) {
        let memory = supervisorPage.memory
        guard canEditMemory, !memory.deleting.contains(note.id), !memory.hidden.contains(note.id) else { return }
        memory.hidden.insert(note.id)
        let rows = shownMemoryNotes
        memory.selection = rows.first?.id
        showUndoToast(
            Self.noteDeletedMessage,
            commit: { [weak self] in self?.sendNoteDeletion(note) },
            undo: { [weak self] in self?.supervisorPage.memory.hidden.remove(note.id) })
    }

    /// The toast went: the delete goes once, or the note comes back when the Studio is out of reach.
    func sendNoteDeletion(_ note: MemoryNoteModel) {
        let memory = supervisorPage.memory
        memory.hidden.remove(note.id)
        guard canEditMemory, !memory.deleting.contains(note.id) else { return showToast(.error, Self.noteNotDeletedMessage) }
        memory.deleting.insert(note.id)
        onSend(.deleteSupervisorNote(projectPath: note.scopePath, id: note.id))
    }

    static let noteDeletedMessage = "Note deleted"
    static let noteNotDeletedMessage = "Not connected to the Studio: the note was not deleted."

    /// The host refused a note request: the note may be acted on again.
    func memoryRequestRefused(_ subject: HostErrorSubject) {
        guard subject.answers(RequestName.editNote, RequestName.confirmNote, RequestName.deleteSupervisorNote),
              let id = subject.itemId.flatMap(UUID.init(uuidString:)) else { return }
        let memory = supervisorPage.memory
        memory.confirming.remove(id)
        memory.saving.remove(id)
        memory.deleting.remove(id)
    }
}
