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

    static let reply = ThreadAction.replyToSession(sessionId: "session-own", text: "Carry on")

    func use(_ id: UUID, at: Date, proposal: UInt8 = 50) throws {
        try grants.recordUse(id, proposalId: Self.uuid(proposal), action: Self.reply, at: at)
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

    // MARK: One of each kind, expiry, lookup (A16)

    @Test func aProjectTakesOneLiveGrantOfEachKind() throws {
        try give(id: 1)
        #expect(throws: GrantStore.Failure.alreadyLive) { try give(.startSessions(max: 1, modes: [.plan], worktreeOnly: false), id: 2) }
        try give(.messageOwnSessions(maxPerHour: 2), id: 3)
        try give(.controlOwnSessions, id: 4)
        // Once the first is revoked, or has expired, another of its kind may be given.
        _ = try grants.revoke(Self.uuid(1), at: t0 + 1)
        try give(id: 5, at: t0 + 2, hours: 1)
        try give(id: 6, at: t0 + 3_602)
        #expect(try audit.latest(limit: 20).filter { $0.kind == .given }.count == 5)
    }

    @Test func anExpiryIsAuditedOnceDatedWhenItRanOut() throws {
        let short = try give(id: 1, hours: 1)
        try give(.controlOwnSessions, id: 2, hours: 2)
        try give(.messageOwnSessions(maxPerHour: 1), id: 3, hours: 1)
        _ = try grants.revoke(Self.uuid(3), at: t0 + 10)
        #expect(try grants.expire(now: t0 + 3_599).isEmpty)
        #expect(try grants.expire(now: t0 + 3_600) == [short.id])
        #expect(try grants.expire(now: t0 + 7_200) == [Self.uuid(2)])
        #expect(try grants.expire(now: t0 + 9_000).isEmpty)
        let expired = try audit.latest(limit: 20).filter { $0.kind == .expired }
        #expect(expired.map(\.grantId) == [Self.uuid(2), short.id] && expired.last?.at == short.expiresAt)
        #expect(throws: GrantStore.Failure.timeOutOfRange) { try grants.expire(now: Date(timeIntervalSince1970: -1)) }
    }

    @Test func grantsAreLookedUpByIdWhateverTheirState() throws {
        try give(id: 1, hours: 1)
        try give(.controlOwnSessions, id: 2)
        _ = try grants.revoke(Self.uuid(2), at: t0 + 1)
        #expect(Set(try grants.grants(ids: [Self.uuid(1), Self.uuid(2), Self.uuid(9), Self.uuid(1)]).map(\.id)) == [Self.uuid(1), Self.uuid(2)])
        #expect(try grants.grants(ids: []).isEmpty)
    }

    // MARK: Revoking

    @Test func revokeAllEndsEveryLiveGrantAndSaysHowMany() throws {
        try give(id: 1)
        try give(.controlOwnSessions, id: 2)
        try give(.messageOwnSessions(maxPerHour: 1), id: 3, at: t0 + 3_600)  // given for later: revoked too
        try give(id: 4, at: t0 - 3_600, hours: 0.5)                         // expired by then: left alone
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
        try use(Self.uuid(1), at: t0 + 1)
        try use(Self.uuid(1), at: t0 + 2)
        #expect(throws: GrantStore.Failure.usedUp) { try use(Self.uuid(1), at: t0 + 3) }
        #expect(try grants.live(now: t0 + 4).first?.uses == 2)
        #expect(try grants.usage(now: t0 + 4) == GrantUsage(useTimes: [Self.uuid(1): [t0 + 1, t0 + 2]]))
    }

    @Test func theHourlyRateIsExactWhenAUseIsRecorded() throws {
        try give(.messageOwnSessions(maxPerHour: 2))
        try use(Self.uuid(1), at: t0)
        try use(Self.uuid(1), at: t0 + 1)
        #expect(throws: GrantStore.Failure.usedUp) { try use(Self.uuid(1), at: t0 + 3_599) }
        try use(Self.uuid(1), at: t0 + 3_600)
        #expect(try grants.usage(now: t0 + 3_600).useTimes[Self.uuid(1)] == [t0 + 1, t0 + 3_600])
        #expect(try grants.live(now: t0 + 3_601).first?.uses == 3)
    }

    @Test func aControlGrantHasNoCount() throws {
        try give(.controlOwnSessions)
        for offset in 1...20 {
            try use(Self.uuid(1), at: t0 + Double(offset))
        }
        #expect(try grants.live(now: t0 + 30).first?.uses == 20)
    }

    @Test func aUseOfAGrantThatIsNotLiveIsRefused() throws {
        let grant = try give(id: 1, hours: 1)
        try give(.messageOwnSessions(maxPerHour: 1), id: 2)
        _ = try grants.revoke(Self.uuid(2), at: t0 + 1)
        #expect(throws: GrantStore.Failure.notLive) { try use(Self.uuid(9), at: t0 + 2) }
        #expect(throws: GrantStore.Failure.notLive) { try use(Self.uuid(2), at: t0 + 2) }
        #expect(throws: GrantStore.Failure.notLive) { try use(grant.id, at: grant.expiresAt) }
        #expect(throws: GrantStore.Failure.notLive) { try use(grant.id, at: t0 - 1) }
        #expect(throws: GrantStore.Failure.timeOutOfRange) { try use(grant.id, at: Date(timeIntervalSince1970: -5)) }
        #expect(try grants.usage(now: t0 + 2).useTimes.isEmpty)
    }

    @Test func usageReadsOnlyTheLastHourAndUsesDatedLater() throws {
        try give(.controlOwnSessions, hours: 8)
        for offset in [0.0, 100, 3_700, 7_000] {
            try use(Self.uuid(1), at: t0 + offset)
        }
        #expect(try grants.usage(now: t0 + 3_700).useTimes[Self.uuid(1)] == [t0 + 3_700, t0 + 7_000])
        #expect(try grants.usage(now: t0 + 20_000).useTimes.isEmpty)
    }

    // MARK: The table keeps a grant's terms

    @Test func theTableRefusesToDeleteAGrantOrChangeItsTerms() throws {
        try give()
        try use(Self.uuid(1), at: t0 + 1)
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
            """
            INSERT OR REPLACE INTO supervisor_grants (id, scope, project_path, goal_id, created_at, expires_at, uses, revoked_at)
            SELECT id, scope, project_path, goal_id, created_at, expires_at + 3600, 0, NULL FROM supervisor_grants WHERE id = ?
            """,
            """
            REPLACE INTO supervisor_grants (id, scope, project_path, goal_id, created_at, expires_at, uses, revoked_at)
            SELECT id, scope, project_path, goal_id, created_at, expires_at, 0, NULL FROM supervisor_grants WHERE id = ?
            """,
            """
            REPLACE INTO supervisor_grants (rowid, id, scope, project_path, goal_id, created_at, expires_at, uses, revoked_at)
            SELECT 1, 'y', scope, project_path, goal_id, created_at, expires_at + 3600, 0, NULL FROM supervisor_grants WHERE id = ?
            """,
            "INSERT OR REPLACE INTO supervisor_grant_uses (rowid, grant_id, used_at) VALUES (1, ?, 0)",
            "DELETE FROM supervisor_grant_uses",
            "UPDATE supervisor_grant_uses SET used_at = 0",
        ] {
            #expect(throws: (any Error).self, "\(sql)") { try db.execute(sql, sql.contains("?") ? [id] : []) }
        }
        let grant = try #require(try db.query("SELECT expires_at, uses, revoked_at IS NOT NULL FROM supervisor_grants") {
            [$0.real(0), Double($0.int(1)), Double($0.int(2))]
        }.first)
        #expect(grant == [(t0 + 7_200).timeIntervalSince1970, 1, 1])
        #expect(try grants.usage(now: t0 + 2).useTimes == [Self.uuid(1): [t0 + 1]])
    }

    @Test func theTablesAreMadeOnFirstUseAndAgainHarmlessly() throws {
        #expect(try GrantStore(store: store).live(now: t0).isEmpty)
        #expect(try GrantStore(store: store).usage(now: t0).useTimes.isEmpty)
        let names = try store.rawDatabase.query(
            "SELECT name FROM sqlite_master WHERE name LIKE 'supervisor_grant%' ORDER BY name") { try $0.text(0) }
        #expect(names == [
            "supervisor_grant_errors", "supervisor_grant_errors_no_change", "supervisor_grant_errors_no_delete",
            "supervisor_grant_uses", "supervisor_grant_uses_grant", "supervisor_grant_uses_no_delete",
            "supervisor_grant_uses_no_replace", "supervisor_grant_uses_no_update", "supervisor_grants",
            "supervisor_grants_fixed_terms", "supervisor_grants_no_delete", "supervisor_grants_no_replace",
            "supervisor_grants_revoke_once", "supervisor_grants_uses_step",
        ])
    }

    // MARK: A use and its audit row are one step

    @Test func aUseWritesItsUsedAuditRowInTheSameStep() throws {
        try give(.messageOwnSessions(maxPerHour: 1))
        try use(Self.uuid(1), at: t0 + 5, proposal: 51)
        let used = try AuditEntry.used(grantId: Self.uuid(1), proposalId: Self.uuid(51), action: Self.reply, at: t0 + 5)
        #expect(try audit.latest(limit: 10) == [used, .given(grantId: Self.uuid(1), at: t0)])
    }

    @Test func aRefusedUseWritesNoUsedRow() throws {
        try give(.messageOwnSessions(maxPerHour: 1))
        try use(Self.uuid(1), at: t0 + 5)
        #expect(throws: GrantStore.Failure.usedUp) { try use(Self.uuid(1), at: t0 + 6) }
        #expect(throws: GrantStore.Failure.notLive) { try use(Self.uuid(9), at: t0 + 6) }
        #expect(try audit.latest(limit: 10).filter { $0.kind == .used }.count == 1)
        #expect(try grants.live(now: t0 + 7).first?.uses == 1)
    }

    @Test func aUseWhoseAuditRowCannotBeWrittenIsNotCounted() throws {
        try give(.controlOwnSessions)
        try store.rawDatabase.execute("""
            CREATE TRIGGER test_audit_full BEFORE INSERT ON supervisor_audit WHEN NEW.kind = 'used'
            BEGIN SELECT RAISE(ABORT, 'full'); END
            """)
        #expect(throws: StoreError.self) { try use(Self.uuid(1), at: t0 + 5) }
        #expect(try grants.live(now: t0 + 6).first?.uses == 0)
        #expect(try grants.usage(now: t0 + 6).useTimes.isEmpty)
    }

    @Test func aUseWhoseTimeCannotBeStoredRollsBackItsUsedRow() throws {
        try give(.controlOwnSessions)
        try store.rawDatabase.execute("""
            CREATE TRIGGER test_uses_full BEFORE INSERT ON supervisor_grant_uses
            BEGIN SELECT RAISE(ABORT, 'full'); END
            """)
        #expect(throws: StoreError.self) { try use(Self.uuid(1), at: t0 + 5) }
        #expect(try audit.latest(limit: 10) == [.given(grantId: Self.uuid(1), at: t0)])
        #expect(try grants.live(now: t0 + 6).first?.uses == 0)
    }

    @Test func usageKeepsTheNewestUsesWhenThereAreMoreThanItReads() throws {
        try give(.controlOwnSessions)
        for offset in 0...GrantStore.maxRead {
            try use(Self.uuid(1), at: t0 + 1 + Double(offset))
        }
        let times = try #require(try grants.usage(now: t0 + 2_000).useTimes[Self.uuid(1)])
        #expect(times.count == GrantStore.maxRead)
        #expect(times.first == t0 + 2)
        #expect(times.last == t0 + 1 + Double(GrantStore.maxRead))
    }

    @Test func anExpiryWithAnImpossibleTimeOrIdWritesNoRow() throws {
        let grant = try give(hours: 1)
        let insert = """
            INSERT INTO supervisor_grants (id, scope, project_path, goal_id, created_at, expires_at, uses, revoked_at)
            VALUES (?, ?, ?, NULL, ?, ?, 0, NULL)
            """
        let start = t0.timeIntervalSince1970
        let scope = #"{"controlOwnSessions":{}}"#
        try store.rawDatabase.execute(insert, [.text(Self.uuid(5).uuidString), .text(scope), .text(Self.project), .real(-10), .real(-5)])
        try store.rawDatabase.execute(insert, [.text("not-a-uuid"), .text(scope), .text(Self.project), .real(start), .real(start + 60)])
        #expect(try grants.expire(now: t0 + 7_200) == [grant.id])
        #expect(try audit.latest(limit: 10).filter { $0.kind == .expired }.map(\.grantId) == [grant.id])
    }

}
