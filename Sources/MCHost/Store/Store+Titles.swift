import Foundation
import MCProtocol

/// The names users give sessions (W4-NAME, `SessionInfo.title`), beside their sessions:
/// `sessions()` reads them, `upsert` leaves them alone, and a session's removal takes its
/// name with it.
extension Store {
    /// 16: one row per named session.
    static let titlesMigration = [
        """
        CREATE TABLE IF NOT EXISTS session_titles (
            session_id TEXT PRIMARY KEY NOT NULL,
            title TEXT NOT NULL
        ) STRICT
        """,
    ]

    /// Names the session (`nil` clears its name). The caller has checked the name
    /// (`SessionTitle.check`).
    public func setTitle(_ title: String?, sessionId: String) throws {
        try queue.sync {
            if let title {
                try database.execute(
                    """
                    INSERT INTO session_titles (session_id, title) VALUES (?, ?)
                    ON CONFLICT(session_id) DO UPDATE SET title = excluded.title
                    """,
                    [.text(sessionId), .text(title)])
            } else {
                try database.execute("DELETE FROM session_titles WHERE session_id = ?", [.text(sessionId)])
            }
        }
    }
}
