import Foundation
import MCProtocol

/// The standing grants the user gave, in the host's SQLite store, with the time of every use.
/// Not a numbered migration: every method first runs `schema`, which is idempotent.
///
/// `give` is the only way a grant comes to exist, and the host calls it only for the user.
/// Triggers keep a grant's terms as they were given: its row is never deleted or replaced, its
/// scope, project, goal and times never change, `revoked_at` is set once, and `uses` only goes
/// up by one. Use times are append-only. `give`, `revoke` and `recordUse` write their audit
/// rows (`AuditStore`) in the same transaction as the change they record.
struct GrantStore: Sendable {
    static let schema = [
        """
        CREATE TABLE IF NOT EXISTS supervisor_grants (
            id TEXT PRIMARY KEY NOT NULL,
            scope TEXT NOT NULL,
            project_path TEXT NOT NULL,
            goal_id TEXT,
            created_at REAL NOT NULL,
            expires_at REAL NOT NULL,
            uses INTEGER NOT NULL,
            revoked_at REAL
        ) STRICT
        """,
        """
        CREATE TRIGGER IF NOT EXISTS supervisor_grants_no_delete BEFORE DELETE ON supervisor_grants
        BEGIN SELECT RAISE(ABORT, 'grants are an audit trail'); END
        """,
        """
        CREATE TRIGGER IF NOT EXISTS supervisor_grants_no_replace BEFORE INSERT ON supervisor_grants
        WHEN EXISTS (SELECT 1 FROM supervisor_grants WHERE id = NEW.id OR rowid = NEW.rowid)
        BEGIN SELECT RAISE(ABORT, 'a grant is never replaced'); END
        """,
        """
        CREATE TRIGGER IF NOT EXISTS supervisor_grants_fixed_terms
        BEFORE UPDATE OF id, scope, project_path, goal_id, created_at, expires_at ON supervisor_grants
        BEGIN SELECT RAISE(ABORT, 'a grant keeps the terms it was given'); END
        """,
        """
        CREATE TRIGGER IF NOT EXISTS supervisor_grants_revoke_once BEFORE UPDATE OF revoked_at ON supervisor_grants
        WHEN OLD.revoked_at IS NOT NULL OR NEW.revoked_at IS NULL
        BEGIN SELECT RAISE(ABORT, 'a grant is revoked once'); END
        """,
        """
        CREATE TRIGGER IF NOT EXISTS supervisor_grants_uses_step BEFORE UPDATE OF uses ON supervisor_grants
        WHEN NEW.uses IS NOT OLD.uses + 1
        BEGIN SELECT RAISE(ABORT, 'a use is counted one at a time'); END
        """,
        """
        CREATE TABLE IF NOT EXISTS supervisor_grant_uses (
            grant_id TEXT NOT NULL,
            used_at REAL NOT NULL
        ) STRICT
        """,
        "CREATE INDEX IF NOT EXISTS supervisor_grant_uses_grant ON supervisor_grant_uses (grant_id, used_at)",
        // The sessions a grant started that were seen ending `errored`: kept when the session is gone.
        """
        CREATE TABLE IF NOT EXISTS supervisor_grant_errors (
            grant_id TEXT NOT NULL,
            session_id TEXT NOT NULL,
            at REAL NOT NULL,
            PRIMARY KEY (grant_id, session_id)
        ) STRICT
        """,
        """
        CREATE TRIGGER IF NOT EXISTS supervisor_grant_errors_no_change BEFORE UPDATE ON supervisor_grant_errors
        BEGIN SELECT RAISE(ABORT, 'grant errors are append-only'); END
        """,
        """
        CREATE TRIGGER IF NOT EXISTS supervisor_grant_errors_no_delete BEFORE DELETE ON supervisor_grant_errors
        BEGIN SELECT RAISE(ABORT, 'grant errors are append-only'); END
        """,
        """
        CREATE TRIGGER IF NOT EXISTS supervisor_grant_uses_no_replace BEFORE INSERT ON supervisor_grant_uses
        WHEN EXISTS (SELECT 1 FROM supervisor_grant_uses WHERE rowid = NEW.rowid)
        BEGIN SELECT RAISE(ABORT, 'grant uses are append-only'); END
        """,
        """
        CREATE TRIGGER IF NOT EXISTS supervisor_grant_uses_no_update BEFORE UPDATE ON supervisor_grant_uses
        BEGIN SELECT RAISE(ABORT, 'grant uses are append-only'); END
        """,
        """
        CREATE TRIGGER IF NOT EXISTS supervisor_grant_uses_no_delete BEFORE DELETE ON supervisor_grant_uses
        BEGIN SELECT RAISE(ABORT, 'grant uses are append-only'); END
        """,
    ]

    /// Why a grant was not given, revoked or used.
    enum Failure: Error, Equatable {
        /// The time is not a finite number of seconds from 1970 to before `Date.distantFuture`.
        case timeOutOfRange
        /// No such grant, or it is revoked, expired or not yet given at that time.
        case notLive
        /// Its count of sessions, or its rate of messages in the last hour, is reached.
        case usedUp
        /// The grant it would make ends after `validTimes` or is outside `SupervisorGrant.Limits`.
        case outsideLimits
        /// The project already has a live grant of the same scope kind (`Limits.livePerKind`).
        case alreadyLive
    }

    /// The most grants, or use times, one read returns.
    static let maxRead = 512
    /// Characters of a stored scope read back; a longer one is cut and then fails to decode.
    static let maxScopeCharacters = 1_024
    /// Characters of a stored project path read back; a longer one fails `SupervisorGrant`'s check.
    static let maxPathCharacters = BoardLimits.pathBytes + 1
    static let validTimes = AuditStore.validTimes

    let store: Store

    init(store: Store) {
        self.store = store
    }

    /// The grants live at `now` (given, not expired, never revoked), the soonest to expire
    /// first. A row that is not a valid `SupervisorGrant` is left out.
    func live(now: Date) throws -> [SupervisorGrant] {
        let seconds = now.timeIntervalSince1970
        return try store.withDatabase { db in
            try Self.makeSchema(db)
            return try Self.grants(
                db, where: "revoked_at IS NULL AND created_at <= ?3 AND expires_at > ?3 AND \(Self.notExpiredClause) ORDER BY expires_at, id LIMIT ?4",
                [.real(seconds), .int(Int64(Self.maxRead))]
            ).filter { $0.isLive(at: now) }
        }
    }

    /// Stores the grant the user gave and its `given` audit row, together. Its life starts at
    /// `at` cut to the whole second, so it lasts exactly `draft.durationSeconds`. A start
    /// outside `validTimes` is `Failure.timeOutOfRange`; an end outside it, or a grant
    /// `SupervisorGrant` refuses, is `Failure.outsideLimits`. An unrevoked grant of the same scope
    /// kind in the project whose life overlaps this one's is `Failure.alreadyLive`
    /// (`SupervisorGrant.Limits.livePerKind`). A reused id is a store error.
    func give(_ draft: GrantDraft, id: UUID, at: Date) throws -> SupervisorGrant {
        guard Self.validTimes.contains(at.timeIntervalSince1970) else { throw Failure.timeOutOfRange }
        let start = Date(timeIntervalSince1970: at.timeIntervalSince1970.rounded(.down))
        let end = start.addingTimeInterval(TimeInterval(draft.durationSeconds))
        guard Self.validTimes.contains(end.timeIntervalSince1970), let grant = SupervisorGrant(
            id: id, scope: draft.scope, projectPath: draft.projectPath, goalId: draft.goalId, createdAt: start,
            expiresAt: end, uses: 0, revokedAt: nil) else { throw Failure.outsideLimits }
        let scope = String(decoding: try JSONEncoder().encode(grant.scope), as: UTF8.self)
        try store.withDatabase { db in
            try Self.makeSchema(db)
            try db.transaction {
                // Checked inside the transaction: two gives at once cannot both pass. Any unrevoked
                // grant of the project whose life overlaps this one's counts.
                let live = try Self.grants(
                    db, where: "project_path = ?3 AND revoked_at IS NULL AND expires_at > ?4 AND created_at < ?5 LIMIT ?6",
                    [.text(grant.projectPath), .real(start.timeIntervalSince1970), .real(end.timeIntervalSince1970),
                     .int(Int64(Self.maxRead))])
                guard live.count(where: { $0.scope.kind == grant.scope.kind }) < SupervisorGrant.Limits.livePerKind else {
                    throw Failure.alreadyLive
                }
                try db.execute(
                    """
                    INSERT INTO supervisor_grants (id, scope, project_path, goal_id, created_at, expires_at, uses, revoked_at)
                    VALUES (?, ?, ?, ?, ?, ?, 0, NULL)
                    """,
                    [.text(id.uuidString), .text(scope), .text(grant.projectPath), grant.goalId.map { .text($0.uuidString) } ?? .null,
                     .real(grant.createdAt.timeIntervalSince1970), .real(grant.expiresAt.timeIntervalSince1970)])
                try AuditStore.insert(.given(grantId: id, at: start), into: db)
            }
        }
        return grant
    }

    /// Revokes the grant with `id`, or every grant when `id` is nil, that is not revoked and
    /// not expired at `at` (a grant given for later included), each with a `revoked` audit
    /// row. Returns how many it revoked.
    func revoke(_ id: UUID?, at: Date) throws -> Int {
        let seconds = at.timeIntervalSince1970
        guard Self.validTimes.contains(seconds) else { throw Failure.timeOutOfRange }
        return try store.withDatabase { db in
            try Self.makeSchema(db)
            return try db.transaction {
                let revoked = try db.query(
                    """
                    UPDATE supervisor_grants SET revoked_at = ?1
                    WHERE revoked_at IS NULL AND expires_at > ?1 AND (?2 IS NULL OR id = ?2) RETURNING id
                    """,
                    [.real(seconds), id.map { .text($0.uuidString) } ?? .null]
                ) { try $0.text(0) }
                for grantId in revoked.compactMap(UUID.init(uuidString:)) {
                    try AuditStore.insert(.revoked(grantId: grantId, at: at), into: db)
                }
                return revoked.count
            }
        }
    }

    /// Counts one use at `at` for the proposal's `action`, after checking again what the gate
    /// checked: the grant is live, and under its count (`startSessions`) or its hourly rate
    /// (`messageOwnSessions`). The `used` audit row, the count and the use time are written
    /// together or not at all. Throws when the action cannot be encoded for its hash.
    func recordUse(_ id: UUID, proposalId: UUID, action: ThreadAction, at: Date) throws {
        let seconds = at.timeIntervalSince1970
        guard Self.validTimes.contains(seconds) else { throw Failure.timeOutOfRange }
        let entry = try AuditEntry.used(grantId: id, proposalId: proposalId, action: action, at: at)
        try store.withDatabase { db in
            try Self.makeSchema(db)
            try db.transaction {
                let found = try Self.grants(db, where: "id = ?3", [.text(id.uuidString)])
                guard let grant = found.first, grant.isLive(at: at), try !Self.hasExpiredRow(id, db) else { throw Failure.notLive }
                guard try Self.hasRoom(grant, at: at, db) else { throw Failure.usedUp }
                try AuditStore.insert(entry, into: db)
                try db.execute("UPDATE supervisor_grants SET uses = uses + 1 WHERE id = ?", [.text(id.uuidString)])
                try db.execute(
                    "INSERT INTO supervisor_grant_uses (grant_id, used_at) VALUES (?, ?)", [.text(id.uuidString), .real(seconds)])
            }
        }
    }

    /// Every grant's uses later than one hour before `now`, uses dated after `now` included,
    /// oldest first: what `GrantGate` counts against a rate. When there are more than
    /// `maxRead`, the newest are kept.
    func usage(now: Date) throws -> GrantUsage {
        let since = now.addingTimeInterval(-GrantUsage.rateWindowSeconds).timeIntervalSince1970
        let uses = try store.withDatabase { db in
            try Self.makeSchema(db)
            return try db.query(
                "SELECT grant_id, used_at FROM supervisor_grant_uses WHERE used_at > ? ORDER BY used_at DESC, rowid DESC LIMIT ?",
                [.real(since), .int(Int64(Self.maxRead))]
            ) { row in (UUID(uuidString: try row.text(0)), Date(timeIntervalSince1970: row.real(1))) }
        }
        let known = uses.reversed().compactMap { id, time in id.map { ($0, [time]) } }
        return GrantUsage(useTimes: Dictionary(known, uniquingKeysWith: +))
    }

    /// The grants with these ids (at most `maxRead` are looked up), in no order. A row that is
    /// not a valid grant is left out.
    func grants(ids: [UUID]) throws -> [SupervisorGrant] {
        let wanted = Array(Set(ids).prefix(Self.maxRead))
        guard !wanted.isEmpty else { return [] }
        return try store.withDatabase { db in
            try Self.makeSchema(db)
            return try Self.grants(db, where: "id IN (\(BoardStore.placeholders(wanted.count)))", wanted.map { .text($0.uuidString) })
        }
    }

    /// Writes an `expired` audit row, dated at its expiry, for each grant that expired by `now`
    /// without being revoked and has none yet (at most `maxRead` at a time). Returns their ids.
    func expire(now: Date) throws -> [UUID] {
        let seconds = now.timeIntervalSince1970
        guard Self.validTimes.contains(seconds) else { throw Failure.timeOutOfRange }
        return try store.withDatabase { db in
            try Self.makeSchema(db)
            return try db.transaction {
                let ended = try db.query(
                    """
                    SELECT id, expires_at FROM supervisor_grants AS g
                    WHERE revoked_at IS NULL AND expires_at <= ?1
                      AND NOT EXISTS (SELECT 1 FROM supervisor_audit WHERE kind = 'expired' AND grant_id = g.id)
                    ORDER BY expires_at LIMIT ?2
                    """,
                    [.real(seconds), .int(Int64(Self.maxRead))]
                ) { row in (UUID(uuidString: try row.text(0)), row.real(1)) }
                let valid = ended.compactMap { id, at in id.flatMap { Self.validTimes.contains(at) ? ($0, at) : nil } }
                for (id, at) in valid {
                    try AuditStore.insert(.expired(grantId: id, at: Date(timeIntervalSince1970: at)), into: db)
                }
                return valid.map(\.0)
            }
        }
    }

    /// A grant with an `expired` audit row is never live again, even when the clock goes back.
    static let notExpiredClause =
        "NOT EXISTS (SELECT 1 FROM supervisor_audit WHERE kind = 'expired' AND grant_id = supervisor_grants.id)"

    private static func hasExpiredRow(_ id: UUID, _ db: SQLiteDatabase) throws -> Bool {
        try db.query(
            "SELECT COUNT(*) FROM supervisor_audit WHERE kind = 'expired' AND grant_id = ?", [.text(id.uuidString)]) { $0.int(0) }[0] > 0
    }

    /// Notes that session `sessionId`, which grant `id` started, was seen ending `errored`; once.
    func noteErrored(_ id: UUID, sessionId: String, at: Date) throws {
        try store.withDatabase { db in
            try Self.makeSchema(db)
            try db.execute(
                "INSERT INTO supervisor_grant_errors (grant_id, session_id, at) VALUES (?, ?, ?) ON CONFLICT DO NOTHING",
                [.text(id.uuidString), .text(sessionId), .real(at.timeIntervalSince1970)])
        }
    }

    /// How many sessions grant `id` started were ever seen ending `errored`.
    func erroredCount(_ id: UUID) throws -> Int {
        try store.withDatabase { db in
            try Self.makeSchema(db)
            return Int(try db.query(
                "SELECT COUNT(*) FROM supervisor_grant_errors WHERE grant_id = ?", [.text(id.uuidString)]) { $0.int(0) }[0])
        }
    }

    private static func hasRoom(_ grant: SupervisorGrant, at: Date, _ db: SQLiteDatabase) throws -> Bool {
        switch grant.scope {
        case .startSessions(let max, _, _):
            return grant.uses < max
        case .messageOwnSessions(let maxPerHour):
            let since = at.addingTimeInterval(-GrantUsage.rateWindowSeconds).timeIntervalSince1970
            let recent = try db.query(
                "SELECT COUNT(*) FROM supervisor_grant_uses WHERE grant_id = ? AND used_at > ?",
                [.text(grant.id.uuidString), .real(since)]) { $0.int(0) }[0]
            return recent < Int64(maxPerHour)
        case .controlOwnSessions:
            return true
        }
    }

    /// Rows of `supervisor_grants` matching `clause`, whose binds start at `?3` (`?1` and
    /// `?2` are the read caps). A row that is not a valid grant is left out.
    private static func grants(_ db: SQLiteDatabase, where clause: String, _ binds: [SQLValue]) throws -> [SupervisorGrant] {
        try db.query(
            """
            SELECT id, substr(scope, 1, ?1), substr(project_path, 1, ?2), goal_id, created_at, expires_at, uses, revoked_at
            FROM supervisor_grants WHERE \(clause)
            """,
            [.int(Int64(maxScopeCharacters)), .int(Int64(maxPathCharacters))] + binds,
            row: grant(from:))
            .compactMap { $0 }
    }

    private static func grant(from row: Row) throws -> SupervisorGrant? {
        let goalText = try row.optionalText(3)
        let goal = goalText.flatMap(UUID.init(uuidString:))
        let times = [row.real(4), row.real(5)] + (row.optionalReal(7).map { [$0] } ?? [])
        guard let id = UUID(uuidString: try row.text(0)), (goal == nil) == (goalText == nil),
              times.allSatisfy(validTimes.contains), let uses = Int(exactly: row.int(6)),
              let scope = try? JSONDecoder().decode(SupervisorGrant.Scope.self, from: Data(try row.text(1).utf8))
        else { return nil }
        return SupervisorGrant(
            id: id, scope: scope, projectPath: try row.text(2), goalId: goal, createdAt: Date(timeIntervalSince1970: times[0]),
            expiresAt: Date(timeIntervalSince1970: times[1]), uses: uses,
            revokedAt: row.optionalReal(7).map(Date.init(timeIntervalSince1970:)))
    }

    /// Its own tables, and the audit's, which `give` and `revoke` write to.
    private static func makeSchema(_ db: SQLiteDatabase) throws {
        try AuditStore.makeSchema(db)
        for statement in schema {
            try db.execute(statement)
        }
    }
}
