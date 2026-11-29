import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// The grants table: only `give` creates a grant, with its audit row in the same transaction;
/// a grant never stretches past its limits, expiry or revoke; triggers keep its terms fixed.
@Suite struct GrantStoreTests {
    let store: Store
    let grants: GrantStore
    let audit: AuditStore
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    static let project = "/projects/example"

    init() throws {
        store = try Store(path: ":memory:")
        grants = GrantStore(store: store)
        audit = AuditStore(store: store)
    }

    static func uuid(_ byte: UInt8) -> UUID {
        UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, byte))
    }

    static func draft(
        _ scope: SupervisorGrant.Scope = .startSessions(max: 3, modes: [.plan], worktreeOnly: true),
        project: String = project, hours: Double = 2
    ) -> GrantDraft? {
        GrantDraft(scope: scope, projectPath: project, goalId: uuid(40), durationSeconds: Int(hours * 3_600))
    }

    @discardableResult
    func give(_ scope: SupervisorGrant.Scope = .startSessions(max: 3, modes: [.plan], worktreeOnly: true),
              id: UInt8 = 1, at: Date? = nil, hours: Double = 2) throws -> SupervisorGrant {
        try grants.give(#require(Self.draft(scope, hours: hours)), id: Self.uuid(id), at: at ?? t0)
    }

    // MARK: Giving

    @Test func aGivenGrantIsLiveAndAuditedInTheSameStep() throws {
        let grant = try give()
        #expect(grant.id == Self.uuid(1))
        #expect(grant.projectPath == Self.project)
        #expect(grant.goalId == Self.uuid(40))
        #expect(grant.createdAt == t0)
        #expect(grant.expiresAt == t0 + 7_200)
        #expect(grant.uses == 0 && grant.revokedAt == nil)
        #expect(try grants.live(now: t0 + 1) == [grant])
        #expect(try audit.latest(limit: 10) == [.given(grantId: grant.id, at: t0)])
    }

    @Test func aGrantForNoGoalIsStoredWithoutOne() throws {
        let draft = try #require(GrantDraft(scope: .controlOwnSessions, projectPath: Self.project, durationSeconds: 60))
        let grant = try grants.give(draft, id: Self.uuid(2), at: t0)
        #expect(grant.goalId == nil)
        #expect(try grants.live(now: t0 + 1) == [grant])
    }

    @Test func aFractionalTimeIsCutToTheSecondSoTheLifeIsExact() throws {
        let grant = try give(at: t0 + 0.731, hours: 8)
        #expect(grant.createdAt == t0)
        #expect(grant.expiresAt.timeIntervalSince(grant.createdAt) == 28_800)
        #expect(try grants.live(now: t0 + 1) == [grant])
    }

    @Test func aGrantLongerThanEightHoursOrForNoProjectIsRefused() throws {
        #expect(Self.draft(hours: 9) == nil)
        #expect(GrantDraft(scope: .controlOwnSessions, projectPath: Self.project, durationSeconds: 28_801) == nil)
        #expect(Self.draft(hours: 0) == nil)
        #expect(Self.draft(project: "") == nil)
        let json = Data(#"{"scope":{"controlOwnSessions":{}},"projectPath":"/p","durationSeconds":32400}"#.utf8)
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(GrantDraft.self, from: json) }
        #expect(try #require(Self.draft(hours: 8)).durationSeconds == 28_800)
    }

    @Test func aGrantOutsideTheValidTimesIsRefusedAndNothingIsWritten() throws {
        let draft = try #require(Self.draft())
        for bad in [-1.0, .nan, .infinity] {
            #expect(throws: GrantStore.Failure.timeOutOfRange) {
                try grants.give(draft, id: Self.uuid(1), at: Date(timeIntervalSince1970: bad))
            }
        }
        #expect(throws: GrantStore.Failure.outsideLimits) {
            try grants.give(draft, id: Self.uuid(1), at: .distantFuture)
        }
        #expect(try audit.latest(limit: 10).isEmpty)
    }

    @Test func aReusedIdIsRefusedAndWritesNoSecondAuditRow() throws {
        try give()
        #expect(throws: StoreError.self) { try give(.controlOwnSessions) }
        #expect(try audit.latest(limit: 10).count == 1)
        #expect(try grants.live(now: t0 + 1).map(\.scope) == [.startSessions(max: 3, modes: [.plan], worktreeOnly: true)])
    }

    // MARK: Live

    @Test func liveLeavesOutExpiredRevokedAndNotYetGivenGrants() throws {
        let short = try give(.controlOwnSessions, id: 1, hours: 1)
        let long = try give(.messageOwnSessions(maxPerHour: 2), id: 2, hours: 3)
        let revoked = try give(id: 3)
        _ = try grants.revoke(revoked.id, at: t0 + 10)
        #expect(try grants.live(now: t0 - 1).isEmpty)
        #expect(try grants.live(now: t0) == [short, long])
        #expect(try grants.live(now: short.expiresAt - 1) == [short, long])
        #expect(try grants.live(now: short.expiresAt) == [long])
        #expect(try grants.live(now: long.expiresAt).isEmpty)
    }

    @Test func aRowEditedByHandOutsideTheLimitsIsNotLive() throws {
        try give(hours: 3)
        let db = store.rawDatabase
        let insert = """
            INSERT INTO supervisor_grants (id, scope, project_path, goal_id, created_at, expires_at, uses, revoked_at)
            VALUES (?, ?, ?, NULL, ?, ?, 0, NULL)
            """
        let start = t0.timeIntervalSince1970
        let scope = #"{"controlOwnSessions":{}}"#
        try db.execute(insert, [.text(Self.uuid(5).uuidString), .text(scope), .text(Self.project), .real(start), .real(start + 32_400)])
        try db.execute(insert, [.text("not-a-uuid"), .text(scope), .text(Self.project), .real(start), .real(start + 60)])
        try db.execute(insert, [.text(Self.uuid(6).uuidString), .text(#"{"bypass":{}}"#), .text(Self.project), .real(start), .real(start + 60)])
        let tooMany = #"{"startSessions":{"max":99,"modes":["plan"],"worktreeOnly":false}}"#
        try db.execute(insert, [.text(Self.uuid(7).uuidString), .text(tooMany), .text(Self.project), .real(start), .real(start + 60)])
        try db.execute(insert, [.text(Self.uuid(8).uuidString), .text(scope), .text(""), .real(start), .real(start + 60)])
        #expect(try grants.live(now: t0 + 1).map(\.id) == [Self.uuid(1)])
    }

    // MARK: Revoking

    @Test func revokeAllEndsEveryLiveGrantAndSaysHowMany() throws {
        try give(id: 1)
        try give(.controlOwnSessions, id: 2)
        try give(.messageOwnSessions(maxPerHour: 1), id: 3, at: t0 + 3_600)  // given for later: revoked too
        try give(id: 4, hours: 0.5)                                         // expired by then: left alone
        let at = t0 + 2_000
        #expect(try grants.revoke(nil, at: at) == 3)
        #expect(try grants.live(now: at).isEmpty)
        #expect(try grants.live(now: t0 + 3_601).isEmpty)
        #expect(try grants.revoke(nil, at: at + 1) == 0)
        let revoked = try audit.latest(limit: 10).filter { $0.kind == .revoked }
        #expect(Set(revoked.map(\.grantId)) == [Self.uuid(1), Self.uuid(2), Self.uuid(3)])
        #expect(revoked.allSatisfy { $0.at == at })
    }

    @Test func revokingOneLeavesTheOthersAndAnUnknownIdRevokesNothing() throws {
        try give(id: 1)
        let other = try give(.controlOwnSessions, id: 2)
        #expect(try grants.revoke(Self.uuid(1), at: t0 + 5) == 1)
        #expect(try grants.revoke(Self.uuid(1), at: t0 + 6) == 0)
        #expect(try grants.revoke(Self.uuid(9), at: t0 + 6) == 0)
        #expect(try grants.live(now: t0 + 7) == [other])
        #expect(try audit.latest(limit: 10).map(\.kind) == [.revoked, .given, .given])
    }

    @Test func aRevokeAtATimeOutsideTheValidTimesIsRefused() throws {
        try give()
        #expect(throws: GrantStore.Failure.timeOutOfRange) { try grants.revoke(nil, at: Date(timeIntervalSince1970: .nan)) }
        #expect(try grants.live(now: t0 + 1).count == 1)
    }

    // MARK: Uses

    @Test func aUseIsCountedAndTheCountIsExact() throws {
        try give(.startSessions(max: 2, modes: [.plan], worktreeOnly: false))
        try grants.recordUse(Self.uuid(1), at: t0 + 1)
        try grants.recordUse(Self.uuid(1), at: t0 + 2)
        #expect(throws: GrantStore.Failure.usedUp) { try grants.recordUse(Self.uuid(1), at: t0 + 3) }
        #expect(try grants.live(now: t0 + 4).first?.uses == 2)
        #expect(try grants.usage(now: t0 + 4) == GrantUsage(useTimes: [Self.uuid(1): [t0 + 1, t0 + 2]]))
    }

    @Test func theHourlyRateIsExactWhenAUseIsRecorded() throws {
        try give(.messageOwnSessions(maxPerHour: 2))
        try grants.recordUse(Self.uuid(1), at: t0)
        try grants.recordUse(Self.uuid(1), at: t0 + 1)
        #expect(throws: GrantStore.Failure.usedUp) { try grants.recordUse(Self.uuid(1), at: t0 + 3_599) }
        try grants.recordUse(Self.uuid(1), at: t0 + 3_600)
        #expect(try grants.usage(now: t0 + 3_600).useTimes[Self.uuid(1)] == [t0 + 1, t0 + 3_600])
        #expect(try grants.live(now: t0 + 3_601).first?.uses == 3)
    }

    @Test func aControlGrantHasNoCount() throws {
        try give(.controlOwnSessions)
        for offset in 1...20 {
            try grants.recordUse(Self.uuid(1), at: t0 + Double(offset))
        }
        #expect(try grants.live(now: t0 + 30).first?.uses == 20)
    }

    @Test func aUseOfAGrantThatIsNotLiveIsRefused() throws {
        let grant = try give(id: 1, hours: 1)
        try give(id: 2)
        _ = try grants.revoke(Self.uuid(2), at: t0 + 1)
        #expect(throws: GrantStore.Failure.notLive) { try grants.recordUse(Self.uuid(9), at: t0 + 2) }
        #expect(throws: GrantStore.Failure.notLive) { try grants.recordUse(Self.uuid(2), at: t0 + 2) }
        #expect(throws: GrantStore.Failure.notLive) { try grants.recordUse(grant.id, at: grant.expiresAt) }
        #expect(throws: GrantStore.Failure.notLive) { try grants.recordUse(grant.id, at: t0 - 1) }
        #expect(throws: GrantStore.Failure.timeOutOfRange) { try grants.recordUse(grant.id, at: Date(timeIntervalSince1970: -5)) }
        #expect(try grants.usage(now: t0 + 2).useTimes.isEmpty)
    }

    @Test func usageReadsOnlyTheLastHourAndUsesDatedLater() throws {
        try give(.controlOwnSessions, hours: 8)
        for offset in [0.0, 100, 3_700, 7_000] {
            try grants.recordUse(Self.uuid(1), at: t0 + offset)
        }
        #expect(try grants.usage(now: t0 + 3_700).useTimes[Self.uuid(1)] == [t0 + 3_700, t0 + 7_000])
        #expect(try grants.usage(now: t0 + 20_000).useTimes.isEmpty)
    }

    // MARK: The table keeps a grant's terms

    @Test func theTableRefusesToDeleteAGrantOrChangeItsTerms() throws {
        try give()
        try grants.recordUse(Self.uuid(1), at: t0 + 1)
        _ = try grants.revoke(Self.uuid(1), at: t0 + 2)
        let db = store.rawDatabase
        let id = SQLValue.text(Self.uuid(1).uuidString)
        for sql in [
            "DELETE FROM supervisor_grants",
            "UPDATE supervisor_grants SET expires_at = expires_at + 3600 WHERE id = ?",
            "UPDATE supervisor_grants SET created_at = 0 WHERE id = ?",
            "UPDATE supervisor_grants SET scope = '{\"controlOwnSessions\":{}}' WHERE id = ?",
            "UPDATE supervisor_grants SET project_path = '/other' WHERE id = ?",
            "UPDATE supervisor_grants SET goal_id = NULL WHERE id = ?",
            "UPDATE supervisor_grants SET id = 'x' WHERE id = ?",
            "UPDATE supervisor_grants SET revoked_at = NULL WHERE id = ?",
            "UPDATE supervisor_grants SET uses = 0 WHERE id = ?",
            "UPDATE supervisor_grants SET uses = uses + 2 WHERE id = ?",
        ] {
            #expect(throws: (any Error).self, "\(sql)") { try db.execute(sql, sql.contains("?") ? [id] : []) }
        }
    }

    @Test func theTablesAreMadeOnFirstUseAndAgainHarmlessly() throws {
        #expect(try GrantStore(store: store).live(now: t0).isEmpty)
        #expect(try GrantStore(store: store).usage(now: t0).useTimes.isEmpty)
        let names = try store.rawDatabase.query(
            "SELECT name FROM sqlite_master WHERE name LIKE 'supervisor_grant%' ORDER BY name") { try $0.text(0) }
        #expect(names == [
            "supervisor_grant_uses", "supervisor_grant_uses_grant", "supervisor_grants", "supervisor_grants_fixed_terms",
            "supervisor_grants_no_delete", "supervisor_grants_revoke_once", "supervisor_grants_uses_step",
        ])
    }
}
