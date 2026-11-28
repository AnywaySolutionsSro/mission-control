import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// F4, F1 and F10: the store keeps why a decision escalated and whether its detail was cut,
/// and lists the latest resolved decisions.
@Suite struct StoreFinalWaveTests {
    private func record(
        _ index: Int, status: DecisionStatus = .pending, decidedAt: Double? = nil,
        ruleReason: String? = nil, detailTruncated: Bool = false
    ) -> DecisionRecord {
        DecisionRecord(
            id: UUID(), sessionId: "s1", requestId: "r-\(index)", toolName: "Bash", headline: "h\(index)",
            detail: "d", status: status, decidedBy: status == .pending ? nil : .rule("read-only-tool"), reason: nil,
            createdAt: Date(timeIntervalSince1970: 1_700_000_000 + Double(index)),
            decidedAt: decidedAt.map { Date(timeIntervalSince1970: $0) },
            ruleReason: ruleReason, detailTruncated: detailTruncated
        )
    }

    @Test func ruleReasonAndTruncationRoundTrip() throws {
        let store = try Store(path: ":memory:")
        let escalated = record(1, ruleReason: "git push", detailTruncated: true)
        try store.insert(escalated)
        #expect(try store.decision(requestId: "r-1") == escalated)
        let resolved = try #require(try store.resolve(id: escalated.id, verdict: .deny, by: .user, reason: "no", at: Date(timeIntervalSince1970: 1_700_000_100)))
        #expect(resolved.ruleReason == "git push")
        #expect(resolved.detailTruncated)
        #expect(resolved.reason == "no")
    }

    @Test func recentResolvedIsNewestFirstAndBounded() throws {
        let store = try Store(path: ":memory:")
        try store.insert(record(0))
        for index in 1...5 {
            try store.insert(record(index, status: .allowed, decidedAt: 1_700_000_000 + Double(index * 10)))
        }
        let latest = try store.recentResolved(limit: 3)
        #expect(latest.map(\.requestId) == ["r-5", "r-4", "r-3"])
        #expect(try store.recentResolved(limit: 0).isEmpty)
    }

    /// A database written by the first schema gains the columns with neutral values.
    @Test func migratingAnOlderDatabaseKeepsItsDecisions() throws {
        let path = realTemporaryDirectory() + "/mc-migrate-\(UUID().uuidString).sqlite"
        defer {
            for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: path + suffix) }
        }
        do {
            let store = try Store(path: path)
            let raw = store.rawDatabase
            // Back to schema 1: drop the new columns' tables and recreate them as they were.
            try raw.execute("DROP TRIGGER decisions_no_delete")
            try raw.execute("DROP TRIGGER decisions_immutable_once_resolved")
            try raw.execute("DROP TABLE decisions")
            try raw.execute("DROP TABLE sessions")
            try raw.execute("DROP TABLE session_launch")
            for statement in Migrations.all[0] where statement.contains("decisions") || statement.contains("TABLE sessions") {
                try raw.execute(statement)
            }
            try raw.execute(
                """
                INSERT INTO decisions (id, session_id, request_id, tool_name, headline, detail, status, created_at)
                VALUES ('11111111-2222-3333-4444-555555555555', 's1', 'old', 'Bash', 'h', 'd', 'pending', 1)
                """)
            try raw.execute("PRAGMA user_version = 1")
        }
        let reopened = try Store(path: path)
        let old = try #require(try reopened.decision(requestId: "old"))
        #expect(old.ruleReason == nil)
        #expect(!old.detailTruncated)
        #expect(try reopened.rawDatabase.query("PRAGMA user_version") { $0.int(0) } == [Int64(Migrations.all.count)])
    }
}
