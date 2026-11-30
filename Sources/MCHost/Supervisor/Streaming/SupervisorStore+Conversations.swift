import Foundation
import MCProtocol

/// Where each thread's current conversation starts ("New conversation",
/// `ClientMessage.newSupervisorConversation`): the last message row before it. Messages up to
/// that row stay stored, and a proposal of theirs can still be looked up by id, but the
/// thread a client is shown and the thread a turn is sent no longer hold them.
///
/// The table is made where it is used (`IF NOT EXISTS`), like the proposal tables, so it
/// needs no migration number.
extension SupervisorStore {
    static let conversationsSchema = """
        CREATE TABLE IF NOT EXISTS supervisor_conversations (
            thread TEXT PRIMARY KEY NOT NULL,
            after_row INTEGER NOT NULL
        ) STRICT
        """

    /// The SQL condition, for `m` rows of thread `?`, that keeps only the current conversation.
    static let currentConversation =
        "m.rowid > COALESCE((SELECT after_row FROM supervisor_conversations WHERE thread = m.project_path), 0)"

    /// Starts a new conversation in `thread` after its newest message. False when the
    /// current conversation has no message yet: nothing changes, so a repeated request acts once.
    func startConversation(thread: String) throws -> Bool {
        try store.withDatabase { db in
            try db.execute(Self.conversationsSchema)
            return try db.transaction {
                let newest = try db.query(
                    "SELECT COALESCE(MAX(rowid), 0) FROM supervisor_messages WHERE project_path = ?", [.text(thread)]
                ) { $0.int(0) }[0]
                let current = try db.query(
                    "SELECT after_row FROM supervisor_conversations WHERE thread = ?", [.text(thread)]
                ) { $0.int(0) }.first ?? 0
                guard newest > current else { return false }
                try db.execute(
                    "INSERT INTO supervisor_conversations (thread, after_row) VALUES (?, ?) "
                        + "ON CONFLICT(thread) DO UPDATE SET after_row = excluded.after_row",
                    [.text(thread), .int(newest)])
                return true
            }
        }
    }
}
