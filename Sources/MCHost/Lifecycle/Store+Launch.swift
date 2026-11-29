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

/// How each session was launched, in its own row of `sessions` (`launch_model`, `effort`,
/// `conversation_id`, `launched_version`). A session that is not stored has no launch.
extension Store {
    /// Replaces what is known about the launch of `launch.sessionId`. Nothing is stored for
    /// a session that does not exist.
    func saveLaunch(_ launch: SessionLaunch) throws {
        try queue.sync {
            try database.execute(
                """
                UPDATE sessions SET conversation_id = ?, launch_model = ?, effort = ?, launched_version = ?
                WHERE id = ?
                """,
                [
                    Self.optional(launch.conversationId), Self.optional(launch.model), Self.optional(launch.effort),
                    Self.optional(launch.launchedVersion), .text(launch.sessionId),
                ]
            )
        }
    }

    func launch(sessionId: String) throws -> SessionLaunch? {
        try queue.sync {
            try database.query(
                "SELECT id, conversation_id, launch_model, effort, launched_version FROM sessions WHERE id = ?",
                [.text(sessionId)]
            ) { row in
                SessionLaunch(
                    sessionId: try row.text(0), conversationId: try row.optionalText(1), model: try row.optionalText(2),
                    effort: try row.optionalText(3), launchedVersion: try row.optionalText(4))
            }.first
        }
    }

    /// The session whose agent conversation is `conversationId`, if any. Ids are compared
    /// without case: both agents write UUIDs.
    func session(conversationId: String) throws -> String? {
        try queue.sync {
            try database.query(
                "SELECT id FROM sessions WHERE conversation_id = ? COLLATE NOCASE ORDER BY rowid",
                [.text(conversationId)]
            ) { try $0.text(0) }.first
        }
    }
}
