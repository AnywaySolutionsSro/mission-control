import Foundation
import MCProtocol

/// The supervisor's tables in the host's SQLite store: the ledger of runs (what each one
/// holds and was charged), summaries, ideas and thread messages.
struct SupervisorStore: Sendable {
    /// Appended to `Migrations.all`. Idempotent (`IF NOT EXISTS`), so a database whose
    /// version was set back re-applies it safely.
    static let migration = [
        // The ledger: `reserved_usd` is held by requests in flight, `charged_usd` is what
        // finished requests cost (margin included). Rows are never deleted.
        """
        CREATE TABLE IF NOT EXISTS supervisor_runs (
            id TEXT PRIMARY KEY NOT NULL,
            project_path TEXT NOT NULL,
            kind TEXT NOT NULL,
            origin TEXT NOT NULL,
            model TEXT NOT NULL,
            started_at REAL NOT NULL,
            ended_at REAL,
            status TEXT NOT NULL,
            reserved_usd REAL NOT NULL DEFAULT 0,
            charged_usd REAL NOT NULL DEFAULT 0,
            input_tokens INTEGER NOT NULL DEFAULT 0,
            output_tokens INTEGER NOT NULL DEFAULT 0,
            cache_read_tokens INTEGER NOT NULL DEFAULT 0,
            cache_creation_tokens INTEGER NOT NULL DEFAULT 0,
            error TEXT
        ) STRICT
        """,
        "CREATE INDEX IF NOT EXISTS supervisor_runs_started ON supervisor_runs (started_at)",
        """
        CREATE TRIGGER IF NOT EXISTS supervisor_runs_no_delete BEFORE DELETE ON supervisor_runs
        BEGIN SELECT RAISE(ABORT, 'the supervisor ledger is an audit trail'); END
        """,
        """
        CREATE TABLE IF NOT EXISTS supervisor_summaries (
            id TEXT PRIMARY KEY NOT NULL,
            project_path TEXT NOT NULL,
            generated_at REAL NOT NULL,
            head_sha TEXT,
            body TEXT NOT NULL,
            run_id TEXT NOT NULL
        ) STRICT
        """,
        "CREATE INDEX IF NOT EXISTS supervisor_summaries_project ON supervisor_summaries (project_path, generated_at)",
        """
        CREATE TABLE IF NOT EXISTS supervisor_ideas (
            id TEXT PRIMARY KEY NOT NULL,
            project_path TEXT NOT NULL,
            kind TEXT NOT NULL,
            title TEXT NOT NULL,
            dedupe_key TEXT NOT NULL,
            rationale TEXT NOT NULL,
            proposed_prompt TEXT,
            business_logic INTEGER NOT NULL,
            status TEXT NOT NULL,
            dismiss_reason TEXT,
            created_at REAL NOT NULL,
            updated_at REAL NOT NULL,
            run_id TEXT NOT NULL
        ) STRICT
        """,
        "CREATE INDEX IF NOT EXISTS supervisor_ideas_project ON supervisor_ideas (project_path, created_at)",
        """
        CREATE TABLE IF NOT EXISTS supervisor_messages (
            id TEXT PRIMARY KEY NOT NULL,
            project_path TEXT NOT NULL,
            role TEXT NOT NULL,
            body TEXT NOT NULL,
            at REAL NOT NULL,
            idea_id TEXT,
            run_id TEXT
        ) STRICT
        """,
        "CREATE INDEX IF NOT EXISTS supervisor_messages_project ON supervisor_messages (project_path, at)",
    ]

    /// What a supervisor message proposes (`ThreadAction`, as JSON), beside the message.
    /// Idempotent like `migration`.
    static let actionMigration = [
        """
        CREATE TABLE IF NOT EXISTS supervisor_message_actions (
            message_id TEXT PRIMARY KEY NOT NULL,
            action TEXT NOT NULL
        ) STRICT
        """,
    ]

    static let threadLimit = 200

    let store: Store

    // MARK: - Ledger

    struct Run: Equatable, Sendable {
        let id: UUID
        let projectPath: String
        let kind: SupervisorRunKind
        let origin: SupervisorRunOrigin
        let startedAt: Date
    }

    func begin(_ run: Run) throws {
        try store.withDatabase { db in
            try db.execute(
                """
                INSERT INTO supervisor_runs (id, project_path, kind, origin, model, started_at, status)
                VALUES (?, ?, ?, ?, ?, ?, 'running')
                """,
                [.text(run.id.uuidString), .text(run.projectPath), .text(run.kind.rawValue), .text(run.origin.rawValue),
                 .text(run.kind.model(run.origin)), .real(run.startedAt.timeIntervalSince1970)])
        }
    }

    /// What runs started in `period` hold or were charged.
    func spent(in period: DateInterval) throws -> Double {
        try store.withDatabase { db in try Self.spent(db, period) }
    }

    private static func spent(_ db: SQLiteDatabase, _ period: DateInterval) throws -> Double {
        try db.query(
            "SELECT COALESCE(SUM(reserved_usd + charged_usd), 0) FROM supervisor_runs WHERE started_at >= ? AND started_at < ?",
            [.real(period.start.timeIntervalSince1970), .real(period.end.timeIntervalSince1970)]
        ) { $0.real(0) }[0]
    }

    /// Atomically: `decide` sees the period's spending, and an admitted amount is held by the run.
    func reserve(
        _ amount: Double, for runId: UUID, in period: DateInterval, decide: (Double) -> BudgetPolicy.Decision
    ) throws -> BudgetPolicy.Decision {
        try store.withDatabase { db in
            try db.transaction {
                let decision = decide(try Self.spent(db, period))
                if decision == .admit {
                    try db.execute(
                        "UPDATE supervisor_runs SET reserved_usd = reserved_usd + ? WHERE id = ?",
                        [.real(amount), .text(runId.uuidString)])
                }
                return decision
            }
        }
    }

    /// Replaces `reserved` of the run's holding with `charged`, and adds the tokens.
    func settle(_ runId: UUID, reserved: Double, charged: Double, usage: SupervisorUsage) throws {
        try store.withDatabase { db in
            try db.execute(
                """
                UPDATE supervisor_runs SET reserved_usd = MAX(reserved_usd - ?, 0), charged_usd = charged_usd + ?,
                    input_tokens = input_tokens + ?, output_tokens = output_tokens + ?,
                    cache_read_tokens = cache_read_tokens + ?, cache_creation_tokens = cache_creation_tokens + ?
                WHERE id = ?
                """,
                [.real(reserved), .real(charged), .int(Int64(usage.inputTokens)), .int(Int64(usage.outputTokens)),
                 .int(Int64(usage.cacheReadTokens)), .int(Int64(usage.cacheCreationTokens)), .text(runId.uuidString)])
        }
    }

    func finish(_ runId: UUID, status: String, error: String?, at: Date) throws {
        try store.withDatabase { db in
            try db.execute(
                "UPDATE supervisor_runs SET status = ?, error = ?, ended_at = ? WHERE id = ?",
                [.text(status), error.map(SQLValue.text) ?? .null, .real(at.timeIntervalSince1970), .text(runId.uuidString)])
        }
    }

    /// Runs left in flight by an earlier host (it stopped mid-request): whatever they held
    /// is charged, since the requests may have been billed.
    func abandonInFlight(at: Date) throws {
        try store.withDatabase { db in
            try db.execute(
                """
                UPDATE supervisor_runs SET charged_usd = charged_usd + reserved_usd, reserved_usd = 0,
                    status = 'abandoned', ended_at = ? WHERE status = 'running'
                """,
                [.real(at.timeIntervalSince1970)])
        }
    }

    // MARK: - Scheduled ideas

    /// The HEAD each project's last successful ideas run saw (any origin). Appended to
    /// `Migrations.all` after the structured-sessions migration; idempotent (`IF NOT EXISTS`),
    /// so it is safe in either order.
    static let ideasHeadsMigration = [
        """
        CREATE TABLE IF NOT EXISTS supervisor_ideas_heads (
            project_path TEXT PRIMARY KEY NOT NULL, head_sha TEXT NOT NULL, at REAL NOT NULL
        ) STRICT
        """,
    ]

    /// What scheduled runs started at or after `since` hold or were charged.
    func scheduledSpend(since: Date) throws -> Double {
        try store.withDatabase { db in
            try db.query(
                "SELECT COALESCE(SUM(reserved_usd + charged_usd), 0) FROM supervisor_runs WHERE origin = 'scheduled' AND started_at >= ?",
                [.real(since.timeIntervalSince1970)]
            ) { $0.real(0) }[0]
        }
    }

    /// The scheduled runs the ledger has in flight (`running`), at most 16.
    func scheduledRunsInFlight() throws -> [String] {
        try store.withDatabase { db in
            try db.query("SELECT id FROM supervisor_runs WHERE origin = 'scheduled' AND status = 'running' LIMIT 16") { try $0.text(0) }
        }
    }

    /// When the project's latest ideas run, of any origin, started.
    func lastIdeasRun(projectPath: String) throws -> Date? {
        try store.withDatabase { db in
            try db.query(
                "SELECT MAX(started_at) FROM supervisor_runs WHERE kind = 'ideas' AND project_path = ?", [.text(projectPath)]
            ) { $0.optionalReal(0) }[0].map(Date.init(timeIntervalSince1970:))
        }
    }

    /// The HEAD the project's last successful ideas run saw.
    func lastIdeasHead(projectPath: String) throws -> String? {
        try store.withDatabase { db in
            try db.query(
                "SELECT head_sha FROM supervisor_ideas_heads WHERE project_path = ?", [.text(projectPath)]
            ) { try $0.text(0) }.first
        }
    }

    /// Records the HEAD an ideas run of the project saw, once it stored its ideas.
    func recordIdeasHead(_ head: String, projectPath: String, at: Date) throws {
        try store.withDatabase { db in
            try db.execute(
                "INSERT OR REPLACE INTO supervisor_ideas_heads (project_path, head_sha, at) VALUES (?, ?, ?)",
                [.text(projectPath), .text(head), .real(at.timeIntervalSince1970)])
        }
    }

    // MARK: - Summaries

    func insert(_ summary: ProjectSummary, runId: UUID) throws {
        try store.withDatabase { db in
            try db.execute(
                "INSERT INTO supervisor_summaries (id, project_path, generated_at, head_sha, body, run_id) VALUES (?, ?, ?, ?, ?, ?)",
                [.text(UUID().uuidString), .text(summary.projectPath), .real(summary.generatedAt.timeIntervalSince1970),
                 summary.headSha.map(SQLValue.text) ?? .null, .text(summary.body), .text(runId.uuidString)])
        }
    }

    func latestSummary(projectPath: String) throws -> ProjectSummary? {
        try store.withDatabase { db in
            try db.query(
                """
                SELECT project_path, generated_at, head_sha, body FROM supervisor_summaries
                WHERE project_path = ? ORDER BY generated_at DESC, rowid DESC LIMIT 1
                """,
                [.text(projectPath)]
            ) { row in
                ProjectSummary(
                    projectPath: try row.text(0), generatedAt: Date(timeIntervalSince1970: row.real(1)),
                    headSha: try row.optionalText(2), body: try row.text(3))
            }.first
        }
    }

    // MARK: - Ideas

    func insert(_ idea: SupervisorIdea, runId: UUID) throws {
        try store.withDatabase { db in
            try db.execute(
                """
                INSERT INTO supervisor_ideas (id, project_path, kind, title, dedupe_key, rationale, proposed_prompt,
                    business_logic, status, created_at, updated_at, run_id) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
                [.text(idea.id.uuidString), .text(idea.projectPath), .text(idea.kind.rawValue), .text(idea.title),
                 .text(IdeaSchema.dedupeKey(idea.title)), .text(idea.rationale),
                 idea.proposedPrompt.map(SQLValue.text) ?? .null, .int(idea.businessLogic ? 1 : 0),
                 .text(idea.status.rawValue), .real(idea.createdAt.timeIntervalSince1970),
                 .real(idea.createdAt.timeIntervalSince1970), .text(runId.uuidString)])
        }
    }

    /// With the session each idea started, if any (`SupervisorStore+Starts`).
    private static let ideaColumns =
        "i.id, i.project_path, i.kind, i.title, i.rationale, i.proposed_prompt, i.business_logic, i.status, i.created_at, "
            + "i.dismiss_reason, s.session_id, s.started_at"

    func idea(id: UUID) throws -> SupervisorIdea? {
        try ideas(where: "i.id = ?", [.text(id.uuidString)]).first?.idea
    }

    /// The most ideas one read returns, newest first.
    static let maxIdeasRead = 512

    /// Newest first; dismissed ones left out.
    func openIdeas(projectPath: String) throws -> [SupervisorIdea] {
        try ideas(where: "i.project_path = ? AND i.status != 'dismissed'", [.text(projectPath)]).map(\.idea)
    }

    /// Every idea of the project, newest first, with its dismissal reason.
    func allIdeas(projectPath: String) throws -> [(idea: SupervisorIdea, dismissReason: String?)] {
        try ideas(where: "i.project_path = ?", [.text(projectPath)])
    }

    private func ideas(where condition: String, _ binds: [SQLValue]) throws
        -> [(idea: SupervisorIdea, dismissReason: String?)]
    {
        try store.withDatabase { db in
            try db.query(
                """
                SELECT \(Self.ideaColumns) FROM supervisor_ideas i
                LEFT JOIN supervisor_proposal_starts s ON s.proposal_id = i.id
                WHERE \(condition) ORDER BY i.created_at DESC, i.rowid DESC LIMIT ?
                """,
                binds + [.int(Int64(Self.maxIdeasRead))]
            ) { row in
                // A row that does not read is left out; the other ideas still read (Z3 M9).
                guard let id = UUID(uuidString: try row.text(0)),
                      let kind = SupervisorIdea.Kind(rawValue: try row.text(2)),
                      let status = SupervisorIdea.Status(rawValue: try row.text(7))
                else { return nil }
                let started = try row.optionalText(10).map {
                    ProposalStart(sessionId: $0, at: Date(timeIntervalSince1970: row.real(11)))
                }
                let idea = SupervisorIdea(
                    id: id, projectPath: try row.text(1), kind: kind, title: try row.text(3), rationale: try row.text(4),
                    proposedPrompt: try row.optionalText(5), businessLogic: row.int(6) != 0, status: status,
                    createdAt: Date(timeIntervalSince1970: row.real(8)), started: started)
                return (idea, try row.optionalText(9))
            }.compactMap { $0 }
        }
    }

    func setStatus(_ status: SupervisorIdea.Status, of id: UUID, reason: String?, at: Date) throws {
        try store.withDatabase { db in
            try db.execute(
                "UPDATE supervisor_ideas SET status = ?, dismiss_reason = ?, updated_at = ? WHERE id = ?",
                [.text(status.rawValue), reason.map(SQLValue.text) ?? .null, .real(at.timeIntervalSince1970),
                 .text(id.uuidString)])
        }
    }

    // MARK: - Thread

    func insert(_ message: ThreadMessage, runId: UUID?) throws {
        try store.withDatabase { db in
            try db.transaction {
                try db.execute(
                    "INSERT INTO supervisor_messages (id, project_path, role, body, at, idea_id, run_id) VALUES (?, ?, ?, ?, ?, ?, ?)",
                    [.text(message.id.uuidString), .text(message.projectPath), .text(message.role.rawValue),
                     .text(message.body), .real(message.at.timeIntervalSince1970),
                     message.ideaId.map { .text($0.uuidString) } ?? .null, runId.map { .text($0.uuidString) } ?? .null])
                if let action = Self.encode(message.action) {
                    try db.execute(
                        "INSERT INTO supervisor_message_actions (message_id, action) VALUES (?, ?)",
                        [.text(message.id.uuidString), .text(action)])
                }
            }
        }
    }

    /// The latest `limit` messages, oldest first, each with the session its proposal started.
    func thread(projectPath: String, limit: Int = SupervisorStore.threadLimit) throws -> [ThreadMessage] {
        let starts = try starts(projectPath: projectPath)
        return try messages(projectPath: projectPath, limit: limit).map { Self.decorate($0, with: starts) }
    }

    /// The thread's current conversation (`startConversation`), oldest first.
    private func messages(projectPath: String, limit: Int) throws -> [ThreadMessage] {
        try store.withDatabase { db in
            try db.execute(Self.conversationsSchema)
            return try db.query(
                """
                SELECT m.id, m.project_path, m.role, m.body, m.at, m.idea_id, a.action FROM supervisor_messages m
                LEFT JOIN supervisor_message_actions a ON a.message_id = m.id
                WHERE m.project_path = ? AND \(Self.currentConversation) ORDER BY m.at DESC, m.rowid DESC LIMIT ?
                """,
                [.text(projectPath), .int(Int64(limit))]
            ) { row in
                // A row that does not read is left out; the rest of the thread still reads (Z3 M9).
                guard let id = UUID(uuidString: try row.text(0)), let role = ThreadMessage.Role(rawValue: try row.text(2)) else {
                    return nil
                }
                return ThreadMessage(
                    id: id, projectPath: try row.text(1), role: role, body: try row.text(3),
                    at: Date(timeIntervalSince1970: row.real(4)), ideaId: try row.optionalText(5).flatMap(UUID.init(uuidString:)),
                    action: Self.decode(try row.optionalText(6)))
            }.compactMap { $0 }.reversed()
        }
    }

    /// An action as stored; nil for none (an unknown one is never stored).
    static func encode(_ action: ThreadAction?) -> String? {
        guard let action, action != .unknown else { return nil }
        return String(decoding: try! JSONEncoder().encode(action), as: UTF8.self)
    }

    /// A stored action; one that no longer reads (or is unknown) is none, the message is kept.
    static func decode(_ text: String?) -> ThreadAction? {
        guard let data = text?.data(using: .utf8),
              let action = try? JSONDecoder().decode(ThreadAction.self, from: data), action != .unknown
        else { return nil }
        return action
    }
}
