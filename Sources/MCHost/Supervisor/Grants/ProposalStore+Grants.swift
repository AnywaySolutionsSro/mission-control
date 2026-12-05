import Foundation
import MCProtocol

/// The sessions proposals started, for standing grants: which sessions a grant may message or
/// control (`SupervisorService.ownSessions`) and which carry the "by Supervisor" chip.
extension ProposalStore {
    /// A brief of a proposal that started a session.
    struct StartedBrief: Equatable, Sendable {
        let record: Record
        let brief: Int
        let sessionId: String
    }

    /// The records with these ids (at most `maxRead` are looked up), newest first.
    func records(ids: [UUID]) throws -> [Record] {
        let wanted = Array(Set(ids).prefix(Self.maxRead))
        guard !wanted.isEmpty else { return [] }
        return try read("id IN (\(BoardStore.placeholders(wanted.count)))", wanted.map { .text($0.uuidString) }, limit: Self.maxRead)
    }

    /// The sessions a grant sent a message to or controlled (records done by a grant), newest
    /// first, at most `maxRead` records looked at.
    func grantActedSessions() throws -> [String] {
        try read("state = 'done' AND done_by LIKE '{\"grant\"%'", [], limit: Self.maxRead).compactMap { record in
            // The filter already asks for a grant; the actor is checked again as it reads.
            guard case .grant? = record.proposal.doneBy, let sessionId = Self.session(of: record.proposal.action),
                  sessionId.utf8.count <= Self.maxSessionIdBytes
            else { return nil }
            return sessionId
        }
    }

    /// The session `action` messages or controls; nil for any other action.
    static func session(of action: ThreadAction) -> String? {
        switch action {
        case .replyToSession(let sessionId, _), .sessionControl(let sessionId, _, _): sessionId
        default: nil
        }
    }

    /// The most bytes of a session id read back; a longer one is not a session the host made.
    static let maxSessionIdBytes = 128

    /// The briefs that started a session, newest first, at most `maxRead`: of `thread`'s
    /// proposals, or of every thread when nil. A row whose record does not read is left out.
    func startedBriefs(thread: String?) throws -> [StartedBrief] {
        try store.withDatabase { db in
            try Self.makeSchema(db)
            return try db.query(
                """
                SELECT p.id, p.message_id, p.project_path, p.action, p.state, p.done_by, s.brief, substr(s.session_id, 1, ?2)
                FROM supervisor_brief_starts AS s JOIN supervisor_proposals AS p ON p.id = s.proposal_id
                WHERE s.session_id != '' AND length(CAST(p.action AS BLOB)) <= ?1 AND (?3 IS NULL OR p.project_path = ?3)
                ORDER BY s.started_at DESC, s.rowid DESC LIMIT ?4
                """,
                [.int(Int64(Self.maxActionBytes)), .int(Int64(Self.maxSessionIdBytes + 1)), thread.map(SQLValue.text) ?? .null,
                 .int(Int64(Self.maxRead))]
            ) { row -> StartedBrief? in
                let session = try row.text(7)
                guard session.utf8.count <= Self.maxSessionIdBytes, let brief = Int(exactly: row.int(6)),
                      let record = Self.record(
                        (try row.text(0), try row.text(1), try row.text(2), try row.text(3), try row.text(4), try row.optionalText(5)))
                else { return nil }
                return StartedBrief(record: record, brief: brief, sessionId: session)
            }.compactMap { $0 }
        }
    }
}
