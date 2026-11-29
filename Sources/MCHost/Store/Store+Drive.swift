import Foundation
import MCProtocol

/// What the host keeps about a driven session beside its `SessionInfo`: how it is driven,
/// its conversation, and the process that runs its agent (to find a crashed host's orphans).
/// Host-side only, and left alone by `upsert`.
extension Store {
    /// Why migration 18 expired a decision.
    static let resetReason = "sessions were reset by an update"

    /// 18 (spec R12). Sessions are dropped, not converted: a session of the terminal engine
    /// has no process a driver could attach to. Their conversations stay resumable from
    /// the Resume list. Resolved decisions are kept as they are; pending ones expire, since
    /// nothing waits on them any more. What an approval card shows beyond its detail is kept
    /// beside its decision, in a table of its own (as questions are), so `decisions` and its
    /// immutable rows are not altered. Every statement can run again on its own result.
    static let driveMigration = [
        "DROP TABLE IF EXISTS sessions",
        """
        CREATE TABLE sessions (
            id TEXT PRIMARY KEY NOT NULL,
            name TEXT NOT NULL,
            project_path TEXT NOT NULL,
            status TEXT NOT NULL,
            last_activity REAL NOT NULL,
            task TEXT,
            permission_mode TEXT NOT NULL DEFAULT 'rules',
            model TEXT,
            context_used_percent REAL,
            cost_usd REAL,
            agent TEXT NOT NULL DEFAULT 'claude',
            drive TEXT,
            conversation_id TEXT,
            working_directory TEXT,
            effort TEXT,
            launch_model TEXT,
            launched_version TEXT,
            pid INTEGER,
            pgid INTEGER,
            process_started_at INTEGER,
            process_executable TEXT
        ) STRICT
        """,
        "DROP TABLE IF EXISTS session_launch",
        "DELETE FROM session_titles",
        """
        UPDATE decisions SET status = 'expired', decided_at = CAST(strftime('%s', 'now') AS REAL),
            reason = '\(resetReason)' WHERE status = 'pending'
        """,
        """
        CREATE TABLE IF NOT EXISTS decision_cards (
            decision_id TEXT PRIMARY KEY NOT NULL,
            plan TEXT,
            form TEXT,
            offers_session_scope INTEGER NOT NULL DEFAULT 0,
            notes TEXT
        ) STRICT
        """,
    ]

    // MARK: Drive and conversation

    public func setDrive(_ drive: SessionDrive, sessionId: String) throws {
        try queue.sync {
            try database.execute("UPDATE sessions SET drive = ? WHERE id = ?", [.text(drive.rawValue), .text(sessionId)])
        }
    }

    /// Binds the session to its agent's conversation. The caller has checked the id's shape
    /// and that no other session holds it.
    public func setConversation(_ id: String, sessionId: String) throws {
        try queue.sync {
            try database.execute("UPDATE sessions SET conversation_id = ? WHERE id = ?", [.text(id), .text(sessionId)])
        }
    }

    /// The CLI version the session's agent last reported at its handshake.
    public func setLaunchedVersion(_ version: String, sessionId: String) throws {
        try queue.sync {
            try database.execute(
                "UPDATE sessions SET launched_version = ? WHERE id = ?", [.text(version), .text(sessionId)])
        }
    }

    // MARK: Processes

    /// Records the process that runs the session's agent, or forgets it (`nil`). Nothing is
    /// recorded without an executable, or for a start time that cannot be stored exactly:
    /// such a process could never be told from another one later (`OrphanReaper`).
    public func saveProcess(_ identity: ProcessIdentity?, executable: String?, sessionId: String) throws {
        var values: [SQLValue] = [.null, .null, .null, .null]
        if let identity, let executable, !executable.isEmpty,
           let started = OrphanReaper.microseconds(identity.startedAt) {
            values = [.int(Int64(identity.pid)), .int(Int64(identity.pgid)), .int(started), .text(executable)]
        }
        try queue.sync {
            try database.execute(
                """
                UPDATE sessions SET pid = ?, pgid = ?, process_started_at = ?, process_executable = ? WHERE id = ?
                """,
                values + [.text(sessionId)])
        }
    }

    /// Every recorded agent process, oldest session first. A row whose numbers do not fit a
    /// process id is left out: it names no process.
    public func recordedProcesses() throws -> [(sessionId: String, identity: ProcessIdentity, executable: String)] {
        try queue.sync {
            try database.query(
                """
                SELECT id, pid, pgid, process_started_at, process_executable FROM sessions
                WHERE pid IS NOT NULL AND pgid IS NOT NULL AND process_started_at IS NOT NULL
                    AND process_executable IS NOT NULL ORDER BY rowid
                """
            ) { row -> (sessionId: String, identity: ProcessIdentity, executable: String)? in
                guard let pid = Int32(exactly: row.int(1)), let pgid = Int32(exactly: row.int(2)) else { return nil }
                let started = Date(timeIntervalSince1970: Double(row.int(3)) / OrphanReaper.microsecondsPerSecond)
                return (try row.text(0), ProcessIdentity(pid: pid, pgid: pgid, startedAt: started), try row.text(4))
            }.compactMap { $0 }
        }
    }

    // MARK: Decisions

    public func decision(id: UUID) throws -> DecisionRecord? {
        try queue.sync {
            try fetchDecisions(where: "id = ?", [.text(id.uuidString)]).first
        }
    }

    // MARK: What an approval card shows

    /// Keeps the decision's plan, form, session scope and notes, when it has any. Called
    /// inside the transaction that inserts the decision.
    func insertCard(of decision: DecisionRecord) throws {
        guard decision.plan != nil || decision.form != nil || decision.offersSessionScope || !decision.notes.isEmpty else { return }
        try database.execute(
            "INSERT INTO decision_cards (decision_id, plan, form, offers_session_scope, notes) VALUES (?, ?, ?, ?, ?)",
            [
                .text(decision.id.uuidString), Self.optional(decision.plan),
                Self.optional(decision.form.flatMap { Self.encodeCard($0) }),
                .int(decision.offersSessionScope ? 1 : 0),
                Self.optional(decision.notes.isEmpty ? nil : Self.encodeCard(decision.notes)),
            ])
    }

    /// The cards of decisions that were pruned.
    func deleteOrphanCards() throws {
        try database.execute("DELETE FROM decision_cards WHERE decision_id NOT IN (SELECT id FROM decisions)")
    }

    /// A decision's notes and form as stored text. Encoding cannot fail for these types; if
    /// it ever did, the record would be stored without them and read back as deny-only.
    static func encodeCard<Value: Encodable>(_ value: Value) -> String? {
        (try? JSONEncoder().encode(value)).map { String(decoding: $0, as: UTF8.self) }
    }

    /// The stored value, or `nil` when there is none. `unreadable` is set when text is
    /// stored and does not decode: the record then shows less than was asked, so it must
    /// never be approved.
    static func decodeCard<Value: Decodable>(_ text: String?, unreadable: inout Bool) -> Value? {
        guard let text else { return nil }
        guard let value = try? JSONDecoder().decode(Value.self, from: Data(text.utf8)) else {
            unreadable = true
            return nil
        }
        return value
    }
}
