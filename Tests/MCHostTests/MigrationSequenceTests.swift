import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// The one append-only migration sequence: 5 adds the status-line columns, 6 the session's
/// agent, 7 what the hooks taught the host (transcript path, hooks seen), 8 the supervisor's
/// ledger, 9 `session_launch` (lifecycle and crash recovery share it), 10 `clients`.
struct MigrationSequenceTests {
    @Test func theSequenceOnlyEverGrows() {
        #expect(Migrations.all.count == 10)
        #expect(Migrations.all[4].allSatisfy { $0.hasPrefix("ALTER TABLE sessions ADD COLUMN") })
        #expect(Migrations.all[5] == ["ALTER TABLE sessions ADD COLUMN agent TEXT NOT NULL DEFAULT 'claude'"])
        #expect(Migrations.all[6] == [
            "ALTER TABLE sessions ADD COLUMN transcript_path TEXT",
            "ALTER TABLE sessions ADD COLUMN hooks_seen INTEGER",
        ])
        #expect(Migrations.all[7] == SupervisorStore.migration)
        #expect(Migrations.all[8].count == 1)
        #expect(Migrations.all[8][0].contains("CREATE TABLE IF NOT EXISTS session_launch"))
        #expect(Migrations.all[9].count == 1)
        #expect(Migrations.all[9][0].contains("CREATE TABLE IF NOT EXISTS clients"))
    }

    /// The database of the build before this sequence was joined: version 8 with transcript
    /// paths, hooks seen and the supervisor's ledger, and neither launches nor clients. Its
    /// rows survive and both new tables arrive.
    @Test func migratingAnEighthSchemaDatabaseKeepsItsRowsAndAddsLaunchesAndClients() throws {
        let path = realTemporaryDirectory() + "/mc-migrate-v8-\(UUID().uuidString).sqlite"
        defer {
            for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: path + suffix) }
        }
        do {
            let store = try Store(path: path)
            let raw = store.rawDatabase
            try raw.execute("DROP TABLE session_launch")
            try raw.execute("DROP TABLE clients")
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
            try raw.execute("PRAGMA user_version = 8")
        }
        let reopened = try Store(path: path)
        #expect(try reopened.rawDatabase.query("PRAGMA user_version") { $0.int(0) } == [10])
        // What version 8 held is all still there.
        #expect(try reopened.sessions().map(\.id) == ["cx"])
        #expect(try reopened.transcriptPath(sessionId: "cx") == "/t/rollout-1.jsonl")
        #expect(try reopened.sessionsWithHooksSeen() == ["cx"])
        #expect(try reopened.rawDatabase.query("SELECT charged_usd FROM supervisor_runs") { $0.real(0) } == [0.25])
        // And the new tables work.
        try reopened.saveLaunch(SessionLaunch(sessionId: "cx", conversationId: "c-1", launchedVersion: "1.0"))
        #expect(try reopened.launchRecord(sessionId: "cx") == LaunchRecord(
            sessionId: "cx", agent: .codex, conversationId: "c-1", workingDirectory: "/p"))
        let (_, isNew) = try reopened.recordClient(
            address: "100.64.0.9", keyFingerprint: nil, at: Date(timeIntervalSince1970: 5))
        #expect(isNew)

        // Opening it again applies nothing and loses nothing.
        let again = try Store(path: path)
        #expect(try again.rawDatabase.query("PRAGMA user_version") { $0.int(0) } == [10])
        #expect(try again.launch(sessionId: "cx")?.launchedVersion == "1.0")
        #expect(try again.transcriptPath(sessionId: "cx") == "/t/rollout-1.jsonl")
    }

    @Test func migratingASixthSchemaDatabaseAddsLaunchesAndClients() throws {
        let path = realTemporaryDirectory() + "/mc-migrate-v6-\(UUID().uuidString).sqlite"
        defer {
            for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: path + suffix) }
        }
        do {
            // A database as schema 6 left it: sessions with an agent; no transcript columns,
            // no supervisor ledger, no launches, no clients.
            let raw = try Store(path: path).rawDatabase
            try raw.execute("DROP TABLE session_launch")
            try raw.execute("DROP TABLE clients")
            try raw.execute("ALTER TABLE sessions DROP COLUMN transcript_path")
            try raw.execute("ALTER TABLE sessions DROP COLUMN hooks_seen")
            for table in ["supervisor_runs", "supervisor_summaries", "supervisor_ideas", "supervisor_messages"] {
                try raw.execute("DROP TABLE \(table)")
            }
            try raw.execute(
                """
                INSERT INTO sessions (id, name, project_path, status, last_activity, agent, model)
                VALUES ('old', 'n', '/p', 'idle', 1, 'codex', 'gpt-5.5')
                """)
            try raw.execute("PRAGMA user_version = 6")
        }
        let reopened = try Store(path: path)
        #expect(try reopened.rawDatabase.query("PRAGMA user_version") { $0.int(0) } == [10])
        let old = try #require(try reopened.sessions().first)
        #expect(old.id == "old" && old.agent == .codex && old.model == "gpt-5.5")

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

        // Opening it again applies nothing and loses nothing.
        let again = try Store(path: path)
        #expect(try again.rawDatabase.query("PRAGMA user_version") { $0.int(0) } == [10])
        #expect(try again.launch(sessionId: "old")?.launchedVersion == "1.0")
        #expect(try again.clients().map(\.address) == ["100.64.0.9"])
    }
}
