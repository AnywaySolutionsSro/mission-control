import Foundation

/// Schema migrations, applied in order. `PRAGMA user_version` records the last one applied.
enum Migrations {
    static let all: [[String]] = [
        [
            """
            CREATE TABLE sessions (
                id TEXT PRIMARY KEY NOT NULL,
                name TEXT NOT NULL,
                project_path TEXT NOT NULL,
                status TEXT NOT NULL,
                last_activity REAL NOT NULL,
                task TEXT
            ) STRICT
            """,
            """
            CREATE TABLE decisions (
                id TEXT PRIMARY KEY NOT NULL,
                session_id TEXT NOT NULL,
                request_id TEXT NOT NULL UNIQUE,
                tool_name TEXT NOT NULL,
                headline TEXT NOT NULL,
                detail TEXT NOT NULL,
                status TEXT NOT NULL,
                decided_by TEXT,
                reason TEXT,
                created_at REAL NOT NULL,
                decided_at REAL
            ) STRICT
            """,
            // The audit trail: decisions are never deleted and never change once resolved.
            """
            CREATE TRIGGER decisions_no_delete BEFORE DELETE ON decisions
            BEGIN SELECT RAISE(ABORT, 'decisions are an audit trail'); END
            """,
            """
            CREATE TRIGGER decisions_immutable_once_resolved BEFORE UPDATE ON decisions
            WHEN OLD.status != 'pending'
            BEGIN SELECT RAISE(ABORT, 'resolved decisions are immutable'); END
            """,
            """
            CREATE TABLE events (
                seq INTEGER PRIMARY KEY AUTOINCREMENT NOT NULL,
                kind TEXT NOT NULL,
                payload TEXT NOT NULL,
                created_at REAL NOT NULL
            ) STRICT
            """,
            // One row. Deleting events is only allowed while `active` is 1,
            // which only `pruneEvents` sets, inside its own transaction.
            """
            CREATE TABLE maintenance (
                id INTEGER PRIMARY KEY NOT NULL CHECK (id = 1),
                active INTEGER NOT NULL
            ) STRICT
            """,
            "INSERT INTO maintenance (id, active) VALUES (1, 0)",
            """
            CREATE TRIGGER events_no_update BEFORE UPDATE ON events
            BEGIN SELECT RAISE(ABORT, 'events are append-only'); END
            """,
            """
            CREATE TRIGGER events_no_delete BEFORE DELETE ON events
            WHEN (SELECT active FROM maintenance WHERE id = 1) = 0
            BEGIN SELECT RAISE(ABORT, 'events are append-only'); END
            """,
        ],
        // Why the rules asked the user, and whether the stored detail was cut.
        [
            "ALTER TABLE decisions ADD COLUMN rule_reason TEXT",
            "ALTER TABLE decisions ADD COLUMN detail_truncated INTEGER NOT NULL DEFAULT 0",
        ],
        // Old resolved decisions may be pruned, only by `pruneDecisions` (inside its own
        // transaction, while `maintenance.active` is 1). Pending ones are never deleted.
        [
            "DROP TRIGGER decisions_no_delete",
            """
            CREATE TRIGGER decisions_no_delete BEFORE DELETE ON decisions
            WHEN OLD.status = 'pending' OR (SELECT active FROM maintenance WHERE id = 1) = 0
            BEGIN SELECT RAISE(ABORT, 'decisions are an audit trail'); END
            """,
        ],
        // How each session asks for permission; sessions started before it used the rules.
        [
            "ALTER TABLE sessions ADD COLUMN permission_mode TEXT NOT NULL DEFAULT 'rules'",
        ],
        // What the agent's status line last reported: model, context used, cost estimate.
        [
            "ALTER TABLE sessions ADD COLUMN model TEXT",
            "ALTER TABLE sessions ADD COLUMN context_used_percent REAL",
            "ALTER TABLE sessions ADD COLUMN cost_usd REAL",
        ],
        // Which agent runs each session (its transcripts live elsewhere); older ones ran Claude.
        [
            "ALTER TABLE sessions ADD COLUMN agent TEXT NOT NULL DEFAULT 'claude'",
        ],
        // What the host learned from a session's hooks and must not forget in a restart:
        // where its agent writes the conversation, and that a Codex session's hooks run.
        [
            "ALTER TABLE sessions ADD COLUMN transcript_path TEXT",
            "ALTER TABLE sessions ADD COLUMN hooks_seen INTEGER",
        ],
        // The supervisor: its ledger of runs, summaries, ideas and thread messages.
        SupervisorStore.migration,
        // 9: what a supervisor message proposes. Databases at version 9 with exactly this
        // exist, so it keeps its number.
        SupervisorStore.actionMigration,
        // 10: the supervisor panel's global thread, the context each message was sent with.
        // Databases at version 10 with exactly this exist too.
        SupervisorStore.globalThreadMigration,
        // 11 and 12.
        //
        // How each session was launched: its agent conversation, model, effort and the CLI
        // version it started on (lifecycle), the folder it ran in and the launch arguments
        // a resume passes again (crash recovery), so a restart or resume repeats them. The
        // agent itself is `sessions.agent`.
        sessionLaunch,
        // Devices that connected through mc-relay: one row per address and key (G5). A
        // connection without a key fingerprint stores ''.
        clients,
        // 13: every table added since version 8, once more. Builds numbered the steps above
        // differently for a while (launches and clients as 9 and 10, or 10 and 11, before
        // the supervisor's later tables); each statement only creates what is missing, so a
        // database of any of them ends up with all four.
        catchUp,
        // 14: the questions Claude asks (`AskUserQuestion`) and their answers, beside their
        // decisions (`Store+Questions`).
        Store.questionsMigration,
        // 15: the sessions started from supervisor proposals (W4-FIX), so a proposal is
        // never startable twice (`SupervisorStore+Starts`).
        SupervisorStore.startsMigration,
        // 16: the names users give sessions (W4-NAME, `Store+Titles`).
        Store.titlesMigration,
        // 17: the supervisor's suggestions feed and its mutes (`SuggestionStore`).
        SuggestionStore.schema,
        // 18: structured sessions (spec R12). The session tables are reset: `sessions` is made
        // again with what a driven session needs, `session_launch` goes (its columns moved
        // into `sessions`), pending decisions expire, and decisions keep what an approval
        // card shows (`Store+Drive`).
        Store.driveMigration,
        // 19: the HEAD each project's last successful ideas run saw (`SupervisorStore`).
        SupervisorStore.ideasHeadsMigration,
        // 20: what durable sessions need of the host (`Store+Durable`): the agent request
        // behind each decision, and each session's last reported policy.
        Store.durableMigration,
        // 21: what the host must know after a restart (`Store+Restarts`): each terminal
        // window's processes, and the presence proofs already used.
        Store.restartsMigration,
        // 22: the messages handed to agents, by client id (`Store+Inputs`), so one sent again
        // after a restart is not given to its agent twice.
        Store.inputsMigration,
    ]

    static let sessionLaunch = [
        """
        CREATE TABLE IF NOT EXISTS session_launch (
            session_id TEXT PRIMARY KEY NOT NULL,
            conversation_id TEXT,
            model TEXT,
            effort TEXT,
            launched_version TEXT,
            working_directory TEXT,
            extra_arguments TEXT NOT NULL DEFAULT '[]'
        ) STRICT
        """,
    ]

    static let catchUp = SupervisorStore.actionMigration + SupervisorStore.globalThreadMigration + sessionLaunch + clients

    static let clients = [
        """
        CREATE TABLE IF NOT EXISTS clients (
            address TEXT NOT NULL,
            key_fingerprint TEXT NOT NULL,
            first_seen REAL NOT NULL,
            last_seen REAL NOT NULL,
            connections INTEGER NOT NULL,
            PRIMARY KEY (address, key_fingerprint)
        ) STRICT
        """,
    ]

    static func apply(to database: SQLiteDatabase) throws {
        let current = try database.query("PRAGMA user_version") { Int($0.int(0)) }[0]
        guard current <= all.count else {
            throw StoreError.invalid("database schema version \(current) is newer than \(all.count)")
        }
        for (offset, statements) in all.enumerated() where offset >= current {
            try database.transaction {
                for statement in statements {
                    try database.execute(statement)
                }
                // PRAGMA cannot take bound parameters; the value is a trusted integer.
                try database.execute("PRAGMA user_version = \(offset + 1)")
            }
        }
        try checkSchema(of: database)
        try Store.addAgentColumns(to: database)
    }

    /// The version number alone is not proof. Two builds once gave version 18 to different
    /// steps (the session reset, and a supervisor table): a database of the other one says
    /// "18" and still has the sessions of the terminal engine. The store refuses it rather
    /// than run on a schema it does not have.
    static func checkSchema(of database: SQLiteDatabase) throws {
        let columns = try database.query("SELECT name FROM pragma_table_info('sessions')") { try $0.text(0) }
        guard columns.contains("drive") else {
            throw StoreError.invalid("the database says schema version \(all.count), but its sessions were never reset for structured sessions")
        }
    }
}
