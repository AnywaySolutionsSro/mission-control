import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// Each session starts Claude Code in the permission mode the user chose, keeps that mode
/// in the store, and reports it in snapshots and events.
@Suite struct PermissionModeHostTests {
    @Test func theModeSurvivesStatusChangesAndReachesSnapshots() async throws {
        try await withHarness { h in
            let id = try h.addSession().id
            try h.store.upsert(try #require(try h.session(id)).with(permissionMode: .bypass))
            _ = await h.engine.setStatus(of: id, to: .idle)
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
