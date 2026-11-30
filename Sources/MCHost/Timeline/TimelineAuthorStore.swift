import Foundation
import MCProtocol

/// The user messages a standing grant sent, by session and item id (`TimelineItem.author`),
/// kept in the host's store so a conversation read again after a restart still shows them as
/// the Supervisor's. Made on first use (`IF NOT EXISTS`), like the other Supervisor tables:
/// it is new, has no older shape to move from, and no row is ever changed.
///
/// A session keeps its newest `TimelineService.maxAuthorMarks` marks; marks older than
/// `maxAge` go at the next write.
struct TimelineAuthorStore: Sendable {
    static let schema = """
        CREATE TABLE IF NOT EXISTS timeline_authors (
            session_id TEXT NOT NULL,
            item_id TEXT NOT NULL,
            author TEXT NOT NULL,
            at REAL NOT NULL,
            PRIMARY KEY (session_id, item_id)
        ) STRICT
        """
    static let maxAge: TimeInterval = 180 * 24 * 3_600

    let store: Store

    /// Records that `author` sent item `itemId` of `sessionId`.
    func mark(_ author: MessageAuthor, sessionId: String, itemId: String, at: Date) throws {
        try store.withDatabase { db in
            try db.execute(Self.schema)
            try db.execute("DELETE FROM timeline_authors WHERE at < ?", [.real(at.timeIntervalSince1970 - Self.maxAge)])
            try db.execute(
                "INSERT OR REPLACE INTO timeline_authors (session_id, item_id, author, at) VALUES (?, ?, ?, ?)",
                [.text(sessionId), .text(itemId), .text(author.rawValue), .real(at.timeIntervalSince1970)])
        }
    }

    /// The session's marked items, oldest first, at most `TimelineService.maxAuthorMarks`.
    func marks(sessionId: String) throws -> [(itemId: String, author: MessageAuthor)] {
        try store.withDatabase { db in
            try db.execute(Self.schema)
            return try db.query(
                "SELECT item_id, author FROM timeline_authors WHERE session_id = ? ORDER BY at DESC, rowid DESC LIMIT ?",
                [.text(sessionId), .int(Int64(TimelineService.maxAuthorMarks))]
            ) { row in (itemId: try row.text(0), author: MessageAuthor(rawValue: try row.text(1)) ?? .unknown) }.reversed()
        }
    }
}
