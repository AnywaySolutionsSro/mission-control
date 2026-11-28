import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// The one append-only migration sequence: 5 adds the status-line columns, 6 the session's
/// agent, 7 `session_launch` (lifecycle and crash recovery share it), 8 `clients`.
struct MigrationSequenceTests {
    @Test func theSequenceOnlyEverGrows() {
        #expect(Migrations.all.count == 8)
        #expect(Migrations.all[4].allSatisfy { $0.hasPrefix("ALTER TABLE sessions ADD COLUMN") })
        #expect(Migrations.all[5] == ["ALTER TABLE sessions ADD COLUMN agent TEXT NOT NULL DEFAULT 'claude'"])
        #expect(Migrations.all[6].count == 1)
        #expect(Migrations.all[6][0].contains("CREATE TABLE IF NOT EXISTS session_launch"))
        #expect(Migrations.all[7].count == 1)
        #expect(Migrations.all[7][0].contains("CREATE TABLE IF NOT EXISTS clients"))
    }

    @Test func migratingASixthSchemaDatabaseAddsLaunchesAndClients() throws {
        let path = realTemporaryDirectory() + "/mc-migrate-v6-\(UUID().uuidString).sqlite"
        defer {
            for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: path + suffix) }
        }
        do {
            // A database as schema 6 left it: sessions with an agent, no launches, no clients.
            let raw = try Store(path: path).rawDatabase
            try raw.execute("DROP TABLE session_launch")
            try raw.execute("DROP TABLE clients")
            try raw.execute(
                """
                INSERT INTO sessions (id, name, project_path, status, last_activity, agent, model)
                VALUES ('old', 'n', '/p', 'idle', 1, 'codex', 'gpt-5.5')
                """)
            try raw.execute("PRAGMA user_version = 6")
        }
        let reopened = try Store(path: path)
        #expect(try reopened.rawDatabase.query("PRAGMA user_version") { $0.int(0) } == [8])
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
        #expect(try again.rawDatabase.query("PRAGMA user_version") { $0.int(0) } == [8])
        #expect(try again.launch(sessionId: "old")?.launchedVersion == "1.0")
        #expect(try again.clients().map(\.address) == ["100.64.0.9"])
    }
}
