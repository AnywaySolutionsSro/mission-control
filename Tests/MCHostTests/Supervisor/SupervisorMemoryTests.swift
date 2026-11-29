import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// Memory kinds, the global scope and ageing on top of the notes table: the added columns, a
/// kind, reason and scope per note, confirming and replacing, staleness, the state and secret
/// refusals, and the notes part of a thread's prompt.
@Suite struct SupervisorMemoryTests {
    let store: Store
    let notes: SupervisorNotesStore
    let id = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
    let source = UUID(uuidString: "00000000-0000-0000-0000-0000000000aa")!
    /// 2026-08-30T12:00:00Z.
    let t0 = Date(timeIntervalSince1970: 1_788_091_200)
    let day: TimeInterval = 86_400

    init() throws {
        store = try Store(path: ":memory:")
        notes = SupervisorNotesStore(store: store)
    }

    func addGlobal(_ count: Int) throws {
        for index in 1...count {
            _ = try notes.add(
                "global \(index)", kind: .preference, reason: nil, scope: SupervisorNotesStore.globalScope, source: nil,
                id: UUID(), at: t0.addingTimeInterval(Double(index)))
        }
    }

    func note(saved: Date = .distantPast, confirmed: Date?) -> SupervisorNote {
        SupervisorNote(
            id: id, projectPath: "/p", text: "We release on Fridays", createdAt: saved, kind: .fact, scope: .project,
            confirmedAt: confirmed)
    }

    func columns() throws -> [String] {
        try store.rawDatabase.query("PRAGMA table_info(supervisor_notes)") { try $0.text(1) }
    }

    // MARK: - Columns and kinds

    @Test func aNoteMadeBeforeKindsReadsAsAFact() throws {
        _ = try notes.add("We release on Fridays", projectPath: "/p", id: id, at: t0)
        let read = try notes.memory(projectPath: "/p")
        #expect(read.count == 1)
        #expect(read[0].kind == .fact)
        #expect(read[0].scope == .project)
        #expect(read[0].reason == nil)
        #expect(read[0].createdAt == t0)
        #expect(read[0].confirmedAt == nil)
    }

    @Test func addingTheColumnsTwiceIsHarmless() throws {
        _ = try notes.notes(projectPath: "/p")
        #expect(try columns() == ["id", "project_path", "text", "created_at"])
        _ = try notes.memory(projectPath: "/p")
        _ = try notes.memory(projectPath: "/p")
        _ = try SupervisorNotesStore(store: store).memory(projectPath: "/q")
        #expect(try columns() == ["id", "project_path", "text", "created_at", "kind", "scope", "reason", "source_message", "confirmed_at"])
    }

    @Test func theColumnsAreCheckedOncePerStore() throws {
        _ = try notes.memory(projectPath: "/p")
        try store.rawDatabase.execute("ALTER TABLE supervisor_notes DROP COLUMN confirmed_at")
        // No second check: the read fails rather than adding the column again.
        #expect(throws: (any Error).self) { try notes.memory(projectPath: "/p") }
        // Another store is checked on its own.
        let fresh = try Store(path: ":memory:")
        #expect(try SupervisorNotesStore(store: fresh).memory(projectPath: "/p").isEmpty)
    }

    @Test func aNoteKeepsItsKindReasonScopeAndSource() throws {
        let saved = try notes.add(
            "  Use in-stream\nMCP\u{202E} ", kind: .decision, reason: " no socket\u{1B}[2J is exposed ", scope: "/p", source: source,
            id: id, at: t0)
        #expect(saved == SupervisorNote(
            id: id, projectPath: "/p", text: "Use in-stream MCP", createdAt: t0, kind: .decision, reason: "no socket[2J is exposed",
            scope: .project))
        #expect(try notes.memory(projectPath: "/p") == [saved])
        let stored = try store.rawDatabase.query("SELECT kind, scope, source_message FROM supervisor_notes") {
            [try $0.text(0), try $0.text(1), try $0.text(2)]
        }
        #expect(stored == [["decision", "project", source.uuidString]])
    }

    @Test func aKindOrScopeThisVersionDoesNotKnowReadsAsTheNarrowest() throws {
        _ = try notes.add("x", kind: .preference, reason: nil, scope: "/p", source: nil, id: id, at: t0)
        try store.rawDatabase.execute("UPDATE supervisor_notes SET kind = 'rumour', scope = 'galaxy'")
        let read = try notes.memory(projectPath: "/p")
        #expect(read.map(\.kind) == [.fact])
        #expect(read.map(\.scope) == [.project])
    }

    @Test func aDecisionNeedsAReasonInTheStoreToo() throws {
        for reason in [nil, "", " \u{200B} "] {
            #expect(throws: SupervisorNotesStore.MemoryFailure.needsReason) {
                try notes.add("Use SQLite", kind: .decision, reason: reason, scope: "/p", source: nil, id: UUID(), at: t0)
            }
        }
        #expect(try notes.memory(projectPath: "/p").isEmpty)
    }

    @Test func aLongReasonIsCutAndAnEmptyOneIsNone() throws {
        let long = try notes.add(
            "a", kind: .decision, reason: String(repeating: "é", count: 400), scope: "/p", source: nil, id: UUID(), at: t0)
        #expect(long.reason?.utf8.count ?? 0 <= BoardLimits.noteBytes)
        #expect(long.reason?.hasSuffix(SupervisorText.ellipsis) == true)
        let none = try notes.add("b", kind: .fact, reason: "  ", scope: "/p", source: nil, id: UUID(), at: t0)
        #expect(none.reason == nil)
    }

    @Test func emptyDuplicateAndOutOfRangeNotesAreRefused() throws {
        #expect(throws: SupervisorNotesStore.Failure.empty) {
            try notes.add(" \u{200B} ", kind: .fact, reason: nil, scope: "/p", source: nil, id: UUID(), at: t0)
        }
        _ = try notes.add("We release on Fridays", kind: .fact, reason: nil, scope: "/p", source: nil, id: id, at: t0)
        #expect(throws: SupervisorNotesStore.Failure.duplicate) {
            try notes.add("we RELEASE on fridays", kind: .preference, reason: nil, scope: "/p", source: nil, id: UUID(), at: t0)
        }
        #expect(throws: StoreError.self) {
            try notes.add("later", kind: .fact, reason: nil, scope: "/p", source: nil, id: UUID(), at: .distantFuture.addingTimeInterval(1))
        }
        #expect(throws: StoreError.self) {
            try notes.add("again", kind: .fact, reason: nil, scope: "/p", source: nil, id: id, at: t0)
        }
    }

    @Test func aNoteThatLooksLikeASecretIsNeverStored() throws {
        for text in [
            "the key is sk-ant-api03-abcdefghijkl", "token ghp_abcdefghijklmnopqrstuvwx", "AKIAABCDEFGHIJKLMNOP",
            "Authorization: Bearer abc.def", "eyJhbGciOiJI.eyJzdWIiOiIx.SflKxwRJSMeKKF2QT4",
            String(repeating: "Ab3", count: 11),
        ] {
            #expect(throws: SupervisorNotesStore.MemoryFailure.secret) {
                try notes.add(text, kind: .fact, reason: nil, scope: "/p", source: nil, id: UUID(), at: t0)
            }
        }
        #expect(throws: SupervisorNotesStore.MemoryFailure.secret) {
            try notes.add("x", kind: .decision, reason: "the token is xoxb-12345678-abc", scope: "/p", source: nil, id: UUID(), at: t0)
        }
        #expect(try notes.memory(projectPath: "/p").isEmpty)
        // Plain prose with words like "key" or "token" is not a secret.
        #expect(!SupervisorNotesStore.looksSecret("The key decision: tokens are counted per turn, auth is OAuth."))
    }

    @Test func theDoctorsRedactionDecidesWhatIsASecret() {
        for text in [
            "deploy from https://deployer:hunter2@example.com/repo.git",
            "alerts go to https://hooks.slack.com/services/T0000/B0000/XXXXXXXXXXXX",
            "npm_abcdefghijklmnopqrstuvwxyz0123456789", "hf_abcdefghijklmnopqrstuvwxyz012345", "sk_live_abcdefgh1234",
            "glpat-abcdefgh12345", "rk-abcdefgh1234", "eyJhbGci.eyJzdWIi.sig", "OPENAI_API_KEY=x",
            "Authorization: Bearer abc.def", "Bearer abc123def",
        ] {
            #expect(SupervisorNotesStore.looksSecret(text), "\(text)")
        }
        for text in [
            "SupervisorNotesStoreKindsExtensionTestsAreLong", "the bearer token lives in the keychain", "Bearer tokens expire",
            "LOG_LEVEL=debug", "We release on Fridays",
        ] {
            #expect(!SupervisorNotesStore.looksSecret(text), "\(text)")
        }
    }

    // MARK: - Scopes

    @Test func globalNotesHaveTheirOwnLimitOfTwenty() throws {
        for index in 1...SupervisorNoteLimits.maxNotes {
            _ = try notes.add("p\(index)", kind: .fact, reason: nil, scope: "/p", source: nil, id: UUID(), at: t0)
        }
        try addGlobal(SupervisorNoteLimits.maxNotes)
        #expect(throws: SupervisorNotesStore.Failure.full) {
            try notes.add("one more", kind: .fact, reason: nil, scope: SupervisorNotesStore.globalScope, source: nil, id: UUID(), at: t0)
        }
        #expect(throws: SupervisorNotesStore.Failure.full) { try addGlobal(21) }
        let global = try notes.memory(projectPath: SupervisorNotesStore.globalScope)
        #expect(global.count == SupervisorNoteLimits.maxNotes)
        #expect(global.allSatisfy { $0.scope == .global && $0.projectPath == SupervisorNotesStore.globalScope })
        #expect(try notes.memory(projectPath: "/p").count == SupervisorNoteLimits.maxNotes)
    }

    @Test func globalAndProjectNotesAreKeptApart() throws {
        _ = try notes.add("tabs", kind: .preference, reason: nil, scope: SupervisorNotesStore.globalScope, source: nil, id: id, at: t0)
        _ = try notes.add("tabs", kind: .preference, reason: nil, scope: "/p", source: nil, id: UUID(), at: t0)
        #expect(try notes.memory(projectPath: "/p").map(\.scope) == [.project])
        #expect(try notes.memory(projectPath: "").map(\.scope) == [.global])
        #expect(try notes.memory(projectPath: "/other").isEmpty)
    }

    // MARK: - Confirming and replacing

    @Test func confirmingANoteMovesItsDate() throws {
        _ = try notes.add("We release on Fridays", kind: .fact, reason: nil, scope: "/p", source: nil, id: id, at: t0)
        let later = t0.addingTimeInterval(100 * day)
        #expect(try notes.memory(projectPath: "/p").map(\.confirmedAt) == [nil])
        #expect(try notes.confirm(id, at: later))
        #expect(try notes.memory(projectPath: "/p").map(\.confirmedAt) == [later])
        #expect(try notes.memory(projectPath: "/p").map(\.createdAt) == [t0])
        // A confirmation time outside the valid range, written by hand, reads as none.
        try store.rawDatabase.execute("UPDATE supervisor_notes SET confirmed_at = 1e300")
        #expect(try notes.memory(projectPath: "/p").map(\.confirmedAt) == [nil])
        #expect(try notes.confirm(UUID(), at: later) == false)
        #expect(throws: StoreError.self) { try notes.confirm(id, at: Date(timeIntervalSince1970: -1)) }
        // The page's own read still shows when it was saved.
        #expect(try notes.notes(projectPath: "/p").map(\.createdAt) == [t0])
    }

    @Test func replacingANoteKeepsItsKindAndConfirmsIt() throws {
        _ = try notes.add("Use REST", kind: .decision, reason: "simple", scope: "/p", source: source, id: id, at: t0)
        let later = t0.addingTimeInterval(day)
        let replaced = try notes.replace(id, with: " Use\ngRPC\u{202E} ", at: later)
        #expect(replaced == SupervisorNote(
            id: id, projectPath: "/p", text: "Use gRPC", createdAt: t0, kind: .decision, reason: "simple", scope: .project,
            confirmedAt: later))
        #expect(try notes.memory(projectPath: "/p") == [replaced])
    }

    @Test func aReplacementIsCheckedLikeANewNote() throws {
        _ = try notes.add("Use REST", kind: .fact, reason: nil, scope: "/p", source: nil, id: id, at: t0)
        _ = try notes.add("Ship on Friday", kind: .fact, reason: nil, scope: "/p", source: nil, id: UUID(), at: t0)
        #expect(throws: SupervisorNotesStore.Failure.empty) { try notes.replace(id, with: "\u{200B}", at: t0) }
        #expect(throws: SupervisorNotesStore.Failure.duplicate) { try notes.replace(id, with: "ship ON friday", at: t0) }
        #expect(throws: SupervisorNotesStore.MemoryFailure.secret) { try notes.replace(id, with: "sk-abcdefghijklmn", at: t0) }
        #expect(throws: SupervisorNotesStore.MemoryFailure.unknownNote) { try notes.replace(UUID(), with: "new", at: t0) }
        #expect(throws: StoreError.self) { try notes.replace(id, with: "new", at: Date(timeIntervalSince1970: .nan)) }
        // The same text in other case is not a duplicate of itself.
        #expect(try notes.replace(id, with: "use rest", at: t0).text == "use rest")
    }

    @Test func confirmedAtIsOptionalOnTheWire() throws {
        let older = note(saved: t0, confirmed: nil)
        let encoded = try JSONEncoder().encode(older)
        #expect(!String(decoding: encoded, as: UTF8.self).contains("confirmedAt"))
        #expect(try JSONDecoder().decode(SupervisorNote.self, from: encoded) == older)
        let confirmed = note(saved: t0, confirmed: t0 + day)
        #expect(try JSONDecoder().decode(SupervisorNote.self, from: JSONEncoder().encode(confirmed)) == confirmed)
        #expect(confirmed.vouchedAt == t0 + day && older.vouchedAt == t0)
    }

    // MARK: - Ageing

    @Test func aNoteIsStaleAfterNinetyDaysWithoutConfirmation() {
        #expect(SupervisorNotesStore.isStale(note(confirmed: t0), now: t0 + 91 * day))
        #expect(SupervisorNotesStore.isStale(note(confirmed: t0), now: t0 + 90 * day))
        #expect(!SupervisorNotesStore.isStale(note(confirmed: t0), now: t0 + 89 * day))
        #expect(!SupervisorNotesStore.isStale(note(confirmed: t0), now: t0 - 400 * day))
        #expect(!SupervisorNotesStore.isStale(note(confirmed: .distantFuture), now: t0))
        // Never confirmed: its save date counts.
        #expect(SupervisorNotesStore.isStale(note(saved: t0, confirmed: nil), now: t0 + 90 * day))
        #expect(!SupervisorNotesStore.isStale(note(saved: t0, confirmed: nil), now: t0 + 89 * day))
    }

    // MARK: - State is not memory

    @Test func stateLooksDerivable() {
        for text in [
            "HEAD is 0c4da47", "fixed in 0C4DA47E", "commit 1a2b3c4d5e6f7a8b9c0d1a2b3c4d5e6f7a8b9c0d",
            "session 00000000-0000-0000-0000-0000000000AB ended", "branch main is ahead of origin by 3",
            "The Branch features/x IS behind", "built from v1.4.2-g0c4da47", "sha=abcdef1234567890abcdef1234567890abcdef1234567890abcdef1234567890",
        ] {
            #expect(SupervisorNotesStore.looksDerivable(text), "\(text)")
        }
        for text in [
            "We release on Fridays", "Prefer tabs, 4 wide", "decaffed coffee", "Port 8080 for the dev server",
            "Founded in 2026112", "the branch naming is feature/x", "abc123", "", "🚀 e\u{301}",
        ] {
            #expect(!SupervisorNotesStore.looksDerivable(text), "\(text)")
        }
    }
}
