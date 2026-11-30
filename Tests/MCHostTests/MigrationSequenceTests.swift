import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// The one append-only migration sequence: 5 adds the status-line columns, 6 the session's
/// agent, 7 what the hooks taught the host (transcript path, hooks seen), 8 the supervisor's
/// ledger, 9 what its messages propose, 10 the context of the supervisor panel's messages,
/// 11 `session_launch` (lifecycle and crash recovery share it), 12 `clients`, 13 every
/// table since 8 once more, 14 `decision_questions` (Claude's questions and answers),
/// 15 `supervisor_proposal_starts` (sessions started from supervisor proposals), 16
/// `session_titles` (the names users give sessions), 17 `supervisor_suggestions` and
/// `supervisor_suggestion_mutes` (the suggestions feed), 18 the reset of the session tables
/// for structured sessions (`Store.driveMigration`), 19 `supervisor_ideas_heads` (the HEAD
/// scheduled ideas last saw), 20 `decision_requests` and `session_policies` (durable
/// sessions), 21 `terminal_processes`, `spent_presence` and `set_aside_folders` (what a restarted host must know),
/// 22 `sent_inputs` (messages handed to agents, by client id).
///
/// Databases exist at 8, 9 and 10 as numbered here (the builds before the lifecycle and
/// recovery work joined), and builds of that work numbered launches and clients 9 and 10,
/// then 10 and 11: each of them must open with everything and lose nothing.
struct MigrationSequenceTests {
    static let last: Int64 = 22
    static let newTables = [
        "supervisor_message_actions", "supervisor_message_contexts", "clients", "decision_questions",
        "supervisor_proposal_starts", "session_titles", "supervisor_suggestions", "supervisor_suggestion_mutes",
        "supervisor_ideas_heads", "decision_requests", "session_policies", "terminal_processes", "spent_presence", "set_aside_folders",
        "sent_inputs",
    ]

    @Test func theSequenceOnlyEverGrows() {
        #expect(Migrations.all.count == Int(Self.last))
        #expect(Migrations.all[4].allSatisfy { $0.hasPrefix("ALTER TABLE sessions ADD COLUMN") })
        #expect(Migrations.all[5] == ["ALTER TABLE sessions ADD COLUMN agent TEXT NOT NULL DEFAULT 'claude'"])
        #expect(Migrations.all[6] == [
            "ALTER TABLE sessions ADD COLUMN transcript_path TEXT",
            "ALTER TABLE sessions ADD COLUMN hooks_seen INTEGER",
        ])
        #expect(Migrations.all[7] == SupervisorStore.migration)
        #expect(Migrations.all[8] == SupervisorStore.actionMigration)
        #expect(Migrations.all[9] == SupervisorStore.globalThreadMigration)
        #expect(Migrations.all[10] == Migrations.sessionLaunch)
        #expect(Migrations.all[11] == Migrations.clients)
        #expect(Migrations.all[12] == SupervisorStore.actionMigration + SupervisorStore.globalThreadMigration
            + Migrations.sessionLaunch + Migrations.clients)
        #expect(Migrations.all[13] == Store.questionsMigration)
        #expect(Migrations.all[14] == SupervisorStore.startsMigration)
        #expect(Migrations.all[15] == Store.titlesMigration)
        #expect(Migrations.all[16] == SuggestionStore.schema)
        #expect(Migrations.all[18] == SupervisorStore.ideasHeadsMigration)
        // Everything from 8 to 17 only creates what is missing, so it is safe on any of them.
        for migration in Migrations.all[7..<17] {
            #expect(migration.allSatisfy { $0.contains("IF NOT EXISTS") })
        }
        #expect(Migrations.all[17] == Store.driveMigration)
    }

    /// Undoes migration 18's session tables on a fresh database, so a test can build a
    /// database of an earlier version from it and insert its sessions as they were at 17.
    func beforeDrive(_ raw: SQLiteDatabase) throws {
        try raw.execute("DROP TABLE sessions")
        try raw.execute(
            """
            CREATE TABLE sessions (
                id TEXT PRIMARY KEY NOT NULL, name TEXT NOT NULL, project_path TEXT NOT NULL, status TEXT NOT NULL,
                last_activity REAL NOT NULL, task TEXT, permission_mode TEXT NOT NULL DEFAULT 'rules', model TEXT,
                context_used_percent REAL, cost_usd REAL, agent TEXT NOT NULL DEFAULT 'claude', transcript_path TEXT,
                hooks_seen INTEGER
            ) STRICT
            """)
        for statement in Migrations.sessionLaunch { try raw.execute(statement) }
        try raw.execute("DROP TABLE decision_cards")
    }

    /// A scratch database file, removed with its journal files afterwards.
    func withDatabase(_ name: String, _ body: (String) throws -> Void) throws {
        let path = realTemporaryDirectory() + "/mc-migrate-\(name)-\(UUID().uuidString).sqlite"
        defer {
            for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: path + suffix) }
        }
        try body(path)
    }

    /// Rows a database at version 8 or later holds: a Codex session with what its hooks
    /// taught the host, and a supervisor run.
    func insertVersion8Rows(_ raw: SQLiteDatabase) throws {
        try raw.execute(
            """
            INSERT INTO sessions (id, name, project_path, status, last_activity, agent, transcript_path, hooks_seen)
            VALUES ('cx', 'n', '/p', 'idle', 1, 'codex', '/t/rollout-1.jsonl', 1)
            """)
        try raw.execute(
            """
            INSERT INTO supervisor_runs (id, project_path, kind, origin, model, started_at, status, charged_usd)
            VALUES ('run-1', '/p', 'summary', 'user', 'haiku', 1, 'finished', 0.25)
            """)
    }

    /// Everything is there after the upgrade: the old rows, and all new tables at work. The
    /// sessions themselves are gone (18 resets them), with their launch table.
    func expectComplete(_ path: String) throws {
        let store = try Store(path: path)
        #expect(try store.rawDatabase.query("PRAGMA user_version") { $0.int(0) } == [Self.last])
        #expect(try store.sessions().isEmpty)
        #expect(try store.rawDatabase.query(
            "SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' AND name = 'session_launch'") { $0.int(0) } == [0])
        try store.upsert(SessionInfo(
            id: "cx", name: "n", projectPath: "/p", status: .idle, lastActivity: Date(timeIntervalSince1970: 1), task: nil,
            agent: .codex, drive: .structured))
        #expect(try store.rawDatabase.query("SELECT charged_usd FROM supervisor_runs") { $0.real(0) } == [0.25])
        for table in Self.newTables {
            #expect(try store.rawDatabase.query(
                "SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' AND name = ?", [.text(table)]
            ) { $0.int(0) } == [1])
        }
        try store.saveLaunch(SessionLaunch(sessionId: "cx", conversationId: "c-1", launchedVersion: "1.0"))
        #expect(try store.launchRecord(sessionId: "cx") == LaunchRecord(
            sessionId: "cx", agent: .codex, conversationId: "c-1", workingDirectory: "/p"))
        let (_, isNew) = try store.recordClient(
            address: "100.64.0.9", keyFingerprint: nil, at: Date(timeIntervalSince1970: 5))
        #expect(isNew)
        try store.rawDatabase.execute("INSERT OR REPLACE INTO supervisor_message_actions (message_id, action) VALUES ('m', '{}')")

        // Opening it again applies nothing and loses nothing.
        let again = try Store(path: path)
        #expect(try again.rawDatabase.query("PRAGMA user_version") { $0.int(0) } == [Self.last])
        #expect(try again.launch(sessionId: "cx")?.launchedVersion == "1.0")
        #expect(try again.clients().map(\.address) == ["100.64.0.9"])
        #expect(try again.rawDatabase.query("SELECT action FROM supervisor_message_actions") { try $0.text(0) } == ["{}"])
    }

    /// The build before the supervisor's messages proposed anything: version 8, with
    /// transcript paths, hooks seen and the ledger; none of the three new tables.
    @Test func aVersion8DatabaseGetsEverything() throws {
        try withDatabase("v8") { path in
            do {
                let raw = try Store(path: path).rawDatabase
                try beforeDrive(raw)
                for table in Self.newTables + ["session_launch"] { try raw.execute("DROP TABLE \(table)") }
                try insertVersion8Rows(raw)
                try raw.execute("PRAGMA user_version = 8")
            }
            try expectComplete(path)
        }
    }

    /// The development database of the build with message actions: version 9 (with a stored
    /// action), no panel contexts, launches or clients.
    @Test func aVersion9DatabaseGetsContextsLaunchesAndClients() throws {
        try withDatabase("v9") { path in
            do {
                let raw = try Store(path: path).rawDatabase
                try beforeDrive(raw)
                for table in ["supervisor_message_contexts", "session_launch", "clients"] { try raw.execute("DROP TABLE \(table)") }
                try insertVersion8Rows(raw)
                try raw.execute("INSERT INTO supervisor_message_actions (message_id, action) VALUES ('m', '{\"kept\":1}')")
                try raw.execute("PRAGMA user_version = 9")
            }
            let upgraded = try Store(path: path)
            #expect(try upgraded.rawDatabase.query("SELECT action FROM supervisor_message_actions") { try $0.text(0) }
                == ["{\"kept\":1}"])
            try expectComplete(path)
        }
    }

    /// The development database today: version 10, where 9 is the message actions and 10
    /// the supervisor panel's contexts (one stored), and neither launches nor clients.
    @Test func theCurrentDevelopmentDatabaseAtVersion10GetsLaunchesAndClients() throws {
        try withDatabase("v10-dev") { path in
            do {
                let raw = try Store(path: path).rawDatabase
                try beforeDrive(raw)
                try raw.execute("DROP TABLE session_launch")
                try raw.execute("DROP TABLE clients")
                try insertVersion8Rows(raw)
                try raw.execute(
                    "INSERT INTO supervisor_message_contexts (message_id, context, context_label) VALUES ('g', '{}', 'Inbox')")
                try raw.execute("PRAGMA user_version = 10")
            }
            let upgraded = try Store(path: path)
            #expect(try upgraded.rawDatabase.query("SELECT context_label FROM supervisor_message_contexts") { try $0.text(0) }
                == ["Inbox"])
            try expectComplete(path)
        }
    }

    /// Builds of the lifecycle and recovery work numbered launches and clients first: 9 and
    /// 10 before the message actions existed, 10 and 11 (with a catch-up as 12) before the
    /// panel contexts. The last step gives each of them the tables it lacks.
    @Test(arguments: [(10, ["supervisor_message_actions", "supervisor_message_contexts"]), (12, ["supervisor_message_contexts"])])
    func aDatabaseThatNumberedLaunchesAndClientsFirstGetsTheRest(version: Int, missing: [String]) throws {
        try withDatabase("other-\(version)") { path in
            do {
                let store = try Store(path: path)
                let raw = store.rawDatabase
                try beforeDrive(raw)
                for table in missing { try raw.execute("DROP TABLE \(table)") }
                try insertVersion8Rows(raw)
                try raw.execute("INSERT INTO session_launch (session_id, conversation_id) VALUES ('cx', 'gone-with-its-session')")
                try raw.execute("PRAGMA user_version = \(version)")
            }
            #expect(try Store(path: path).launch(sessionId: "cx") == nil)
            try expectComplete(path)
        }
    }

    /// The database before questions: version 13 with a pending decision. It gains the
    /// table, and the decision reads as before (no question).
    /// The database before proposal starts (W4-FIX): version 14 with a supervisor idea. It
    /// gains the table; the idea reads as before (not started), then records a start.
    @Test func aVersion14DatabaseGetsTheProposalStartsTable() throws {
        let ideaId = UUID()
        try withDatabase("v14") { path in
            do {
                let store = try Store(path: path)
                try beforeDrive(store.rawDatabase)
                try store.rawDatabase.execute("DROP TABLE supervisor_proposal_starts")
                try SupervisorStore(store: store).insert(SupervisorIdea(
                    id: ideaId, projectPath: "/p", kind: .idea, title: "t", rationale: "r", proposedPrompt: nil,
                    businessLogic: false, status: .new, createdAt: Date(timeIntervalSince1970: 1)), runId: UUID())
                try store.rawDatabase.execute("PRAGMA user_version = 14")
            }
            let store = try Store(path: path)
            #expect(try store.rawDatabase.query("PRAGMA user_version") { $0.int(0) } == [Self.last])
            let ledger = SupervisorStore(store: store)
            #expect(try ledger.idea(id: ideaId)?.started == nil)
            try ledger.recordStart(ideaId, kind: .idea, projectPath: "/p", sessionId: "s", at: Date(timeIntervalSince1970: 2))
            #expect(try ledger.idea(id: ideaId)?.started?.sessionId == "s")
        }
    }

    /// The database before session names (W4-NAME): version 15 with a session. It gains the
    /// table; the session reads as before (no name), then takes one.
    @Test func aVersion15DatabaseGetsTheSessionTitlesTable() throws {
        try withDatabase("v15") { path in
            do {
                let raw = try Store(path: path).rawDatabase
                try beforeDrive(raw)
                try raw.execute("DROP TABLE session_titles")
                try insertVersion8Rows(raw)
                try raw.execute("PRAGMA user_version = 15")
            }
            let store = try Store(path: path)
            #expect(try store.rawDatabase.query("PRAGMA user_version") { $0.int(0) } == [Self.last])
            try store.upsert(SessionInfo(
                id: "cx", name: "n", projectPath: "/p", status: .idle, lastActivity: Date(timeIntervalSince1970: 1), task: nil))
            #expect(try store.sessions().map(\.title) == [nil])
            try store.setTitle("Named", sessionId: "cx")
            #expect(try store.sessions().map(\.title) == ["Named"])
        }
    }

    @Test func aVersion13DatabaseGetsTheQuestionsTable() throws {
        try withDatabase("v13") { path in
            do {
                let raw = try Store(path: path).rawDatabase
                try beforeDrive(raw)
                try raw.execute("DROP TABLE decision_questions")
                try raw.execute(
                    """
                    INSERT INTO decisions (id, session_id, request_id, tool_name, headline, detail, status, created_at)
                    VALUES ('6B1E7C64-1C0A-4C55-9E0B-3A0E3D9C7F10', 's', 'r', 'Bash', 'h', 'ls', 'pending', 1)
                    """)
                try raw.execute("PRAGMA user_version = 13")
            }
            let store = try Store(path: path)
            #expect(try store.rawDatabase.query("PRAGMA user_version") { $0.int(0) } == [Self.last])
            // It was pending for a session that 18 reset: expired, and otherwise as before.
            #expect(try store.pendingDecisions().isEmpty)
            let old = try #require(try store.decision(requestId: "r"))
            #expect(old.toolName == "Bash" && old.question == nil && old.status == .expired)
            let prompt = QuestionPrompt(items: [QuestionItem(question: "Q?", header: "", options: [], multiSelect: false)])
            try store.insert(DecisionRecord(
                id: UUID(), sessionId: "s", requestId: "r2", toolName: "AskUserQuestion", headline: "h", detail: "d",
                status: .pending, decidedBy: nil, reason: nil, createdAt: Date(), decidedAt: nil, question: prompt))
            #expect(try store.pendingDecisions().last?.question == prompt)
        }
    }

    @Test func migratingASixthSchemaDatabaseAddsEverythingSince() throws {
        try withDatabase("v6") { path in
            do {
                // A database as schema 6 left it: sessions with an agent; no transcript columns,
                // no supervisor tables, no launches, no clients.
                let raw = try Store(path: path).rawDatabase
                try beforeDrive(raw)
                for table in Self.newTables + ["session_launch", "supervisor_runs", "supervisor_summaries", "supervisor_ideas", "supervisor_messages"] {
                    try raw.execute("DROP TABLE \(table)")
                }
                try raw.execute("ALTER TABLE sessions DROP COLUMN transcript_path")
                try raw.execute("ALTER TABLE sessions DROP COLUMN hooks_seen")
                try raw.execute(
                    """
                    INSERT INTO sessions (id, name, project_path, status, last_activity, agent, model)
                    VALUES ('old', 'n', '/p', 'idle', 1, 'codex', 'gpt-5.5')
                    """)
                try raw.execute("PRAGMA user_version = 6")
            }
            let reopened = try Store(path: path)
            #expect(try reopened.rawDatabase.query("PRAGMA user_version") { $0.int(0) } == [Self.last])
            // Its session went with the reset, and a launch is only ever a stored session's.
            #expect(try reopened.sessions().isEmpty)
            #expect(try reopened.launch(sessionId: "old") == nil)
            #expect(try reopened.launchRecord(sessionId: "old") == nil)
            try reopened.saveLaunch(SessionLaunch(sessionId: "old", conversationId: "c-1", launchedVersion: "1.0"))
            try reopened.saveLaunch(LaunchRecord(sessionId: "old", agent: .codex, conversationId: "c-1", workingDirectory: "/p"))
            #expect(try reopened.launchRecord(sessionId: "old") == nil)
            // And so does the device list.
            let (device, isNew) = try reopened.recordClient(
                address: "100.64.0.9", keyFingerprint: nil, at: Date(timeIntervalSince1970: 5))
            #expect(isNew && device.connections == 1)
        }
    }

    // MARK: 18: the reset for structured sessions

    @Test func theMigrationResetsSessionTablesAndKeepsResolvedDecisions() throws {
        let (pending, resolved) = (UUID(), UUID())
        try withDatabase("v17") { path in
            do {
                let raw = try Store(path: path).rawDatabase
                try beforeDrive(raw)
                try insertVersion8Rows(raw)
                try raw.execute("INSERT INTO session_launch (session_id, conversation_id) VALUES ('cx', 'c-1')")
                try raw.execute("INSERT INTO session_titles (session_id, title) VALUES ('cx', 'Named')")
                try raw.execute(
                    """
                    INSERT INTO decisions (id, session_id, request_id, tool_name, headline, detail, status, created_at)
                    VALUES ('\(pending.uuidString)', 'cx', 'r1', 'Bash', 'h', 'ls', 'pending', 1)
                    """)
                try raw.execute(
                    """
                    INSERT INTO decisions (id, session_id, request_id, tool_name, headline, detail, status, decided_by,
                        reason, created_at, decided_at)
                    VALUES ('\(resolved.uuidString)', 'cx', 'r2', 'Bash', 'h', 'pwd', 'allowed', 'user', 'fine', 1, 2)
                    """)
                try raw.execute("PRAGMA user_version = 17")
            }
            let store = try Store(path: path)
            #expect(try store.rawDatabase.query("PRAGMA user_version") { $0.int(0) } == [Self.last])
            #expect(try store.sessions().isEmpty)
            #expect(try store.rawDatabase.query("SELECT COUNT(*) FROM session_titles") { $0.int(0) } == [0])
            #expect(try store.rawDatabase.query(
                "SELECT COUNT(*) FROM sqlite_master WHERE name = 'session_launch'") { $0.int(0) } == [0])
            let columns = Set(try store.rawDatabase.query("SELECT name FROM pragma_table_info('sessions')") { try $0.text(0) })
            #expect(columns.isSuperset(of: [
                "drive", "conversation_id", "working_directory", "effort", "pid", "pgid", "process_started_at",
                "process_executable",
            ]))
            #expect(columns.isDisjoint(with: ["transcript_path", "hooks_seen"]))
            // Nothing waits on the pending decision any more; the resolved one is untouched.
            #expect(try store.pendingDecisions().isEmpty)
            let expired = try #require(try store.decision(id: pending))
            #expect(expired.status == .expired)
            #expect(expired.reason == Store.resetReason)
            #expect(expired.decidedAt != nil)
            let kept = try #require(try store.decision(id: resolved))
            #expect(kept.status == .allowed && kept.decidedBy == .user && kept.reason == "fine")
            #expect(kept.decidedAt == Date(timeIntervalSince1970: 2))
            #expect(try store.decision(id: UUID()) == nil)
        }
    }

    /// Two builds once numbered different steps 18: this one's session reset, and another's
    /// supervisor table. A database of the other build says "18" and never had its sessions
    /// reset. It fails loudly instead of running on the terminal engine's schema.
    @Test func aDatabaseAt18WithoutTheResetIsRefused() throws {
        try withDatabase("v18-other") { path in
            do {
                let raw = try Store(path: path).rawDatabase
                try beforeDrive(raw)
                try insertVersion8Rows(raw)
                try raw.execute("PRAGMA user_version = 18")
            }
            #expect(throws: StoreError.invalid(
                "the database says schema version \(Migrations.all.count), but its sessions were never reset for structured sessions"
            )) { _ = try Store(path: path) }
        }
    }

    @Test func aSessionKeepsHowItIsDrivenItsConversationAndItsProcess() throws {
        let store = try Store(path: ":memory:")
        let session = SessionInfo(
            id: "s", name: "n", projectPath: "/p", status: .idle, lastActivity: Date(timeIntervalSince1970: 1), task: nil,
            drive: .structured)
        try store.upsert(session)
        try store.upsert(SessionInfo(id: "t", name: "n", projectPath: "/p", status: .idle, lastActivity: Date(timeIntervalSince1970: 1), task: nil))
        // One stored without a drive reads as structured too: the terminal engine is gone.
        #expect(try store.sessions().map(\.drive) == [.structured, .structured])
        try store.setDrive(.terminal, sessionId: "s")
        #expect(try store.sessions().first?.drive == .terminal)
        // A value a newer host wrote never reads as a terminal.
        try store.rawDatabase.execute("UPDATE sessions SET drive = 'hologram' WHERE id = 's'")
        #expect(try store.sessions().first?.drive == .structured)

        try store.setConversation("C-1", sessionId: "s")
        try store.setLaunchedVersion("2.1.332", sessionId: "s")
        #expect(try store.launch(sessionId: "s") == SessionLaunch(sessionId: "s", conversationId: "C-1", launchedVersion: "2.1.332"))
        #expect(try store.session(conversationId: "c-1") == "s")
        #expect(try store.session(conversationId: "c-2") == nil)
        try store.saveLaunch(LaunchRecord(sessionId: "s", agent: .claude, conversationId: "C-1", model: "opus", effort: "high", workingDirectory: "/wt"))
        #expect(try store.launchRecord(sessionId: "s") == LaunchRecord(
            sessionId: "s", agent: .claude, conversationId: "C-1", model: "opus", effort: "high", workingDirectory: "/wt"))
        #expect(try store.launchRecord(sessionId: "t")?.workingDirectory == "/p")
        #expect(try store.launch(sessionId: "s")?.launchedVersion == "2.1.332")

        let started = Date(timeIntervalSince1970: 1_800_000_000.654321)
        let identity = ProcessIdentity(pid: 4242, pgid: 4242, startedAt: started)
        try store.saveProcess(identity, executable: "/bin/claude", sessionId: "s")
        let recorded = try #require(try store.recordedProcesses().first)
        #expect(recorded.sessionId == "s" && recorded.executable == "/bin/claude")
        #expect(recorded.identity.pid == 4242 && recorded.identity.pgid == 4242)
        #expect(OrphanReaper.microseconds(recorded.identity.startedAt) == 1_800_000_000_654_321)
        // Nothing is recorded that could not be matched later; a number that is no pid names no process.
        for (odd, program) in [(identity, nil), (identity, ""), (ProcessIdentity(pid: 1, pgid: 1, startedAt: Date(timeIntervalSince1970: .nan)), "/bin/claude")] as [(ProcessIdentity, String?)] {
            try store.saveProcess(odd, executable: program, sessionId: "s")
            #expect(try store.recordedProcesses().isEmpty)
        }
        try store.saveProcess(identity, executable: "/bin/claude", sessionId: "s")
        try store.rawDatabase.execute("UPDATE sessions SET pid = 99999999999 WHERE id = 's'")
        #expect(try store.recordedProcesses().isEmpty)
        try store.rawDatabase.execute("UPDATE sessions SET pid = 7, pgid = 99999999999 WHERE id = 's'")
        #expect(try store.recordedProcesses().isEmpty)
        try store.saveProcess(nil, executable: nil, sessionId: "s")
        #expect(try store.recordedProcesses().isEmpty)
        try store.removeSession(id: "s")
        #expect(try store.launch(sessionId: "s") == nil)
    }

    @Test func aDecisionKeepsWhatItsCardShowsAndFailsClosedWhenThatCannotBeRead() throws {
        let store = try Store(path: ":memory:")
        let form = FormPrompt(message: "Token?", fields: [], url: "https://example.com/auth")
        func record(_ request: String, notes: [String] = [], form: FormPrompt? = nil, plan: String? = nil, scope: Bool = false) -> DecisionRecord {
            DecisionRecord(
                id: UUID(), sessionId: "s", requestId: request, toolName: "Bash", headline: "h", detail: "d", status: .pending,
                decidedBy: nil, reason: nil, createdAt: Date(timeIntervalSince1970: 1), decidedAt: nil, plan: plan, form: form,
                offersSessionScope: scope, notes: notes)
        }
        let full = record("r1", notes: ["in background", "timeout 600 s"], form: form, plan: "# Plan", scope: true)
        let plain = record("r2")
        let planned = record("r3", plan: "# Only a plan")
        try store.insert(full)
        try store.insert(plain)
        try store.insert(planned)
        #expect(try store.decision(id: planned.id) == planned)
        #expect(try store.decision(id: full.id) == full)
        #expect(try store.decision(id: plain.id) == plain)
        // Notes or a form that no longer decode: the card would show less than was asked,
        // so the record can only be denied, and offers nothing for the session.
        try store.rawDatabase.execute("UPDATE decision_cards SET notes = 'not json' WHERE decision_id = '\(full.id.uuidString)'")
        let damaged = try #require(try store.decision(id: full.id))
        #expect(damaged.detailTruncated && !damaged.offersSessionScope && damaged.notes.isEmpty && damaged.form == form)
        try store.rawDatabase.execute("UPDATE decision_cards SET notes = NULL, form = '{' WHERE decision_id = '\(full.id.uuidString)'")
        let formless = try #require(try store.decision(id: full.id))
        #expect(formless.detailTruncated && !formless.offersSessionScope && formless.form == nil)
        // A plain decision has no card, and a pruned decision's card goes with it.
        #expect(try store.rawDatabase.query("SELECT COUNT(*) FROM decision_cards") { $0.int(0) } == [2])
        _ = try store.resolve(id: full.id, verdict: .deny, by: .user, reason: nil, at: Date(timeIntervalSince1970: 2))
        #expect(try store.pruneDecisions(resolvedBefore: Date(timeIntervalSince1970: 3)) == 1)
        #expect(try store.rawDatabase.query("SELECT decision_id FROM decision_cards") { try $0.text(0) } == [planned.id.uuidString])
        // The migration can run again on its own result: what was pending expires, as the first time.
        for statement in Store.driveMigration { try store.rawDatabase.execute(statement) }
        #expect(try store.decision(id: plain.id)?.status == .expired)
    }

    @Test func aDatabaseThatRanTheFirstFormOfVersion20GetsTheAgentColumns() throws {
        try withDatabase("durable20") { path in
            do {
                let raw = try Store(path: path).rawDatabase
                // The first form of 20: links without the agent that asked.
                try raw.execute("DROP TABLE decision_requests")
                try raw.execute("""
                    CREATE TABLE decision_requests (
                        decision_id TEXT PRIMARY KEY NOT NULL, session_id TEXT NOT NULL,
                        agent_request_id TEXT NOT NULL, digest TEXT
                    ) STRICT
                    """)
                try raw.execute("INSERT INTO decision_requests VALUES ('11111111-1111-4111-8111-111111111111', 's', 'r1', NULL)")
            }
            let store = try Store(path: path)
            let columns = try store.rawDatabase.query("SELECT name FROM pragma_table_info('decision_requests')") { try $0.text(0) }
            #expect(Set(Store.agentColumns).isSubset(of: Set(columns)))
            // The old link is kept and names no process, so it matches nothing.
            #expect(try store.rawDatabase.query("SELECT agent_pid FROM decision_requests") { $0.optionalInt(0) } == [nil])
            // Opening it again changes nothing.
            #expect(try Store(path: path).rawDatabase.query("SELECT COUNT(*) FROM decision_requests") { $0.int(0) } == [1])
            // A database without the table at all gets nothing: no table is made here.
            let raw = try Store(path: ":memory:").rawDatabase
            try raw.execute("DROP TABLE decision_requests")
            try Store.addAgentColumns(to: raw)
            #expect(try raw.query("SELECT name FROM pragma_table_info('decision_requests')") { try $0.text(0) }.isEmpty)
        }
    }
}
