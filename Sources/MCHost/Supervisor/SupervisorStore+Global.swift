import Foundation
import MCProtocol

/// The global thread (the panel's, tied to no project) lives in `supervisor_messages` under
/// the reserved project `ThreadMessage.globalThread`; the context a user message was sent
/// with (JSON) and its one-line label live beside it in `supervisor_message_contexts`.
extension SupervisorStore {
    /// Appended to `Migrations.all` after `migration`. Idempotent like it (`IF NOT EXISTS`), so
    /// a database whose version was set back re-applies it safely; older messages have no row
    /// there and read as sent without context.
    static let globalThreadMigration = [
        """
        CREATE TABLE IF NOT EXISTS supervisor_message_contexts (
            message_id TEXT PRIMARY KEY NOT NULL,
            context TEXT,
            context_label TEXT
        ) STRICT
        """,
    ]

    func insertGlobal(_ message: ThreadMessage, context: SupervisorContext?, runId: UUID?) throws {
        let json = context.map { String(decoding: Self.encode($0), as: UTF8.self) }
        try store.withDatabase { db in
            try db.transaction {
                try db.execute(
                    "INSERT INTO supervisor_messages (id, project_path, role, body, at, idea_id, run_id) VALUES (?, ?, ?, ?, ?, NULL, ?)",
                    [.text(message.id.uuidString), .text(ThreadMessage.globalThread), .text(message.role.rawValue),
                     .text(message.body), .real(message.at.timeIntervalSince1970),
                     runId.map { .text($0.uuidString) } ?? .null])
                try db.execute(
                    "INSERT INTO supervisor_message_contexts (message_id, context, context_label) VALUES (?, ?, ?)",
                    [.text(message.id.uuidString), json.map(SQLValue.text) ?? .null,
                     message.contextLabel.map(SQLValue.text) ?? .null])
                if let action = Self.encode(message.action) {
                    try db.execute(
                        "INSERT INTO supervisor_message_actions (message_id, action) VALUES (?, ?)",
                        [.text(message.id.uuidString), .text(action)])
                }
            }
        }
    }

    /// A context always encodes: its fields are strings, a UUID and an enum.
    static func encode(_ context: SupervisorContext) -> Data {
        try! JSONEncoder().encode(context)
    }

    /// The latest `limit` messages of the global thread, oldest first.
    /// The global thread's current conversation (`startConversation`), oldest first.
    func globalThread(limit: Int = SupervisorStore.threadLimit) throws -> [ThreadMessage] {
        try store.withDatabase { db in
            try db.execute(Self.conversationsSchema)
            return try db.query(
                """
                SELECT m.id, m.role, m.body, m.at, c.context_label, a.action FROM supervisor_messages m
                LEFT JOIN supervisor_message_contexts c ON c.message_id = m.id
                LEFT JOIN supervisor_message_actions a ON a.message_id = m.id
                WHERE m.project_path = ? AND \(Self.currentConversation) ORDER BY m.at DESC, m.rowid DESC LIMIT ?
                """,
                [.text(ThreadMessage.globalThread), .int(Int64(limit))]
            ) { row in
                // A row that does not read is left out; the rest of the thread still reads (Z3 M9).
                guard let id = UUID(uuidString: try row.text(0)), let role = ThreadMessage.Role(rawValue: try row.text(1)) else {
                    return nil
                }
                return ThreadMessage(
                    id: id, projectPath: ThreadMessage.globalThread, role: role, body: try row.text(2),
                    at: Date(timeIntervalSince1970: row.real(3)), ideaId: nil, action: Self.decode(try row.optionalText(5)),
                    contextLabel: try row.optionalText(4))
            }.compactMap { $0 }.reversed()
        }
    }
}
