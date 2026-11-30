import Foundation
import MCProtocol

/// Sessions, decisions and the append-only event log, persisted in SQLite.
public final class Store: @unchecked Sendable {
    let queue = DispatchQueue(label: "octopod.store")
    let database: SQLiteDatabase

    /// Test-only access to the raw connection, on the store's queue.
    var rawDatabase: SQLiteDatabase { queue.sync { database } }

    /// Runs `body` with the connection on the store's queue: for the tables of other host
    /// features (the supervisor's), which keep their own queries in their own files.
    func withDatabase<T>(_ body: (SQLiteDatabase) throws -> T) throws -> T {
        try queue.sync { try body(database) }
    }

    /// `path` may be ":memory:" for tests. A file store is a regular file owned by the
    /// caller, created (or tightened) to mode 0600; symlinks and other types are refused.
    public init(path: String) throws {
        var openPath = path
        if path != ":memory:" {
            // The final component is checked to be a regular file. SQLite's NOFOLLOW also
            // rejects symlinked parent directories (such as /var), so open the resolved path.
            openPath = try Self.prepareFile(path)
        }
        database = try SQLiteDatabase(path: openPath)
        let mode = try database.query("PRAGMA journal_mode = WAL") { try $0.text(0) }[0]
        try Self.verifyJournalMode(mode, path: path)
        try Migrations.apply(to: database)
    }

    static func verifyJournalMode(_ mode: String, path: String) throws {
        guard path == ":memory:" || mode == "wal" else {
            throw StoreError.invalid("journal mode is \(mode), expected wal")
        }
    }

    private static func prepareFile(_ path: String) throws -> String {
        var descriptor = open(path, O_CREAT | O_EXCL | O_NOFOLLOW | O_RDWR | O_CLOEXEC, 0o600)
        if descriptor < 0 && errno == EEXIST {
            // Opening the existing path ourselves (no symlinks) and checking the
            // descriptor leaves no window between the check and the chmod.
            descriptor = open(path, O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        }
        let fd = try posix(descriptor)
        defer { close(fd) }
        var info = stat()
        _ = try posix(fstat(fd, &info))
        guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid() else {
            throw StoreError.invalid("database path is not a regular file owned by this user")
        }
        _ = try posix(fchmod(fd, 0o600))
        var resolved = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        _ = try posix(fcntl(fd, F_GETPATH, &resolved))
        return resolved.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
    }

    private static func posix(_ result: Int32) throws -> Int32 {
        guard result >= 0 else {
            throw StoreError.invalid("cannot prepare database file: \(String(cString: strerror(errno)))")
        }
        return result
    }

    // MARK: Events

    public func append(_ event: HostEvent) throws -> Int64 {
        try queue.sync {
            let payload: String
            do {
                payload = String(decoding: try Self.encoder().encode(event), as: UTF8.self)
            } catch {
                throw StoreError.invalid("event cannot be encoded")
            }
            let kind: String
            if case .snapshot = event { kind = "snapshot" } else { kind = "event" }
            return try database.query(
                "INSERT INTO events (kind, payload, created_at) VALUES (?, ?, ?) RETURNING seq",
                [.text(kind), .text(payload), .real(Date().timeIntervalSince1970)]
            ) { $0.int(0) }[0]
        }
    }

    public func events(after seq: Int64) throws -> [(Int64, HostEvent)] {
        try queue.sync {
            try database.query(
                "SELECT seq, payload FROM events WHERE seq > ? ORDER BY seq",
                [.int(seq)]
            ) { row in
                do {
                    let event = try Self.decoder().decode(HostEvent.self, from: Data(try row.text(1).utf8))
                    return (row.int(0), event)
                } catch {
                    throw StoreError.corrupt("event \(row.int(0)) cannot be decoded")
                }
            }
        }
    }

    public func oldestSeq() throws -> Int64? {
        try queue.sync {
            try database.query("SELECT MIN(seq) FROM events") { $0.optionalInt(0) }[0]
        }
    }

    /// Keeps the last `n` events, plus everything from the newest snapshot at or
    /// before that cut, so the oldest retained event is a usable replay start when
    /// a snapshot exists. Decisions are never touched.
    public func pruneEvents(keepLast n: Int) throws {
        guard n >= 0 else {
            throw StoreError.invalid("keepLast must not be negative")
        }
        try queue.sync {
            try database.transaction {
                try database.execute("UPDATE maintenance SET active = 1 WHERE id = 1")
                try database.execute(
                    """
                    WITH c(cut) AS (SELECT MAX(seq) - ? FROM events)
                    DELETE FROM events WHERE seq < COALESCE(
                        (SELECT MAX(seq) FROM events WHERE kind = 'snapshot' AND seq <= (SELECT cut FROM c)),
                        (SELECT cut FROM c) + 1)
                    """,
                    [.int(Int64(n))]
                )
                try database.execute("UPDATE maintenance SET active = 0 WHERE id = 1")
            }
        }
    }

    // MARK: Sessions

    public func upsert(_ session: SessionInfo) throws {
        try queue.sync {
            try database.execute(
                """
                INSERT INTO sessions (id, name, project_path, status, last_activity, task, permission_mode,
                    model, context_used_percent, cost_usd, agent, drive)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET name = excluded.name, project_path = excluded.project_path,
                    status = excluded.status, last_activity = excluded.last_activity, task = excluded.task,
                    permission_mode = excluded.permission_mode, model = excluded.model,
                    context_used_percent = excluded.context_used_percent, cost_usd = excluded.cost_usd,
                    agent = excluded.agent, drive = excluded.drive
                """,
                [
                    .text(session.id), .text(session.name), .text(session.projectPath),
                    .text(session.status.rawValue), .real(session.lastActivity.timeIntervalSince1970),
                    Self.optional(session.task), .text(session.permissionMode.rawValue),
                    Self.optional(session.model), Self.optional(session.contextUsedPercent),
                    Self.optional(session.costUSD), .text(session.agent.rawValue),
                    Self.optional(session.drive?.rawValue),
                ]
            )
        }
    }

    public func sessions() throws -> [SessionInfo] {
        try queue.sync {
            try database.query(
                """
                SELECT s.id, s.name, s.project_path, s.status, s.last_activity, s.task, s.permission_mode,
                    s.model, s.context_used_percent, s.cost_usd, s.agent, t.title, s.drive
                FROM sessions s LEFT JOIN session_titles t ON t.session_id = s.id ORDER BY s.rowid
                """
            ) { row in
                SessionInfo(
                    id: try row.text(0), name: try row.text(1), projectPath: try row.text(2),
                    status: try Self.parse(try row.text(3)),
                    lastActivity: Date(timeIntervalSince1970: row.real(4)),
                    task: try row.optionalText(5),
                    agent: try Self.parse(try row.text(10)),
                    permissionMode: try Self.parse(try row.text(6)),
                    model: try row.optionalText(7),
                    contextUsedPercent: row.optionalReal(8),
                    costUSD: row.optionalReal(9),
                    title: try row.optionalText(11),
                    // A value a newer host wrote reads as structured: never as a terminal. So
                    // does none: every session has a drive since the reset of migration 18,
                    // and the terminal engine that ran sessions without one is gone. Such a
                    // session's agent is started through a driver, like any cold session's.
                    drive: try row.optionalText(12).map { SessionDrive(rawValue: $0) ?? .structured } ?? .structured
                )
            }
        }
    }

    /// Removes the session and everything kept beside it, all or nothing.
    public func removeSession(id: String) throws {
        try queue.sync {
            try database.transaction { try deleteSessionRows(id) }
        }
    }

    private func deleteSessionRows(_ id: String) throws {
        try database.execute("DELETE FROM sessions WHERE id = ?", [.text(id)])
        try database.execute("DELETE FROM session_titles WHERE session_id = ?", [.text(id)])
        // What durable sessions keep (`Store+Durable`): its links and its policy.
        try database.execute("DELETE FROM decision_requests WHERE session_id = ?", [.text(id)])
        try database.execute("DELETE FROM session_policies WHERE session_id = ?", [.text(id)])
        // Its terminal's processes (`Store+Restarts`).
        try database.execute("DELETE FROM terminal_processes WHERE session_id = ?", [.text(id)])
        // Who sent its messages (`TimelineAuthorStore`), a table made on first use.
        try database.execute(TimelineAuthorStore.schema)
        try database.execute("DELETE FROM timeline_authors WHERE session_id = ?", [.text(id)])
    }

    // MARK: Decisions

    /// A question's prompt is kept beside its decision (`decision_questions`), in the same
    /// transaction.
    public func insert(_ decision: DecisionRecord) throws {
        try queue.sync {
            try database.transaction {
                try insertRow(decision)
                if let question = decision.question {
                    try insertQuestion(question, for: decision.id)
                }
                try insertCard(of: decision)
            }
        }
    }

    private func insertRow(_ decision: DecisionRecord) throws {
        try database.execute(
            """
            INSERT INTO decisions (id, session_id, request_id, tool_name, headline, detail,
                status, decided_by, reason, created_at, decided_at, rule_reason, detail_truncated)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """,
            [
                .text(decision.id.uuidString), .text(decision.sessionId), .text(decision.requestId),
                .text(decision.toolName), .text(decision.headline), .text(decision.detail),
                .text(decision.status.rawValue),
                Self.optional(decision.decidedBy.map(Self.encode)),
                Self.optional(decision.reason),
                .real(decision.createdAt.timeIntervalSince1970),
                decision.decidedAt.map { .real($0.timeIntervalSince1970) } ?? .null,
                Self.optional(decision.ruleReason),
                .int(decision.detailTruncated ? 1 : 0),
            ]
        )
    }

    public func decision(requestId: String) throws -> DecisionRecord? {
        try queue.sync {
            try fetchDecisions(where: "request_id = ?", [.text(requestId)]).first
        }
    }

    /// Only acts while the decision is pending. An already-resolved decision is returned unchanged.
    public func resolve(
        id: UUID,
        verdict: Verdict,
        by: DecidedBy,
        reason: String?,
        at: Date
    ) throws -> DecisionRecord? {
        try queue.sync {
            try database.transaction {
                guard let current = try fetchDecisions(where: "id = ?", [.text(id.uuidString)]).first else {
                    return nil
                }
                guard current.status == .pending else {
                    return current
                }
                try database.execute(
                    "UPDATE decisions SET status = ?, decided_by = ?, reason = ?, decided_at = ? WHERE id = ?",
                    [
                        .text(verdict == .allow ? DecisionStatus.allowed.rawValue : DecisionStatus.denied.rawValue),
                        .text(Self.encode(by)), Self.optional(reason),
                        .real(at.timeIntervalSince1970), .text(id.uuidString),
                    ]
                )
                return try fetchDecisions(where: "id = ?", [.text(id.uuidString)]).first
            }
        }
    }

    /// Marks a pending decision expired, recording why. Anything else is left as it is.
    public func expire(id: UUID, at: Date, reason: String?) throws {
        try queue.sync {
            try database.execute(
                "UPDATE decisions SET status = 'expired', decided_at = ?, reason = ? WHERE id = ? AND status = 'pending'",
                [.real(at.timeIntervalSince1970), Self.optional(reason), .text(id.uuidString)]
            )
        }
    }

    public func pendingDecisions() throws -> [DecisionRecord] {
        try queue.sync {
            try fetchDecisions(where: "status = 'pending'", [])
        }
    }

    /// The `limit` most recently resolved decisions (rule or user), newest first.
    public func recentResolved(limit: Int) throws -> [DecisionRecord] {
        try queue.sync {
            try fetchDecisions(
                where: "status != 'pending'", [.int(Int64(max(limit, 0)))],
                order: "decided_at DESC, rowid DESC LIMIT ?"
            )
        }
    }

    /// Deletes resolved decisions decided before `cutoff`; pending ones always stay.
    /// Returns how many were deleted.
    @discardableResult
    public func pruneDecisions(resolvedBefore cutoff: Date) throws -> Int {
        try queue.sync {
            try database.transaction {
                try database.execute("UPDATE maintenance SET active = 1 WHERE id = 1")
                let deleted = try database.query(
                    """
                    DELETE FROM decisions
                    WHERE status != 'pending' AND COALESCE(decided_at, created_at) < ?
                    RETURNING 1
                    """,
                    [.real(cutoff.timeIntervalSince1970)]
                ) { $0.int(0) }.count
                try deleteOrphanQuestions()
                try deleteOrphanCards()
                try database.execute("UPDATE maintenance SET active = 0 WHERE id = 1")
                return deleted
            }
        }
    }

    // MARK: Helpers

    /// `condition` and `order` are always constants from this file; values are bound.
    func fetchDecisions(
        where condition: String, _ binds: [SQLValue], order: String = "created_at, rowid"
    ) throws -> [DecisionRecord] {
        try database.query(
            """
            SELECT id, session_id, request_id, tool_name, headline, detail, status,
                decided_by, reason, created_at, decided_at, rule_reason, detail_truncated,
                (SELECT prompt FROM decision_questions WHERE decision_id = decisions.id),
                (SELECT plan FROM decision_cards WHERE decision_id = decisions.id),
                (SELECT form FROM decision_cards WHERE decision_id = decisions.id),
                COALESCE((SELECT offers_session_scope FROM decision_cards WHERE decision_id = decisions.id), 0),
                (SELECT notes FROM decision_cards WHERE decision_id = decisions.id)
            FROM decisions WHERE \(condition) ORDER BY \(order)
            """,
            binds
        ) { row in
            guard let id = UUID(uuidString: try row.text(0)) else {
                throw StoreError.corrupt("decision id \(try row.text(0)) is not a UUID")
            }
            // A form or notes that no longer decode would show less than was asked.
            var unreadable = false
            let form: FormPrompt? = Self.decodeCard(try row.optionalText(15), unreadable: &unreadable)
            let notes: [String]? = Self.decodeCard(try row.optionalText(17), unreadable: &unreadable)
            return DecisionRecord(
                id: id, sessionId: try row.text(1), requestId: try row.text(2), toolName: try row.text(3),
                headline: try row.text(4), detail: try row.text(5), status: try Self.parse(try row.text(6)),
                decidedBy: try row.optionalText(7).map(Self.decodeDecidedBy),
                reason: try row.optionalText(8),
                createdAt: Date(timeIntervalSince1970: row.real(9)),
                decidedAt: row.optionalReal(10).map { Date(timeIntervalSince1970: $0) },
                ruleReason: try row.optionalText(11),
                detailTruncated: row.int(12) != 0 || unreadable,
                question: try row.optionalText(13).flatMap(Self.decodeQuestion),
                plan: try row.optionalText(14),
                form: form,
                offersSessionScope: row.int(16) != 0 && !unreadable,
                notes: notes ?? []
            )
        }
    }

    static func optional(_ text: String?) -> SQLValue {
        text.map { .text($0) } ?? .null
    }

    private static func optional(_ number: Double?) -> SQLValue {
        number.map { .real($0) } ?? .null
    }

    private static func parse<E: RawRepresentable<String>>(_ raw: String) throws -> E {
        guard let value = E(rawValue: raw) else {
            throw StoreError.corrupt("unknown value \(raw)")
        }
        return value
    }

    private static let rulePrefix = "rule:"
    private static let phoneDecider = "phone"

    static func encode(_ decidedBy: DecidedBy) -> String {
        switch decidedBy {
        case .user: "user"
        case .phone: phoneDecider
        case .rule(let name): rulePrefix + name
        }
    }

    private static func decodeDecidedBy(_ raw: String) throws -> DecidedBy {
        if raw == "user" {
            return .user
        }
        if raw == phoneDecider {
            return .phone
        }
        guard raw.hasPrefix(rulePrefix) else {
            throw StoreError.corrupt("unknown decider \(raw)")
        }
        return .rule(String(raw.dropFirst(rulePrefix.count)))
    }

    private static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        return encoder
    }

    private static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return decoder
    }
}
