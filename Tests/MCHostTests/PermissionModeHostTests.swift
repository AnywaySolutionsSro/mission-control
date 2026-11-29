import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// Each session starts Claude Code in the permission mode the user chose, keeps that mode
/// in the store, and reports it in snapshots and events.
@Suite struct PermissionModeHostTests {
    @Test(arguments: [
        (PermissionMode.rules, "default"),
        (.acceptEdits, "acceptEdits"),
        (.plan, "plan"),
        (.bypass, "bypassPermissions"),
    ])
    func eachModeMapsToClaudesFlag(_ mode: PermissionMode, _ value: String) {
        #expect(ClaudeCommand.permissionModeValue(for: mode) == value)
        let settings = URL(fileURLWithPath: "/s/x.json")
        let id = "0f8e2c1a-6b1d-4c4e-9a37-5d2f1e8b7c90"
        #expect(ClaudeCommand.arguments(claudePath: "/c", sessionId: id, settings: settings, mode: mode, prompt: "-rf now") == [
            "/c", "--settings", "/s/x.json", "--permission-mode", value, "--session-id", id, "--", "-rf now",
        ])
        #expect(ClaudeCommand.arguments(claudePath: "/c", sessionId: id, settings: settings, mode: mode, prompt: nil) == [
            "/c", "--settings", "/s/x.json", "--permission-mode", value, "--session-id", id,
        ])
    }

    @Test(arguments: [
        (PermissionMode?.none, PermissionMode.rules, "default"),
        (.rules, .rules, "default"),
        (.acceptEdits, .acceptEdits, "acceptEdits"),
        (.bypass, .bypass, "bypassPermissions"),
    ])
    func startSessionLaunchesClaudeInTheChosenMode(
        _ requested: PermissionMode?, _ stored: PermissionMode, _ flag: String
    ) async throws {
        try await withHarness { h in
            let recorder = await h.subscribe()
            let replies = await h.engine.handle(
                .startSession(projectPath: h.projectPath, prompt: "fix the bug", permissionMode: requested))
            #expect(replies.isEmpty)
            let session = try #require(try h.store.sessions().first)
            #expect(session.permissionMode == stored)
            let settings = h.paths.settingsDir.appendingPathComponent(session.id + ".json")
            let call = try #require(h.runner.calls.first)
            #expect(Array(call.suffix(9)) == [
                "/opt/claude/bin/claude", "--settings", settings.path, "--permission-mode", flag,
                "--session-id", session.id, "--", "fix the bug",
            ])
            #expect(await recorder.waitFor { $0.contains { $0.updatedSession?.permissionMode == stored } })
        }
    }

    @Test func theModeSurvivesStatusChangesAndReachesSnapshots() async throws {
        try await withHarness { h in
            _ = await h.engine.handle(.startSession(projectPath: h.projectPath, prompt: nil, permissionMode: .bypass))
            let id = try #require(try h.store.sessions().first?.id)
            _ = await h.engine.handleHook(h.event(.stop, session: id))
            let idle = try #require(try h.session(id))
            #expect(idle.status == .idle)
            #expect(idle.permissionMode == .bypass)
            let recorder = await h.subscribe()
            #expect(await recorder.waitFor { events in
                events.contains { event in
                    guard case .snapshot(let sessions, _, _, _) = event else { return false }
                    return sessions.map(\.permissionMode) == [.bypass]
                }
            })
        }
    }

    @Test func theStoreKeepsEachSessionsMode() throws {
        let store = try Store(path: ":memory:")
        for (index, mode) in PermissionMode.allCases.enumerated() {
            try store.upsert(SessionInfo(
                id: "s-\(index)", name: "n-\(index)", projectPath: "/p", status: .working,
                lastActivity: Date(timeIntervalSince1970: 1), task: nil, permissionMode: mode))
        }
        #expect(try store.sessions().map(\.permissionMode) == PermissionMode.allCases)
        // An upsert changes the mode with everything else.
        try store.upsert(SessionInfo(
            id: "s-0", name: "n-0", projectPath: "/p", status: .idle,
            lastActivity: Date(timeIntervalSince1970: 2), task: nil, permissionMode: .acceptEdits))
        #expect(try store.sessions().first?.permissionMode == .acceptEdits)
    }

    @Test func anUnknownStoredModeIsCorrupt() throws {
        let store = try Store(path: ":memory:")
        try store.rawDatabase.execute(
            "INSERT INTO sessions (id, name, project_path, status, last_activity, permission_mode) VALUES ('s', 'n', '/p', 'idle', 1, 'yolo')")
        #expect(throws: StoreError.self) { try store.sessions() }
    }

    /// A database from before the column keeps its sessions; they ask through the rules.
    @Test func migratingASecondSchemaDatabaseGivesItsSessionsTheRules() throws {
        let path = realTemporaryDirectory() + "/mc-migrate-mode-\(UUID().uuidString).sqlite"
        defer {
            for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: path + suffix) }
        }
        do {
            let raw = try Store(path: path).rawDatabase
            try raw.execute("DROP TABLE sessions")
            try raw.execute("DROP TABLE session_launch")
            for statement in Migrations.all[0] where statement.contains("CREATE TABLE sessions") {
                try raw.execute(statement)
            }
            try raw.execute(
                "INSERT INTO sessions (id, name, project_path, status, last_activity) VALUES ('old', 'n', '/p', 'idle', 1)")
            try raw.execute("PRAGMA user_version = 2")
        }
        let reopened = try Store(path: path)
        let old = try #require(try reopened.sessions().first)
        #expect(old.id == "old")
        #expect(old.permissionMode == .rules)
        #expect(try reopened.rawDatabase.query("PRAGMA user_version") { $0.int(0) } == [Int64(Migrations.all.count)])
    }
}
