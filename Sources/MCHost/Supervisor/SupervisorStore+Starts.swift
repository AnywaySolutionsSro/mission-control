import Foundation
import MCProtocol

/// Which session each supervisor proposal started (W4-FIX): a thread message's "Proposed
/// session" card or an idea card. One row per proposal, written once; the thread and the
/// ideas carry it (`ThreadMessage.started`, `SupervisorIdea.started`), so a started
/// proposal stays started for every client and after a restart.
extension SupervisorStore {
    /// Appended to `Migrations.all`. Idempotent (`IF NOT EXISTS`) like the others.
    static let startsMigration = [
        """
        CREATE TABLE IF NOT EXISTS supervisor_proposal_starts (
            proposal_id TEXT PRIMARY KEY NOT NULL,
            kind TEXT NOT NULL,
            project_path TEXT NOT NULL,
            session_id TEXT NOT NULL,
            started_at REAL NOT NULL
        ) STRICT
        """,
    ]

    enum ProposalKind: String {
        case message, idea
        /// A thread proposal the user dismissed: recorded with no session.
        case dismissed
        /// A session control the user sent from its card: recorded with its session.
        case control
        /// A message to a session sent under a standing grant (`claimGranted`): recorded with its session.
        case reply
    }

    /// Records that proposal `id` started `sessionId`. The first start is kept: a later one
    /// changes nothing.
    func recordStart(_ id: UUID, kind: ProposalKind, projectPath: String, sessionId: String, at: Date) throws {
        try store.withDatabase { db in
            try db.execute(
                """
                INSERT OR IGNORE INTO supervisor_proposal_starts (proposal_id, kind, project_path, session_id, started_at)
                VALUES (?, ?, ?, ?, ?)
                """,
                [.text(id.uuidString), .text(kind.rawValue), .text(projectPath), .text(sessionId),
                 .real(at.timeIntervalSince1970)])
        }
    }

    /// Removes the record of proposal `id` of kind `kind` (a session control the engine refused).
    func removeStart(_ id: UUID, kind: ProposalKind, projectPath: String) throws {
        try store.withDatabase { db in
            try db.execute(
                "DELETE FROM supervisor_proposal_starts WHERE proposal_id = ? AND kind = ? AND project_path = ?",
                [.text(id.uuidString), .text(kind.rawValue), .text(projectPath)])
        }
    }

    /// The most starts one read returns: well past what a thread (`threadLimit` messages) and
    /// its ideas can show.
    static let maxStartsRead = 4_096

    /// The project's recorded starts, by proposal id: the newest `maxStartsRead`.
    func starts(projectPath: String) throws -> [UUID: ProposalStart] {
        try store.withDatabase { db in
            let rows = try db.query(
                """
                SELECT proposal_id, session_id, started_at, kind FROM supervisor_proposal_starts WHERE project_path = ?
                ORDER BY started_at DESC, rowid DESC LIMIT ?
                """,
                [.text(projectPath), .int(Int64(Self.maxStartsRead))]
            ) { row in
                let at = Date(timeIntervalSince1970: row.real(2))
                let start = try row.text(3) == ProposalKind.dismissed.rawValue
                    ? ProposalStart.dismissal(at: at) : ProposalStart(sessionId: try row.text(1), at: at)
                return (UUID(uuidString: try row.text(0)), start)
            }
            // Two spellings of one id keep the first row.
            return rows.reduce(into: [UUID: ProposalStart]()) { starts, row in
                guard let id = row.0 else { return }
                starts[id] = starts[id] ?? row.1
            }
        }
    }

    /// A message's start is its own, else (a proposal carrying an idea out) the idea's.
    static func decorate(_ message: ThreadMessage, with starts: [UUID: ProposalStart]) -> ThreadMessage {
        guard let start = starts[message.id] ?? message.proposedIdeaId.flatMap({ starts[$0] }) else { return message }
        return message.with(started: start)
    }

    /// One message of the project's thread, with its start.
    func message(id: UUID, projectPath: String) throws -> ThreadMessage? {
        try thread(projectPath: projectPath).first { $0.id == id }
    }
}
