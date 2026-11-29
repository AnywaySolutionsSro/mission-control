import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// The per-project notes table: made on first use, normalized and bounded text, a cap per
/// project, duplicates refused, notes kept apart by project.
@Suite struct SupervisorNotesStoreTests {
    let store: Store
    let notes: SupervisorNotesStore
    let id = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    init() throws {
        store = try Store(path: ":memory:")
        notes = SupervisorNotesStore(store: store)
    }

    @Test func theTableIsMadeOnFirstUseAndAgainHarmlessly() throws {
        #expect(try SupervisorNotesStore(store: store).notes(projectPath: "/p").isEmpty)
        #expect(try SupervisorNotesStore(store: store).notes(projectPath: "/p").isEmpty)
        let tables = try store.rawDatabase.query(
            "SELECT name FROM sqlite_master WHERE name LIKE 'supervisor_notes%' ORDER BY name") { try $0.text(0) }
        #expect(tables == ["supervisor_notes", "supervisor_notes_project"])
    }

    @Test func aNoteIsNormalizedBeforeItIsStored() throws {
        let note = try notes.add("  We release\non Fridays\u{202E} ", projectPath: "/p", id: id, at: t0)
        #expect(note.text == "We release on Fridays")
        #expect(note == SupervisorNote(id: id, projectPath: "/p", text: "We release on Fridays", createdAt: t0))
        #expect(try notes.notes(projectPath: "/p") == [note])
    }

    @Test func controlCharactersGoAndEmojiAndCombiningMarksStay() throws {
        let note = try notes.add("-\u{1B}[2J ship\u{0}\tit 🚀 e\u{301}", projectPath: "/p", id: id, at: t0)
        #expect(note.text == "-[2J ship it 🚀 e\u{301}")
    }

    @Test func aLongNoteIsCutTo500BytesAndShowsItWasCut() throws {
        let note = try notes.add(String(repeating: "é", count: 400), projectPath: "/p", id: id, at: t0)
        #expect(note.text.utf8.count <= SupervisorNoteLimits.maxBytes)
        #expect(note.text.hasSuffix(SupervisorText.ellipsis))
        #expect(note.text.hasPrefix(String(repeating: "é", count: 200)))
        let emoji = try notes.add(String(repeating: "👍🏽", count: 100), projectPath: "/p", id: UUID(), at: t0)
        #expect(emoji.text.utf8.count <= SupervisorNoteLimits.maxBytes)
        #expect(emoji.text.dropLast().allSatisfy { $0 == "👍🏽" })
    }

    @Test func anEmptyNoteIsRefused() throws {
        for text in ["", "   \n\t ", "\u{200B}\u{202E}\u{0}"] {
            #expect(throws: SupervisorNotesStore.Failure.empty) {
                try notes.add(text, projectPath: "/p", id: UUID(), at: t0)
            }
        }
        #expect(try notes.notes(projectPath: "/p").isEmpty)
    }

    @Test func theTwentyFirstNoteIsRefused() throws {
        for index in 1...SupervisorNoteLimits.maxNotes {
            _ = try notes.add("n\(index)", projectPath: "/p", id: UUID(), at: t0.addingTimeInterval(Double(index)))
        }
        #expect(throws: SupervisorNotesStore.Failure.full) {
            try notes.add("n21", projectPath: "/p", id: UUID(), at: t0)
        }
        let kept = try notes.notes(projectPath: "/p")
        #expect(kept.map(\.text) == (1...20).map { "n\($0)" })
        // Another project has its own twenty.
        #expect(try notes.add("n21", projectPath: "/q", id: UUID(), at: t0).text == "n21")
    }

    @Test func aDuplicateIsRefusedWithoutCase() throws {
        _ = try notes.add("We release on Fridays", projectPath: "/p", id: id, at: t0)
        #expect(throws: SupervisorNotesStore.Failure.duplicate) {
            try notes.add("we RELEASE on fridays", projectPath: "/p", id: UUID(), at: t0)
        }
        #expect(throws: SupervisorNotesStore.Failure.duplicate) {
            try notes.add("  We release\non   Fridays ", projectPath: "/p", id: UUID(), at: t0)
        }
        #expect(try notes.notes(projectPath: "/p").count == 1)
        #expect(try notes.add("we RELEASE on fridays", projectPath: "/other", id: UUID(), at: t0).projectPath == "/other")
    }

    @Test func aReusedIdIsAStoreFailureNotASecondNote() throws {
        _ = try notes.add("first", projectPath: "/p", id: id, at: t0)
        #expect(throws: StoreError.self) { try notes.add("second", projectPath: "/p", id: id, at: t0) }
        #expect(try notes.notes(projectPath: "/p").map(\.text) == ["first"])
    }

    @Test func notesBelongToTheirProject() throws {
        _ = try notes.add("We release on Fridays", projectPath: "/p", id: id, at: t0)
        #expect(try notes.notes(projectPath: "/other").isEmpty)
        #expect(try notes.delete(id, projectPath: "/other") == false)
        #expect(try notes.notes(projectPath: "/p").count == 1)
        #expect(try notes.delete(id, projectPath: "/p") == true)
        #expect(try notes.delete(id, projectPath: "/p") == false)
        #expect(try notes.notes(projectPath: "/p").isEmpty)
    }

    @Test func notesComeOldestFirst() throws {
        _ = try notes.add("later", projectPath: "/p", id: UUID(), at: t0.addingTimeInterval(60))
        _ = try notes.add("earlier", projectPath: "/p", id: UUID(), at: t0)
        _ = try notes.add("same time, added last", projectPath: "/p", id: UUID(), at: t0.addingTimeInterval(60))
        #expect(try notes.notes(projectPath: "/p").map(\.text) == ["earlier", "later", "same time, added last"])
    }

    @Test func aDamagedTableIsReadBoundedAndUnreadableRowsAreLeftOut() throws {
        _ = try notes.notes(projectPath: "/p")
        let huge = String(repeating: "x", count: 1 << 20) + "\u{202E}"
        for index in 0..<30 {
            try insertRaw(id: UUID().uuidString, text: index == 0 ? huge : "row \(index)", at: Double(index))
        }
        try insertRaw(id: "not-a-uuid", text: "forged", at: -1)
        try insertRaw(id: UUID().uuidString, text: " \u{200B}\u{202E} ", at: -2)
        let read = try notes.notes(projectPath: "/p")
        #expect(read.count == SupervisorNoteLimits.maxNotes - 2)
        #expect(read.allSatisfy { !$0.text.isEmpty && $0.projectPath == "/p" })
        #expect(read.first?.text.utf8.count ?? 0 <= SupervisorNoteLimits.maxBytes)
        #expect(read.first?.text.hasSuffix(SupervisorText.ellipsis) == true)
        #expect(!read.contains { $0.text == "forged" })
        // A table already over the cap takes no more.
        #expect(throws: SupervisorNotesStore.Failure.full) { try notes.add("new", projectPath: "/p", id: UUID(), at: t0) }
    }

    @Test func aSchemaThatCannotBeMadeThrows() throws {
        try store.rawDatabase.execute("CREATE VIEW supervisor_notes AS SELECT 1 AS id")
        #expect(throws: StoreError.self) { try notes.notes(projectPath: "/p") }
        #expect(throws: StoreError.self) { try notes.add("x", projectPath: "/p", id: id, at: t0) }
        #expect(throws: StoreError.self) { try notes.delete(id, projectPath: "/p") }
    }

    @Test func normalizedIsOneTrimmedBoundedLine() {
        #expect(SupervisorNotesStore.normalized("\r\n a \r\n\r\n b\u{2028}c ") == "a bc")
        #expect(SupervisorNotesStore.normalized(String(repeating: "ab ", count: 400)).utf8.count <= 500)
        #expect(SupervisorNotesStore.normalized("../../etc") == "../../etc")
    }

    private func insertRaw(id: String, text: String, at: Double) throws {
        try store.rawDatabase.execute(
            "INSERT INTO supervisor_notes (id, project_path, text, created_at) VALUES (?, '/p', ?, ?)",
            [.text(id), .text(text), .real(at)])
    }
}
