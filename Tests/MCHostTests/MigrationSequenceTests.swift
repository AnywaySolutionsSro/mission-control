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
/// `supervisor_suggestion_mutes` (the suggestions feed), 18 `supervisor_ideas_heads` (the HEAD
/// scheduled ideas last saw).
///
/// Databases exist at 8, 9 and 10 as numbered here (the builds before the lifecycle and
/// recovery work joined), and builds of that work numbered launches and clients 9 and 10,
/// then 10 and 11: each of them must open with everything and lose nothing.
struct MigrationSequenceTests {
    static let last: Int64 = 18
    static let newTables = [
        "supervisor_message_actions", "supervisor_message_contexts", "session_launch", "clients", "decision_questions",
        "supervisor_proposal_starts", "session_titles", "supervisor_suggestions", "supervisor_suggestion_mutes",
        "supervisor_ideas_heads",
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
        #expect(Migrations.all[17] == SupervisorStore.ideasHeadsMigration)
        // Everything from 8 on only creates what is missing, so it is safe on any of them.
        for migration in Migrations.all[7...] {
            #expect(migration.allSatisfy { $0.contains("IF NOT EXISTS") })
        }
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

    /// Everything is there after the upgrade: the old rows, and all three new tables at work.
    func expectComplete(_ path: String) throws {
        let store = try Store(path: path)
        #expect(try store.rawDatabase.query("PRAGMA user_version") { $0.int(0) } == [Self.last])
        #expect(try store.sessions().map(\.id) == ["cx"])
        #expect(try store.transcriptPath(sessionId: "cx") == "/t/rollout-1.jsonl")
        #expect(try store.sessionsWithHooksSeen() == ["cx"])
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
                for table in Self.newTables { try raw.execute("DROP TABLE \(table)") }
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
                for table in missing { try raw.execute("DROP TABLE \(table)") }
                try insertVersion8Rows(raw)
                try store.saveLaunch(SessionLaunch(sessionId: "cx", conversationId: "kept", launchedVersion: "0.9"))
                try raw.execute("PRAGMA user_version = \(version)")
            }
            #expect(try Store(path: path).launch(sessionId: "cx")?.conversationId == "kept")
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
                try raw.execute("DROP TABLE session_titles")
                try insertVersion8Rows(raw)
                try raw.execute("PRAGMA user_version = 15")
            }
            let store = try Store(path: path)
            #expect(try store.rawDatabase.query("PRAGMA user_version") { $0.int(0) } == [Self.last])
            #expect(try store.sessions().map(\.title) == [nil])
            try store.setTitle("Named", sessionId: "cx")
            #expect(try store.sessions().map(\.title) == ["Named"])
        }
    }

    @Test func aVersion13DatabaseGetsTheQuestionsTable() throws {
        try withDatabase("v13") { path in
            do {
                let raw = try Store(path: path).rawDatabase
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
            let old = try #require(try store.pendingDecisions().first)
            #expect(old.toolName == "Bash" && old.question == nil)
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
                for table in Self.newTables + ["supervisor_runs", "supervisor_summaries", "supervisor_ideas", "supervisor_messages"] {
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
            let old = try #require(try reopened.sessions().first)
            #expect(old.id == "old" && old.agent == .codex && old.model == "gpt-5.5")
            #expect(try reopened.transcriptPath(sessionId: "old") == nil)

            // Both views of a launch work on the migrated table.
            #expect(try reopened.launch(sessionId: "old") == nil)
            #expect(try reopened.launchRecord(sessionId: "old") == nil)
            try reopened.saveLaunch(SessionLaunch(sessionId: "old", conversationId: "c-1", launchedVersion: "1.0"))
            #expect(try reopened.launchRecord(sessionId: "old") == LaunchRecord(
                sessionId: "old", agent: .codex, conversationId: "c-1", workingDirectory: "/p"))
            // And so does the device list.
            let (device, isNew) = try reopened.recordClient(
                address: "100.64.0.9", keyFingerprint: nil, at: Date(timeIntervalSince1970: 5))
            #expect(isNew && device.connections == 1)
        }
    }
}
