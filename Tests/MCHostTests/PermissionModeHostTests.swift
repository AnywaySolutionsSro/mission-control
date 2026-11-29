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

    @Test func theModeSurvivesStatusChangesAndReachesSnapshots() async throws {
        try await withHarness { h in
            _ = await h.startInTerminal(mode: .bypass)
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

}
