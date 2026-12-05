import Foundation
import MCProtocol

/// The Supervisor's proposals as records (spec §4.3, AR13), in the host's SQLite store. Not a
/// numbered migration (AR17): every method first runs `schema`, which is idempotent.
///
/// A record is made when a supervisor message proposes an action that is carried out by id
/// (`SupervisorService.recordsProposal`), and only the host changes it: from `open` to `done`,
/// `dismissed` or `stale`, once (`settle`). What it proposes never changes. Each brief's start
/// is claimed beside it before its session is launched (`claim`), so none starts twice. The
/// briefs the user edited are kept beside it (`ProposalStore+Revisions.swift`) until it settles.
struct ProposalStore: Sendable {
    static let schema = [
        """
        CREATE TABLE IF NOT EXISTS supervisor_proposals (
            id TEXT PRIMARY KEY NOT NULL,
            message_id TEXT NOT NULL,
            project_path TEXT NOT NULL,
            action TEXT NOT NULL,
            state TEXT NOT NULL,
            done_by TEXT,
            created_at REAL NOT NULL,
            updated_at REAL NOT NULL
        ) STRICT
        """,
        "CREATE INDEX IF NOT EXISTS supervisor_proposals_thread ON supervisor_proposals (project_path, created_at)",
        "CREATE INDEX IF NOT EXISTS supervisor_proposals_state ON supervisor_proposals (state)",
        "CREATE INDEX IF NOT EXISTS supervisor_proposals_message ON supervisor_proposals (message_id)",
        """
        CREATE TABLE IF NOT EXISTS supervisor_brief_starts (
            proposal_id TEXT NOT NULL,
            brief INTEGER NOT NULL,
            session_id TEXT NOT NULL,
            started_at REAL NOT NULL,
            PRIMARY KEY (proposal_id, brief)
        ) STRICT
        """,
        revisionsSchema,
    ]

    /// A proposal and the thread it was made in: a project's path, or `ThreadMessage.globalThread`.
    struct Record: Equatable, Sendable {
        let proposal: SupervisorProposal
        let thread: String
    }

    /// UTF-8 bytes of a stored action. Four briefs at `BoardLimits.promptBytes` of cleaned
    /// text, each byte escaped at most to two, fit under it; a row over it is not read.
    static let maxActionBytes = 128 << 10
    /// Records one read returns.
    static let maxRead = 512

    let store: Store

    /// Stores a new, open proposal made in `thread` at `at`. An action this version cannot
    /// read (`.unknown`) or one over `maxActionBytes` is a store error.
    func insert(_ proposal: SupervisorProposal, thread: String, at: Date) throws {
        guard proposal.action != .unknown, proposal.state == .open else { throw StoreError.invalid("not an open proposal") }
        let action = String(decoding: try JSONEncoder().encode(proposal.action), as: UTF8.self)
        guard action.utf8.count <= Self.maxActionBytes else { throw StoreError.invalid("proposal too large") }
        try store.withDatabase { db in
            try Self.makeSchema(db)
            try db.execute(
                """
                INSERT INTO supervisor_proposals (id, message_id, project_path, action, state, done_by, created_at, updated_at)
                VALUES (?, ?, ?, ?, 'open', NULL, ?, ?)
                """,
                [.text(proposal.id.uuidString), .text(proposal.messageId.uuidString), .text(thread), .text(action),
                 .real(at.timeIntervalSince1970), .real(at.timeIntervalSince1970)])
        }
    }

    /// The record with that id; nil when there is none or its row does not read.
    func record(_ id: UUID) throws -> Record? {
        try read("id = ?", [.text(id.uuidString)]).first
    }

    /// The newest records of a thread (at most `limit`, up to `maxRead`), oldest first.
    func latest(thread: String, limit: Int) throws -> [Record] {
        try read("project_path = ?", [.text(thread)], limit: limit).reversed()
    }

    /// The records of these messages (at most `maxRead` messages are looked up), newest first.
    /// Only the rows asked for are read and decoded.
    func records(messages: [UUID]) throws -> [Record] {
        let ids = Array(messages.prefix(Self.maxRead))
        guard !ids.isEmpty else { return [] }
        return try read(
            "message_id IN (\(BoardStore.placeholders(ids.count)))", ids.map { .text($0.uuidString) }, limit: Self.maxRead)
    }

    /// The open records of every thread, newest first (at most `maxRead`).
    func open() throws -> [Record] {
        try read("state = 'open'", [], limit: Self.maxRead)
    }

    /// Moves an open record to `state` (`done` with who did it). Nil when the record is not
    /// open (any more): a state is settled once.
    func settle(_ id: UUID, to state: SupervisorProposal.State, doneBy: SupervisorProposal.Actor?, at: Date) throws -> Record? {
        let actor = try doneBy.map { String(decoding: try JSONEncoder().encode($0), as: UTF8.self) }
        let changed: [Void] = try store.withDatabase { db in
            try Self.makeSchema(db)
            return try db.transaction {
                let changed: [Void] = try db.query(
                    "UPDATE supervisor_proposals SET state = ?, done_by = ?, updated_at = ? WHERE id = ? AND state = 'open' RETURNING id",
                    [.text(state.rawValue), actor.map(SQLValue.text) ?? .null, .real(at.timeIntervalSince1970), .text(id.uuidString)]
                ) { _ in () }
                // A settled record can never start again: its brief revisions go with it.
                if !changed.isEmpty {
                    try db.execute("DELETE FROM supervisor_brief_revisions WHERE proposal_id = ?", [.text(id.uuidString)])
                }
                return changed
            }
        }
        return changed.isEmpty ? nil : try record(id)
    }

    /// Claims the start of the brief at `brief`: true when no start of it was claimed before.
    /// The claim is a row without a session (the key is the proposal and the brief's
    /// position), so two starts of one brief cannot both be claimed.
    func claim(_ id: UUID, brief: Int, at: Date) throws -> Bool {
        try store.withDatabase { db in
            try Self.makeSchema(db)
            return try db.transaction {
                try !db.query(
                    """
                    INSERT INTO supervisor_brief_starts (proposal_id, brief, session_id, started_at) VALUES (?, ?, '', ?)
                    ON CONFLICT DO NOTHING RETURNING brief
                    """,
                    [.text(id.uuidString), .int(Int64(brief)), .real(at.timeIntervalSince1970)]
                ) { _ in () }.isEmpty
            }
        }
    }

    /// Records the session a claimed start began. False when the brief has no open claim
    /// (unclaimed, or its session is recorded already: the first is kept).
    func recordStart(_ id: UUID, brief: Int, sessionId: String) throws -> Bool {
        try store.withDatabase { db in
            try Self.makeSchema(db)
            return try !db.query(
                "UPDATE supervisor_brief_starts SET session_id = ? WHERE proposal_id = ? AND brief = ? AND session_id = '' RETURNING brief",
                [.text(sessionId), .text(id.uuidString), .int(Int64(brief))]
            ) { _ in () }.isEmpty
        }
    }

    /// At the host's start, no start is under way: a claim with no session was left by a host
    /// that stopped between the claim and `recordStart` (Z3 M1). Its agent may have started (the
    /// broker outlives the host), so its record, if still open, turns `stale` as an abandoned
    /// start's does (`SupervisorService.abandonBriefStart`) and can never start again; then the
    /// claim is released. Returns the records that turned stale.
    func sweepLeftClaims(at: Date) throws -> [UUID] {
        try store.withDatabase { db in
            try Self.makeSchema(db)
            return try db.transaction {
                let stale = try db.query(
                    """
                    UPDATE supervisor_proposals SET state = 'stale', updated_at = ? WHERE state = 'open' AND id IN (
                        SELECT proposal_id FROM supervisor_brief_starts WHERE session_id = '') RETURNING id
                    """, [.real(at.timeIntervalSince1970)]) { UUID(uuidString: try $0.text(0)) }.compactMap { $0 }
                try db.execute("DELETE FROM supervisor_brief_starts WHERE session_id = ''")
                return stale
            }
        }
    }

    /// Gives back a claim whose start began no session; a recorded start stays.
    func release(_ id: UUID, brief: Int) throws {
        try store.withDatabase { db in
            try Self.makeSchema(db)
            try db.execute(
                "DELETE FROM supervisor_brief_starts WHERE proposal_id = ? AND brief = ? AND session_id = ''",
                [.text(id.uuidString), .int(Int64(brief))])
        }
    }

    /// The briefs of the proposal whose start is claimed or recorded, by position.
    func starts(_ id: UUID) throws -> Set<Int> {
        try positions(id, "")
    }

    /// The briefs of the proposal that started a session.
    func started(_ id: UUID) throws -> Set<Int> {
        try positions(id, "AND session_id != ''")
    }

    private func positions(_ id: UUID, _ filter: String) throws -> Set<Int> {
        try store.withDatabase { db in
            try Self.makeSchema(db)
            return Set(try db.query(
                "SELECT brief FROM supervisor_brief_starts WHERE proposal_id = ? \(filter) LIMIT ?",
                [.text(id.uuidString), .int(Int64(BoardLimits.batch))]
            ) { Int($0.int(0)) })
        }
    }

    // MARK: - Reading

    /// The rows `filter` takes whose action is at most `maxActionBytes`, newest first, at most
    /// `limit` (clamped to 0…`maxRead`).
    func read(_ filter: String, _ values: [SQLValue], limit: Int = 1) throws -> [Record] {
        try store.withDatabase { db in
            try Self.makeSchema(db)
            return try db.query(
                """
                SELECT id, message_id, project_path, action, state, done_by FROM supervisor_proposals
                WHERE length(CAST(action AS BLOB)) <= ? AND (\(filter)) ORDER BY created_at DESC, rowid DESC LIMIT ?
                """,
                [.int(Int64(Self.maxActionBytes))] + values + [.int(Int64(min(max(limit, 0), Self.maxRead)))]
            ) { row in
                (try row.text(0), try row.text(1), try row.text(2), try row.text(3), try row.text(4), try row.optionalText(5))
            }.compactMap(Self.record)
        }
    }

    /// A row as a record; nil for an id that is not a UUID, an action or actor that does not
    /// decode, or a path over `BoardLimits.pathBytes`. A state this version does not know
    /// reads as `stale`, and so does an action it cannot read.
    static func record(
        _ row: (id: String, message: String, thread: String, action: String, state: String, doneBy: String?)
    ) -> Record? {
        let decoder = JSONDecoder()
        guard let id = UUID(uuidString: row.id), let message = UUID(uuidString: row.message),
              row.thread.utf8.count <= BoardLimits.pathBytes,
              let action = try? decoder.decode(ThreadAction.self, from: Data(row.action.utf8))
        else { return nil }
        var actor: SupervisorProposal.Actor?
        if let raw = row.doneBy {
            guard let decoded = try? decoder.decode(SupervisorProposal.Actor.self, from: Data(raw.utf8)) else { return nil }
            actor = decoded
        }
        let state = SupervisorProposal.State(rawValue: row.state) ?? .fallback
        return Record(
            proposal: SupervisorProposal(id: id, messageId: message, action: action, state: state, doneBy: actor),
            thread: row.thread)
    }

    static func makeSchema(_ db: SQLiteDatabase) throws {
        for statement in schema {
            try db.execute(statement)
        }
    }
}
