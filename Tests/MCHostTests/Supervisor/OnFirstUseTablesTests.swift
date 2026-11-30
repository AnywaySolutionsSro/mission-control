import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// ZF2 (engine audit): the assistant's tables (A6: proposals, brief starts and revisions, the
/// board; A16: grants, their uses and audit; ZF2: the timeline's message authors) are made on
/// first use with `IF NOT EXISTS`, not as numbered migrations. On a database made before them
/// (every numbered migration applied, none of these tables) every store works from its first
/// call, and calling again changes nothing.
@Suite struct OnFirstUseTablesTests {
    static let tables = [
        "supervisor_proposals", "supervisor_brief_starts", "supervisor_brief_revisions", "supervisor_goals", "supervisor_steps",
        "supervisor_goal_order", "supervisor_grants", "supervisor_grant_uses", "supervisor_grant_errors", "supervisor_audit",
        "timeline_authors",
    ]

    func tables(_ store: Store) throws -> Set<String> {
        Set(try store.rawDatabase.query("SELECT name FROM sqlite_master WHERE type = 'table'") { try $0.text(0) })
    }

    @Test func anOlderDatabaseGetsTheTablesOnFirstUse() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("zf2-old-db-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = folder.appendingPathComponent("old.sqlite").path
        // An older host's database: the numbered migrations, none of the on-first-use tables.
        do {
            let old = try Store(path: path)
            #expect(try tables(old).isDisjoint(with: Self.tables))
            let version = try old.rawDatabase.query("PRAGMA user_version") { Int($0.int(0)) }.first
            #expect(version == Migrations.all.count)
        }
        let store = try Store(path: path)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(try ProposalStore(store: store).open().isEmpty)
        #expect(try BoardStore(store: store).board().isEmpty)
        #expect(try GrantStore(store: store).live(now: now).isEmpty)
        #expect(try AuditStore(store: store).latest(limit: 1).isEmpty)
        #expect(try TimelineAuthorStore(store: store).marks(sessionId: "s").isEmpty)
        #expect(try tables(store).isSuperset(of: Self.tables))
        // Writes work at once, and a second start (the same calls again) keeps what was written.
        try TimelineAuthorStore(store: store).mark(.supervisor, sessionId: "s", itemId: "m", at: now)
        try ProposalStore(store: store).prepare()
        let again = try Store(path: path)
        #expect(try TimelineAuthorStore(store: again).marks(sessionId: "s").map(\.itemId) == ["m"])
        #expect(try again.rawDatabase.query("PRAGMA user_version") { Int($0.int(0)) }.first == Migrations.all.count)
    }
}
