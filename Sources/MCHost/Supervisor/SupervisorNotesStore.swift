import Foundation
import MCProtocol

/// The notes the user saved per project, in the host's SQLite store. Not a numbered
/// migration: every method first runs `schema`, which is idempotent, so the table exists
/// wherever a note is read or written, whatever version the database is at.
///
/// Every note is one cleaned line of at most `SupervisorNoteLimits.maxBytes` bytes, and a
/// project keeps at most `SupervisorNoteLimits.maxNotes`. Reads are bounded the same way,
/// so a table edited by hand cannot hand a run more.
struct SupervisorNotesStore: Sendable {
    static let schema = [
        """
        CREATE TABLE IF NOT EXISTS supervisor_notes (
            id TEXT PRIMARY KEY NOT NULL,
            project_path TEXT NOT NULL,
            text TEXT NOT NULL,
            created_at REAL NOT NULL
        ) STRICT
        """,
        "CREATE INDEX IF NOT EXISTS supervisor_notes_project ON supervisor_notes (project_path, created_at)",
    ]

    /// Characters of a stored note read back; `normalized` then bounds them to the byte cap.
    static let maxReadCharacters = SupervisorNoteLimits.maxBytes + 1

    /// Seconds since 1970 a note's time may be: from 1970 to `Date.distantFuture`. A row
    /// outside it (or not finite) is left out on read; `add` refuses such a time.
    static let validTimes = 0...Date.distantFuture.timeIntervalSince1970

    /// Why a note was not added.
    enum Failure: Error, Equatable {
        /// Nothing is left once the text is cleaned.
        case empty
        /// The project already has `SupervisorNoteLimits.maxNotes` notes.
        case full
        /// The project has a note with the same text, ignoring case.
        case duplicate
    }

    let store: Store

    init(store: Store) {
        self.store = store
    }

    /// The project's notes, oldest first, from the first `maxNotes` rows whose time is in
    /// `validTimes`. A row whose id is not a UUID, or whose text is empty once cleaned, is
    /// left out.
    func notes(projectPath: String) throws -> [SupervisorNote] {
        try store.withDatabase { db in
            try Self.makeSchema(db)
            return try Self.notes(db, projectPath: projectPath)
        }
    }

    /// Adds the note, normalized, in one transaction with the checks. Throws `Failure` when it
    /// is empty, the project is full or it repeats a note; a reused id or a time outside
    /// `validTimes` is a store error.
    func add(_ text: String, projectPath: String, id: UUID, at: Date) throws -> SupervisorNote {
        let cleaned = Self.normalized(text)
        guard !cleaned.isEmpty else { throw Failure.empty }
        guard Self.validTimes.contains(at.timeIntervalSince1970) else { throw StoreError.invalid("note time out of range") }
        let note = SupervisorNote(id: id, projectPath: projectPath, text: cleaned, createdAt: at)
        try store.withDatabase { db in
            try Self.makeSchema(db)
            try db.transaction {
                let count = try db.query(
                    "SELECT COUNT(*) FROM supervisor_notes WHERE project_path = ?", [.text(projectPath)]) { $0.int(0) }[0]
                guard count < SupervisorNoteLimits.maxNotes else { throw Failure.full }
                let key = cleaned.lowercased()
                guard !(try Self.notes(db, projectPath: projectPath)).contains(where: { $0.text.lowercased() == key })
                else { throw Failure.duplicate }
                try db.execute(
                    "INSERT INTO supervisor_notes (id, project_path, text, created_at) VALUES (?, ?, ?, ?)",
                    [.text(id.uuidString), .text(projectPath), .text(cleaned), .real(at.timeIntervalSince1970)])
            }
        }
        return note
    }

    /// Deletes the note when it belongs to the project. True when one was deleted.
    func delete(_ id: UUID, projectPath: String) throws -> Bool {
        try store.withDatabase { db in
            try Self.makeSchema(db)
            return try !db.query(
                "DELETE FROM supervisor_notes WHERE id = ? AND project_path = ? RETURNING id",
                [.text(id.uuidString), .text(projectPath)]
            ) { _ in () }.isEmpty
        }
    }

    /// One line: `SupervisorText.clean` (control, format and hidden characters removed), every
    /// run of whitespace and newlines one space, trimmed, at most `maxBytes` bytes ending in
    /// "…" when cut.
    static func normalized(_ text: String) -> String {
        SupervisorText.line(text, maxBytes: SupervisorNoteLimits.maxBytes)
    }

    private static func makeSchema(_ db: SQLiteDatabase) throws {
        for statement in schema {
            try db.execute(statement)
        }
    }

    private static func notes(_ db: SQLiteDatabase, projectPath: String) throws -> [SupervisorNote] {
        try db.query(
            """
            SELECT id, substr(text, 1, ?), created_at FROM supervisor_notes
            WHERE project_path = ? AND created_at BETWEEN ? AND ?
            ORDER BY created_at, rowid LIMIT ?
            """,
            [.int(Int64(maxReadCharacters)), .text(projectPath), .real(validTimes.lowerBound), .real(validTimes.upperBound),
             .int(Int64(SupervisorNoteLimits.maxNotes))]
        ) { row -> SupervisorNote? in
            let text = normalized(try row.text(1))
            guard let id = UUID(uuidString: try row.text(0)), !text.isEmpty else { return nil }
            return SupervisorNote(id: id, projectPath: projectPath, text: text, createdAt: Date(timeIntervalSince1970: row.real(2)))
        }.compactMap { $0 }
    }
}
