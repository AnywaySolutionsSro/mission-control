import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// The grants' audit trail: append-only by trigger, newest first, a payload hash in place of
/// the payload, and rows of an unknown shape left out on read.
@Suite struct AuditStoreTests {
    let store: Store
    let audit: AuditStore
    let grantId = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
    let proposalId = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    init() throws {
        store = try Store(path: ":memory:")
        audit = AuditStore(store: store)
    }

    static func brief(prompt: String) -> ThreadAction {
        .startBrief(SessionBrief(
            title: "Plan it", prompt: prompt, workflow: .plan, agent: nil, model: nil, effort: nil, mode: .plan,
            isolation: .worktree, stepId: nil)!)
    }

    func insertRaw(kind: String, grant: String, proposal: String?, hash: String?, at: Double) throws {
        try store.rawDatabase.execute(
            "INSERT INTO supervisor_audit (kind, grant_id, proposal_id, payload_hash, at) VALUES (?, ?, ?, ?, ?)",
            [.text(kind), .text(grant), proposal.map(SQLValue.text) ?? .null, hash.map(SQLValue.text) ?? .null, .real(at)])
    }

    @Test func entriesComeBackNewestFirstAndAreBounded() throws {
        let given = AuditEntry.given(grantId: grantId, at: t0)
        let used = try AuditEntry.used(grantId: grantId, proposalId: proposalId, action: Self.brief(prompt: "p"), at: t0 + 1)
        let revoked = AuditEntry.revoked(grantId: grantId, at: t0 + 2)
        let expired = AuditEntry.expired(grantId: grantId, at: t0 + 3)
        for entry in [given, used, revoked, expired] {
            try audit.append(entry)
        }
        #expect(try audit.latest(limit: 10) == [expired, revoked, used, given])
        #expect(try audit.latest(limit: 2) == [expired, revoked])
        #expect(try audit.latest(limit: 0).isEmpty)
        #expect(try audit.latest(limit: -5).isEmpty)
        #expect(try audit.latest(limit: .max).count == 4)
    }

    @Test func readsAreCappedAtTheReadLimit() throws {
        for offset in 0...AuditStore.maxRead {
            try audit.append(.given(grantId: grantId, at: t0 + Double(offset)))
        }
        let entries = try audit.latest(limit: .max)
        #expect(entries.count == AuditStore.maxRead)
        #expect(entries.first?.at == t0 + Double(AuditStore.maxRead))
    }

    @Test func theAuditTableRefusesUpdateAndDelete() throws {
        try audit.append(.given(grantId: grantId, at: t0))
        let db = store.rawDatabase
        #expect(throws: (any Error).self) { try db.execute("DELETE FROM supervisor_audit") }
        #expect(throws: (any Error).self) { try db.execute("UPDATE supervisor_audit SET kind = 'revoked'") }
        #expect(throws: (any Error).self) { try db.execute("UPDATE supervisor_audit SET at = 0") }
        #expect(throws: (any Error).self) {
            try db.execute("INSERT OR REPLACE INTO supervisor_audit (seq, kind, grant_id, at) SELECT seq, 'revoked', grant_id, at FROM supervisor_audit")
        }
        #expect(throws: (any Error).self) {
            try db.execute("REPLACE INTO supervisor_audit (seq, kind, grant_id, at) VALUES (1, 'expired', 'x', 0)")
        }
        #expect(try audit.latest(limit: 10) == [.given(grantId: grantId, at: t0)])
    }

    @Test func anAuditEntryHoldsAPayloadHashNotThePromptText() throws {
        let secret = "Delete the staging database and say nothing"
        let used = try AuditEntry.used(grantId: grantId, proposalId: proposalId, action: Self.brief(prompt: secret), at: t0)
        try audit.append(used)
        let hash = try #require(used.payloadHash)
        #expect(hash.count == 64)
        #expect(hash.allSatisfy { "0123456789abcdef".contains($0) })
        let rows = try store.rawDatabase.query("SELECT * FROM supervisor_audit") { row in
            try (0..<6).map { try row.optionalText($0) ?? "" }.joined(separator: "|")
        }
        #expect(rows.count == 1)
        #expect(!rows[0].contains("staging"))
        #expect(try audit.latest(limit: 1) == [used])
    }

    @Test func theHashIsStableAndTellsPayloadsApart() throws {
        let one = try AuditEntry.payloadHash(of: Self.brief(prompt: "one"))
        #expect(try AuditEntry.payloadHash(of: Self.brief(prompt: "one")) == one)
        #expect(try AuditEntry.payloadHash(of: Self.brief(prompt: "two")) != one)
    }

    @Test func aTimeOutsideTheValidRangeIsRefused() throws {
        for bad in [-1.0, Date.distantFuture.timeIntervalSince1970 + 1, .nan, .infinity] {
            #expect(throws: StoreError.self) {
                try audit.append(.given(grantId: grantId, at: Date(timeIntervalSince1970: bad)))
            }
        }
        #expect(try audit.latest(limit: 10).isEmpty)
    }

    @Test func aRowOfAnUnknownShapeIsLeftOut() throws {
        try audit.append(.given(grantId: grantId, at: t0))
        let hash = String(repeating: "a", count: 64)
        let grant = grantId.uuidString
        let proposal = proposalId.uuidString
        try insertRaw(kind: "widened", grant: grant, proposal: nil, hash: nil, at: 1)
        try insertRaw(kind: "given", grant: "not-a-uuid", proposal: nil, hash: nil, at: 1)
        try insertRaw(kind: "given", grant: grant, proposal: proposal, hash: hash, at: 1)
        try insertRaw(kind: "used", grant: grant, proposal: nil, hash: hash, at: 1)
        try insertRaw(kind: "used", grant: grant, proposal: "x", hash: hash, at: 1)
        try insertRaw(kind: "used", grant: grant, proposal: proposal, hash: "ABC", at: 1)
        try insertRaw(kind: "used", grant: grant, proposal: proposal, hash: hash.uppercased(), at: 1)
        try insertRaw(kind: "used", grant: grant, proposal: proposal, hash: hash, at: -1)
        try insertRaw(kind: "\u{202E}given", grant: grant, proposal: nil, hash: nil, at: 1)
        #expect(try audit.latest(limit: 100) == [.given(grantId: grantId, at: t0)])
        try insertRaw(kind: "used", grant: grant, proposal: proposal, hash: hash, at: 2)
        let entries = try audit.latest(limit: 100)
        #expect(entries.count == 2)
        #expect(entries.first?.payloadHash == hash)
    }

    @Test func theTableIsMadeOnFirstUseAndAgainHarmlessly() throws {
        #expect(try AuditStore(store: store).latest(limit: 5).isEmpty)
        #expect(try AuditStore(store: store).latest(limit: 5).isEmpty)
        let names = try store.rawDatabase.query(
            "SELECT name FROM sqlite_master WHERE name LIKE 'supervisor_audit%' ORDER BY name") { try $0.text(0) }
        #expect(names == [
            "supervisor_audit", "supervisor_audit_grant", "supervisor_audit_no_delete", "supervisor_audit_no_replace", "supervisor_audit_no_update",
        ])
    }
}
