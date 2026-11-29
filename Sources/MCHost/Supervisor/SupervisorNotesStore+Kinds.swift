import Foundation
import MCProtocol
import Synchronization

/// Memory on top of the notes table: a kind, a reason, a scope, where a note came from and
/// when the user last confirmed it. The columns are added on a store's first memory call in
/// this process by `ALTER TABLE … ADD COLUMN`, each only when `PRAGMA table_info` does not
/// list it, so a table made before them keeps its rows: they read as project facts with no
/// reason.
///
/// A global note is a row whose `project_path` is `globalScope`. It is the authority; the
/// `scope` column repeats it for queries. Global notes count as one more project for
/// `SupervisorNoteLimits.maxNotes`, so they have twenty of their own.
extension SupervisorNotesStore {
    /// The `project_path` of a global note.
    static let globalScope = ""

    /// Seconds after its last confirmation that a note is stale: 90 days.
    static let staleAfter: TimeInterval = 90 * 86_400

    /// The columns memory adds, in order, with their types.
    static let memoryColumns: [(name: String, type: String)] = [
        ("kind", "TEXT"), ("scope", "TEXT"), ("reason", "TEXT"), ("source_message", "TEXT"), ("confirmed_at", "REAL"),
    ]

    /// Why a note was not saved or changed, beyond `Failure`.
    enum MemoryFailure: Error, Equatable {
        /// A decision without a reason.
        case needsReason
        /// The text or the reason has the shape of a credential (`looksSecret`).
        case secret
        /// No note has that id.
        case unknownNote
    }

    /// The notes of one project, or the global ones for `globalScope`, oldest first and
    /// bounded like `notes(projectPath:)`. Each has its kind (a kind this version does not
    /// know, or none, reads as `.fact`), its reason, its scope, and `confirmedAt` when it was
    /// confirmed or replaced at a time within `validTimes`.
    func memory(projectPath: String) throws -> [SupervisorNote] {
        try store.withDatabase { db in
            try prepare(db)
            return try Self.memory(db, projectPath: projectPath)
        }
    }

    /// Saves a note to `scope` (a project's path, or `globalScope`), with `source` the
    /// message it was accepted from, if any. The text and reason are cleaned to one line, at
    /// most `SupervisorNoteLimits.maxBytes` and `BoardLimits.noteBytes`; an empty reason is
    /// none. Throws `MemoryFailure.needsReason` for a decision without one, `.secret` for a
    /// text or reason that looks like a credential, and `Failure` like `add(_:projectPath:id:at:)`.
    func add(
        _ text: String, kind: MemoryKind, reason: String?, scope: String, source: UUID?, id: UUID, at: Date
    ) throws -> SupervisorNote {
        let cleaned = try Self.checkedText(text)
        let reason = reason.map { SupervisorText.line($0, maxBytes: BoardLimits.noteBytes) }.flatMap { $0.isEmpty ? nil : $0 }
        guard kind != .decision || reason != nil else { throw MemoryFailure.needsReason }
        guard !(reason.map(Self.looksSecret) ?? false) else { throw MemoryFailure.secret }
        try Self.checkTime(at)
        let memoryScope: MemoryScope = scope == Self.globalScope ? .global : .project
        try store.withDatabase { db in
            try prepare(db)
            try db.transaction {
                try Self.checkRoom(db, projectPath: scope, text: cleaned, except: nil)
                try db.execute(
                    """
                    INSERT INTO supervisor_notes (id, project_path, text, created_at, kind, scope, reason, source_message)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                    [.text(id.uuidString), .text(scope), .text(cleaned), .real(at.timeIntervalSince1970), .text(kind.rawValue),
                     .text(memoryScope.rawValue), reason.map(SQLValue.text) ?? .null, source.map { .text($0.uuidString) } ?? .null])
            }
        }
        return SupervisorNote(
            id: id, projectPath: scope, text: cleaned, createdAt: at, kind: kind, reason: reason, scope: memoryScope)
    }

    /// Marks the note confirmed at `at`. True when a note has that id; a time outside
    /// `validTimes` is a store error.
    func confirm(_ id: UUID, at: Date) throws -> Bool {
        try Self.checkTime(at)
        return try store.withDatabase { db in
            try prepare(db)
            return try !db.query(
                "UPDATE supervisor_notes SET confirmed_at = ? WHERE id = ? RETURNING id",
                [.real(at.timeIntervalSince1970), .text(id.uuidString)]
            ) { _ in () }.isEmpty
        }
    }

    /// Replaces the note's text, cleaned and checked like a new note's (a repeat of another
    /// note in its scope, not of itself), and confirms it at `at`. Its kind, reason and scope
    /// stay. Throws `MemoryFailure.unknownNote` when no note has that id.
    func replace(_ id: UUID, with text: String, at: Date) throws -> SupervisorNote {
        let cleaned = try Self.checkedText(text)
        try Self.checkTime(at)
        return try store.withDatabase { db in
            try prepare(db)
            return try db.transaction {
                let paths = try db.query("SELECT project_path FROM supervisor_notes WHERE id = ?", [.text(id.uuidString)]) {
                    try $0.text(0)
                }
                guard let projectPath = paths.first else { throw MemoryFailure.unknownNote }
                try Self.checkRoom(db, projectPath: projectPath, text: cleaned, except: id)
                try db.execute(
                    "UPDATE supervisor_notes SET text = ?, confirmed_at = ? WHERE id = ?",
                    [.text(cleaned), .real(at.timeIntervalSince1970), .text(id.uuidString)])
                guard let note = try Self.memory(db, projectPath: projectPath).first(where: { $0.id == id }) else {
                    throw MemoryFailure.unknownNote
                }
                return note
            }
        }
    }

    /// True when the note's `vouchedAt` (its last confirmation, else when it was saved) is at
    /// least `staleAfter` before `now`.
    static func isStale(_ note: SupervisorNote, now: Date) -> Bool {
        // A date after `now` (a clock that moved back) counts as `now`: never stale.
        now.timeIntervalSince(min(note.vouchedAt, now)) >= staleAfter
    }

    /// True when the text names state the app can read for itself, which a note must not
    /// keep: a run of 7 or more hex characters with a digit and a letter among them (a commit
    /// hash, also after `git describe`'s `-g`), a UUID (a session id), or a branch that "is
    /// ahead" or "is behind".
    static func looksDerivable(_ text: String) -> Bool {
        let range = NSRange(text.startIndex..., in: text)
        return derivablePatterns.contains { $0.firstMatch(in: text, range: range) != nil }
    }

    /// True when the doctor's redaction would hide part of the text: a token by its shape
    /// (`ConfigRedactor.hideTokens`: bearer values, URL credentials, webhook paths, known
    /// prefixes, JWTs, long random runs), or the value of a `NAME=value` whose name is secret
    /// (`ConfigRedactor.redactLine`). "Bearer" followed by a plain lower-case word is prose
    /// ("bearer token lives in the keychain"), not a token.
    static func looksSecret(_ text: String) -> Bool {
        let bounded = SupervisorText.bounded(text, maxBytes: ConfigRedactor.maxLineBytes)
        let range = NSRange(bounded.startIndex..., in: bounded)
        let prose = proseBearer.stringByReplacingMatches(in: bounded, range: range, withTemplate: "")
        if ConfigRedactor.hideTokens(prose) != prose { return true }
        return assignment.matches(in: bounded, range: range).contains { match in
            let word = (bounded as NSString).substring(with: match.range)
            return ConfigRedactor.redactLine(word) != word
        }
    }

    private static let derivablePatterns: [NSRegularExpression] = [
        #"(?i)(?:(?<![0-9a-z])|(?<=-g))(?=[0-9a-f]*[0-9])(?=[0-9a-f]*[a-f])[0-9a-f]{7,}(?![0-9a-z])"#,
        #"(?i)\b[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\b"#,
        #"(?i)\bbranch\b.*?\bis\s+(?:ahead|behind)\b"#,
    ].map { try! NSRegularExpression(pattern: $0) }

    /// "bearer " before a lower-case word that ends at a space or the end.
    private static let proseBearer = try! NSRegularExpression(pattern: #"\b(?i:bearer)\s+(?=[a-z]+(?:\s|$))"#)
    /// A `NAME=value` word.
    private static let assignment = try! NSRegularExpression(pattern: #"[A-Za-z_][A-Za-z0-9_.-]*=\S+"#)

    // MARK: - Private

    /// The text cleaned by `normalized`; throws `Failure.empty` or `MemoryFailure.secret`.
    private static func checkedText(_ text: String) throws -> String {
        let cleaned = normalized(text)
        guard !cleaned.isEmpty else { throw Failure.empty }
        guard !looksSecret(cleaned) else { throw MemoryFailure.secret }
        return cleaned
    }

    private static func checkTime(_ at: Date) throws {
        guard validTimes.contains(at.timeIntervalSince1970) else { throw StoreError.invalid("note time out of range") }
    }

    /// Throws `Failure.full` when a new note would not fit the scope (`except` is nil), and
    /// `Failure.duplicate` when another note of it has the same text, ignoring case.
    private static func checkRoom(_ db: SQLiteDatabase, projectPath: String, text: String, except: UUID?) throws {
        if except == nil {
            let count = try db.query(
                "SELECT COUNT(*) FROM supervisor_notes WHERE project_path = ?", [.text(projectPath)]) { $0.int(0) }[0]
            guard count < SupervisorNoteLimits.maxNotes else { throw Failure.full }
        }
        let key = text.lowercased()
        guard !(try memory(db, projectPath: projectPath)).contains(where: { $0.id != except && $0.text.lowercased() == key })
        else { throw Failure.duplicate }
    }

    /// The table and its memory columns, once per store in this process (`MemoryColumns`).
    private func prepare(_ db: SQLiteDatabase) throws {
        guard !MemoryColumns.added(to: store) else { return }
        for statement in Self.schema {
            try db.execute(statement)
        }
        let present = Set(try db.query("PRAGMA table_info(supervisor_notes)") { try $0.text(1) })
        for column in Self.memoryColumns where !present.contains(column.name) {
            try db.execute("ALTER TABLE supervisor_notes ADD COLUMN \(column.name) \(column.type)")
        }
        MemoryColumns.mark(store)
    }

    private static func memory(_ db: SQLiteDatabase, projectPath: String) throws -> [SupervisorNote] {
        let scope: MemoryScope = projectPath == globalScope ? .global : .project
        return try db.query(
            """
            SELECT id, substr(text, 1, ?), created_at, kind, substr(reason, 1, ?),
                CASE WHEN confirmed_at BETWEEN ? AND ? THEN confirmed_at END
            FROM supervisor_notes
            WHERE project_path = ? AND created_at BETWEEN ? AND ?
            ORDER BY created_at, rowid LIMIT ?
            """,
            [.int(Int64(maxReadCharacters)), .int(Int64(BoardLimits.noteBytes + 1)), .real(validTimes.lowerBound),
             .real(validTimes.upperBound), .text(projectPath),
             .real(validTimes.lowerBound), .real(validTimes.upperBound), .int(Int64(SupervisorNoteLimits.maxNotes))]
        ) { row -> SupervisorNote? in
            let text = normalized(try row.text(1))
            guard let id = UUID(uuidString: try row.text(0)), !text.isEmpty else { return nil }
            let kind = try row.optionalText(3).flatMap(MemoryKind.init(rawValue:)) ?? .fact
            let reason = try row.optionalText(4).map { SupervisorText.line($0, maxBytes: BoardLimits.noteBytes) }
            return SupervisorNote(
                id: id, projectPath: projectPath, text: text, createdAt: Date(timeIntervalSince1970: row.real(2)), kind: kind,
                reason: reason?.isEmpty == false ? reason : nil, scope: scope,
                confirmedAt: row.optionalReal(5).map(Date.init(timeIntervalSince1970:)))
        }.compactMap { $0 }
    }
}

/// The stores whose notes table has had its memory columns checked in this process, so the
/// check runs once per store, not on every read. Each is held weakly: a later store at the
/// same address is not taken for one that is gone.
private enum MemoryColumns {
    private final class Entry: Sendable {
        weak let store: Store?

        init(_ store: Store) {
            self.store = store
        }
    }

    private static let entries = Mutex<[ObjectIdentifier: Entry]>([:])

    static func added(to store: Store) -> Bool {
        entries.withLock { $0[ObjectIdentifier(store)]?.store === store }
    }

    static func mark(_ store: Store) {
        entries.withLock { entries in
            entries = entries.filter { $0.value.store != nil }
            entries[ObjectIdentifier(store)] = Entry(store)
        }
    }
}
