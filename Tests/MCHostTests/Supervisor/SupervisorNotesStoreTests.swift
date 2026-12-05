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
        try insertRaw(id: "not-a-uuid", text: "forged", at: 0.5)
        try insertRaw(id: UUID().uuidString, text: " \u{200B}\u{202E} ", at: 0.25)
        let read = try notes.notes(projectPath: "/p")
        #expect(read.count == SupervisorNoteLimits.maxNotes - 2)
        #expect(read.allSatisfy { !$0.text.isEmpty && $0.projectPath == "/p" })
        #expect(read.first?.text.utf8.count ?? 0 <= SupervisorNoteLimits.maxBytes)
        #expect(read.first?.text.hasSuffix(SupervisorText.ellipsis) == true)
        #expect(!read.contains { $0.text == "forged" })
        // A table already over the cap takes no more.
        #expect(throws: SupervisorNotesStore.Failure.full) { try notes.add("new", projectPath: "/p", id: UUID(), at: t0) }
    }

    @Test func rowsWithATimeThatIsNotFiniteOrOutOfRangeAreLeftOut() throws {
        _ = try notes.notes(projectPath: "/p")
        for (index, at) in [Double.infinity, -Double.infinity, -1, 1e300, 1_800_000_000].enumerated() {
            try insertRaw(id: UUID().uuidString, text: "row \(index)", at: at)
        }
        #expect(try notes.notes(projectPath: "/p").map(\.text) == ["row 4"])
        for at in [Date(timeIntervalSince1970: .infinity), Date(timeIntervalSince1970: -1), .distantFuture.addingTimeInterval(1)] {
            #expect(throws: StoreError.self) { try notes.add("later", projectPath: "/p", id: UUID(), at: at) }
        }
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

    @Test func aRowThatDoesNotReadIsLeftOutAndANoteOutsideTheValidTimesCannotBeReplaced() throws {
        _ = try notes.add("Ship on Fridays", projectPath: "/p", id: id, at: t0)
        _ = try notes.memory(projectPath: "/p")
        try store.rawDatabase.execute(
            "INSERT INTO supervisor_notes (id, project_path, text, created_at) VALUES ('not-a-uuid', '/p', 'Bad id', ?)",
            [.real(t0.timeIntervalSince1970)])
        #expect(try notes.memory(projectPath: "/p").map(\.id) == [id])
        try store.rawDatabase.execute("UPDATE supervisor_notes SET created_at = -5 WHERE id = ?", [.text(id.uuidString)])
        #expect(throws: SupervisorNotesStore.MemoryFailure.unknownNote) { try notes.replace(id, with: "Ship on Mondays", at: t0) }
        let text = try store.rawDatabase.query("SELECT text FROM supervisor_notes WHERE id = ?", [.text(id.uuidString)]) { try $0.text(0) }
        #expect(text == ["Ship on Fridays"])
    }
}

/// The notes block of a run's prompt: at most 4 KiB of notes, the oldest left out first.
@Suite struct SupervisorNotesPromptTests {
    let fence = UntrustedFence(nonce: "zq9zq9")

    func note(_ text: String, _ index: Int) -> SupervisorNote {
        SupervisorNote(id: UUID(), projectPath: "/p", text: text, createdAt: Date(timeIntervalSince1970: Double(index)))
    }

    /// The text inside the fence: everything after the section's title, before the close.
    func body(_ block: String) throws -> String {
        let inside = try #require(block.components(separatedBy: "source: notes the user saved\nThis project's notes:\n").last)
        return try #require(inside.components(separatedBy: "\n" + fence.close).first)
    }

    /// The notes part of a project thread whose only notes are `notes`.
    func part(_ notes: [SupervisorNote]) async -> String? {
        await MemoryPrompt.part(
            thread: "/p", notes: { $0 == nil ? [] : notes }, now: Date(timeIntervalSince1970: 0), fence: fence)
    }

    @Test(.timeLimit(.minutes(1))) func notesThatFitAreAllGivenWithNoNotice() async throws {
        let notes = (0..<7).map { note(String(repeating: "a", count: 490) + "\($0)", $0) }
        let body = try body(try #require(await part(notes)))
        #expect(body.utf8.count <= SupervisorPrompts.maxNotesBytes)
        #expect(body.components(separatedBy: "\n").count == 7)
        #expect(!body.contains("left out"))
    }

    @Test(.timeLimit(.minutes(1))) func overFourKiBTheOldestNotesAreLeftOutAndTheBlockSaysSo() async throws {
        let notes = (0..<20).map { note("note \($0) " + String(repeating: "é", count: 240), $0) }
        let body = try body(try #require(await part(notes)))
        #expect(body.utf8.count <= SupervisorPrompts.maxNotesBytes)
        let lines = body.components(separatedBy: "\n")
        let kept = lines.count - 1
        #expect(lines.first == "(\(20 - kept) older notes left out: the notes in a prompt take at most 4 KiB)")
        #expect(kept == 7)
        // The newest are kept, oldest first.
        #expect(lines.dropFirst().map { $0.split(separator: " ")[3] } == (13..<20).map { Substring("\($0)") })
    }
}
