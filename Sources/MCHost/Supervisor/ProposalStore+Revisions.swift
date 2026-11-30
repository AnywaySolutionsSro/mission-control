import Foundation
import MCProtocol

/// The briefs the user edited on the start sheet (`ClientMessage.reviseBrief`): each edit of a
/// proposal's brief is stored as its next revision, numbered from 1, at most
/// `BoardLimits.revisions` per brief. A revision never changes once stored; a start names the
/// one it carries out (`StartOrigin.revision`). A record's revisions are deleted when it settles
/// (`settle`); those older than `maxRevisionAge` are pruned; and at most `maxRevisions` are kept in
/// all, the oldest of other records making room. The table is made with the others
/// (`schema`), so reading a revision writes nothing.
extension ProposalStore {
    static let revisionsSchema = """
        CREATE TABLE IF NOT EXISTS supervisor_brief_revisions (
            proposal_id TEXT NOT NULL,
            brief INTEGER NOT NULL,
            revision INTEGER NOT NULL,
            content TEXT NOT NULL,
            created_at REAL NOT NULL,
            PRIMARY KEY (proposal_id, brief, revision)
        ) STRICT
        """

    /// UTF-8 bytes of a stored revision: one brief at its limits, escaped.
    static let maxRevisionBytes = 32 << 10
    /// Revisions kept in all. Past it, the oldest revisions of other records make room, so the
    /// cap never stops an edit; one record keeps at most `BoardLimits.revisions` per brief.
    static let maxRevisions = 1_024
    /// A revision older than this belongs to a record left open long ago: it is pruned.
    static let maxRevisionAge: TimeInterval = 7 * 24 * 3_600

    /// Makes the proposal tables (`schema`) at the service's start.
    func prepare() throws {
        try store.withDatabase { db in try Self.makeSchema(db) }
    }

    /// Stores `revised` as the brief's next revision and returns its number; nil when the
    /// brief has `BoardLimits.revisions` already. Old revisions are pruned first (see above).
    func addRevision(_ id: UUID, brief: Int, _ revised: SessionBrief, at: Date) throws -> Int? {
        let content = String(decoding: try JSONEncoder().encode(revised), as: UTF8.self)
        guard content.utf8.count <= Self.maxRevisionBytes else { throw StoreError.invalid("revision too large") }
        return try store.withDatabase { db in
            try Self.makeSchema(db)
            return try db.transaction {
                try Self.prune(db, keeping: id, at: at)
                let count = try db.query(
                    "SELECT count(*) FROM supervisor_brief_revisions WHERE proposal_id = ? AND brief = ?",
                    [.text(id.uuidString), .int(Int64(brief))]
                ) { Int($0.int(0)) }.reduce(0, +)
                guard count < BoardLimits.revisions else { return nil }
                try db.execute(
                    "INSERT INTO supervisor_brief_revisions (proposal_id, brief, revision, content, created_at) VALUES (?, ?, ?, ?, ?)",
                    [.text(id.uuidString), .int(Int64(brief)), .int(Int64(count + 1)), .text(content), .real(at.timeIntervalSince1970)])
                return count + 1
            }
        }
    }

    /// Revision `revision` of the brief; nil when there is none, or its row is over its bound
    /// or does not read as a brief.
    func revision(_ id: UUID, brief: Int, _ revision: Int) throws -> SessionBrief? {
        try store.withDatabase { db in
            try db.query(
                """
                SELECT content FROM supervisor_brief_revisions WHERE proposal_id = ? AND brief = ? AND revision = ?
                AND length(CAST(content AS BLOB)) <= ?
                """,
                [.text(id.uuidString), .int(Int64(brief)), .int(Int64(revision)), .int(Int64(Self.maxRevisionBytes))]
            ) { row in try? JSONDecoder().decode(SessionBrief.self, from: Data(try row.text(0).utf8)) }.first ?? nil
        }
    }

    /// Deletes revisions older than `maxRevisionAge`, then, while `maxRevisions` are kept, the
    /// oldest revisions of records other than `id`.
    private static func prune(_ db: SQLiteDatabase, keeping id: UUID, at: Date) throws {
        try db.execute(
            "DELETE FROM supervisor_brief_revisions WHERE created_at < ?", [.real(at.timeIntervalSince1970 - maxRevisionAge)])
        let all = try db.query("SELECT count(*) FROM supervisor_brief_revisions") { Int($0.int(0)) }.reduce(0, +)
        guard all >= maxRevisions else { return }
        try db.execute(
            """
            DELETE FROM supervisor_brief_revisions WHERE rowid IN (
                SELECT rowid FROM supervisor_brief_revisions WHERE proposal_id != ? ORDER BY created_at, rowid LIMIT ?)
            """, [.text(id.uuidString), .int(Int64(all - maxRevisions + 1))])
    }
}
