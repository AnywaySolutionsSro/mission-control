import Foundation
import MCProtocol

/// The messages handed to an agent, by the `clientId` a client gave each (`RecentInputs`
/// keeps them in memory for one run). Kept here too, so a client that sends a message again
/// after the host restarted (it never heard an answer) is answered and the message is not
/// given to the agent a second time (Z3 M-2).
extension Store {
    /// The most messages kept: the newest, as `RecentInputs.maxTracked`.
    static let maxSentInputs = RecentInputs.maxTracked

    /// 22: one row per message handed to an agent: its session, and what became of it as far
    /// as the host knew (NULL: the send was under way, or its write timed out).
    static let inputsMigration = [
        """
        CREATE TABLE IF NOT EXISTS sent_inputs (
            client_id TEXT PRIMARY KEY NOT NULL,
            session_id TEXT NOT NULL,
            state TEXT,
            sent_at REAL NOT NULL
        ) STRICT
        """,
    ]

    /// A message handed to an agent, as the store keeps it.
    struct SentInput: Equatable {
        let sessionId: String
        /// Nil while unknown: it may or may not have reached the agent.
        let state: InputState?
    }

    /// Records message `clientId` of `sessionId` with `state` (nil: its send starts, or its
    /// outcome is not known). At most `maxSentInputs` are kept, the newest.
    func recordSentInput(_ clientId: UUID, sessionId: String, state: InputState?, at date: Date) throws {
        try queue.sync {
            try database.transaction {
                try database.execute(
                    "INSERT OR REPLACE INTO sent_inputs (client_id, session_id, state, sent_at) VALUES (?, ?, ?, ?)",
                    [.text(clientId.uuidString), .text(sessionId), state.map { .text($0.rawValue) } ?? .null,
                     .real(date.timeIntervalSince1970)])
                try database.execute(
                    """
                    DELETE FROM sent_inputs WHERE client_id NOT IN
                        (SELECT client_id FROM sent_inputs ORDER BY sent_at DESC, rowid DESC LIMIT ?)
                    """, [.int(Int64(Self.maxSentInputs))])
            }
        }
    }

    /// At the host's start, when no send of this run can be under way: every message whose
    /// outcome was never known (the last run died during its send, or its write timed out)
    /// reads as `dropped`. A repeat of its id is then answered `dropped`, and the user's
    /// "Send again" goes under a new id. Returns how many were settled.
    @discardableResult
    func settleUnknownInputs() throws -> Int {
        try queue.sync {
            try database.execute("UPDATE sent_inputs SET state = ? WHERE state IS NULL", [.text(InputState.dropped.rawValue)])
            return try database.query("SELECT changes()") { Int($0.int(0)) }.reduce(0, +)
        }
    }

    /// The message a client sent as `clientId`, when it was handed to an agent. A state
    /// this build does not know reads as unknown.
    func sentInput(_ clientId: UUID) throws -> SentInput? {
        try queue.sync {
            try database.query(
                "SELECT session_id, state FROM sent_inputs WHERE client_id = ?", [.text(clientId.uuidString)]
            ) { row in
                SentInput(sessionId: try row.text(0), state: try row.optionalText(1).flatMap(InputState.init(rawValue:)))
            }.first
        }
    }
}
