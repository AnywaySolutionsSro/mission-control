import Foundation

/// How a session was launched: what a restart or resume must repeat.
struct SessionLaunch: Sendable, Equatable {
    let sessionId: String
    /// The agent's own conversation id (Claude session id, Codex thread id); nil until known.
    var conversationId: String?
    var model: String?
    var effort: String?
    /// The CLI version the session's process started on.
    var launchedVersion: String?

    var choice: LaunchChoice { LaunchChoice(model: model, effort: effort) }
}

/// `session_launch` rows. `removeSession` deletes a session's row with it.
extension Store {
    func saveLaunch(_ launch: SessionLaunch) throws {
        try queue.sync {
            try database.execute(
                """
                INSERT INTO session_launch (session_id, conversation_id, model, effort, launched_version)
                VALUES (?, ?, ?, ?, ?)
                ON CONFLICT(session_id) DO UPDATE SET conversation_id = excluded.conversation_id,
                    model = excluded.model, effort = excluded.effort, launched_version = excluded.launched_version
                """,
                [
                    .text(launch.sessionId), Self.text(launch.conversationId), Self.text(launch.model),
                    Self.text(launch.effort), Self.text(launch.launchedVersion),
                ]
            )
        }
    }

    func launch(sessionId: String) throws -> SessionLaunch? {
        try queue.sync {
            try database.query(
                """
                SELECT session_id, conversation_id, model, effort, launched_version
                FROM session_launch WHERE session_id = ?
                """,
                [.text(sessionId)]
            ) { row in
                SessionLaunch(
                    sessionId: try row.text(0), conversationId: try row.optionalText(1), model: try row.optionalText(2),
                    effort: try row.optionalText(3), launchedVersion: try row.optionalText(4))
            }.first
        }
    }

    /// The session whose agent conversation is `conversationId`, if any.
    func session(conversationId: String) throws -> String? {
        try queue.sync {
            try database.query(
                "SELECT session_id FROM session_launch WHERE conversation_id = ?", [.text(conversationId)]
            ) { try $0.text(0) }.first
        }
    }

    private static func text(_ value: String?) -> SQLValue {
        value.map { .text($0) } ?? .null
    }
}
