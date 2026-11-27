import Foundation
import MCProtocol

/// Sessions, decisions and the append-only event log, persisted in SQLite.
public final class Store: @unchecked Sendable {
    private let queue = DispatchQueue(label: "mission-control.store")
    let database: SQLiteDatabase

    /// `path` may be ":memory:" for tests. A file store is created with mode 0600.
    public init(path: String) throws {
        if path != ":memory:" {
            let manager = FileManager.default
            if !manager.fileExists(atPath: path) {
                guard manager.createFile(atPath: path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
                    throw StoreError.invalid("cannot create database file")
                }
            }
            try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
        }
        database = try SQLiteDatabase(path: path)
        try database.query("PRAGMA journal_mode = WAL") { $0.text(0) }
        try Migrations.apply(to: database)
    }

    // MARK: Events

    public func append(_ event: HostEvent) throws -> Int64 {
        try queue.sync {
            let payload = try String(decoding: Self.encoder().encode(event), as: UTF8.self)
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
                    let event = try Self.decoder().decode(HostEvent.self, from: Data(row.text(1).utf8))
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
                INSERT INTO sessions (id, name, project_path, status, last_activity, task)
                VALUES (?, ?, ?, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET name = excluded.name, project_path = excluded.project_path,
                    status = excluded.status, last_activity = excluded.last_activity, task = excluded.task
                """,
                [
                    .text(session.id), .text(session.name), .text(session.projectPath),
                    .text(session.status.rawValue), .real(session.lastActivity.timeIntervalSince1970),
                    Self.optional(session.task),
                ]
            )
        }
    }

    public func sessions() throws -> [SessionInfo] {
        try queue.sync {
            try database.query(
                "SELECT id, name, project_path, status, last_activity, task FROM sessions ORDER BY rowid"
            ) { row in
                SessionInfo(
                    id: row.text(0), name: row.text(1), projectPath: row.text(2),
                    status: try Self.parse(row.text(3)),
                    lastActivity: Date(timeIntervalSince1970: row.real(4)),
                    task: row.optionalText(5)
                )
            }
        }
    }

    public func removeSession(id: String) throws {
        try queue.sync {
            try database.execute("DELETE FROM sessions WHERE id = ?", [.text(id)])
        }
    }

    // MARK: Decisions

    public func insert(_ decision: DecisionRecord) throws {
        try queue.sync {
            try database.execute(
                """
                INSERT INTO decisions (id, session_id, request_id, tool_name, headline, detail,
                    status, decided_by, reason, created_at, decided_at)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
                [
                    .text(decision.id.uuidString), .text(decision.sessionId), .text(decision.requestId),
                    .text(decision.toolName), .text(decision.headline), .text(decision.detail),
                    .text(decision.status.rawValue),
                    Self.optional(decision.decidedBy.map(Self.encode)),
                    Self.optional(decision.reason),
                    .real(decision.createdAt.timeIntervalSince1970),
                    decision.decidedAt.map { .real($0.timeIntervalSince1970) } ?? .null,
                ]
            )
        }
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

    /// Marks a pending decision expired. Anything else is left as it is.
    public func expire(id: UUID, at: Date) throws {
        try queue.sync {
            try database.execute(
                "UPDATE decisions SET status = 'expired', decided_at = ? WHERE id = ? AND status = 'pending'",
                [.real(at.timeIntervalSince1970), .text(id.uuidString)]
            )
        }
    }

    public func pendingDecisions() throws -> [DecisionRecord] {
        try queue.sync {
            try fetchDecisions(where: "status = 'pending'", [])
        }
    }

    // MARK: Helpers

    /// `condition` is always a constant from this file; values are bound.
    private func fetchDecisions(where condition: String, _ binds: [SQLValue]) throws -> [DecisionRecord] {
        try database.query(
            """
            SELECT id, session_id, request_id, tool_name, headline, detail, status,
                decided_by, reason, created_at, decided_at
            FROM decisions WHERE \(condition) ORDER BY created_at, rowid
            """,
            binds
        ) { row in
            guard let id = UUID(uuidString: row.text(0)) else {
                throw StoreError.corrupt("decision id \(row.text(0)) is not a UUID")
            }
            return DecisionRecord(
                id: id, sessionId: row.text(1), requestId: row.text(2), toolName: row.text(3),
                headline: row.text(4), detail: row.text(5), status: try Self.parse(row.text(6)),
                decidedBy: try row.optionalText(7).map(Self.decodeDecidedBy),
                reason: row.optionalText(8),
                createdAt: Date(timeIntervalSince1970: row.real(9)),
                decidedAt: row.optionalReal(10).map { Date(timeIntervalSince1970: $0) }
            )
        }
    }

    private static func optional(_ text: String?) -> SQLValue {
        text.map { .text($0) } ?? .null
    }

    private static func parse<E: RawRepresentable<String>>(_ raw: String) throws -> E {
        guard let value = E(rawValue: raw) else {
            throw StoreError.corrupt("unknown value \(raw)")
        }
        return value
    }

    private static let rulePrefix = "rule:"

    private static func encode(_ decidedBy: DecidedBy) -> String {
        switch decidedBy {
        case .user: "user"
        case .rule(let name): rulePrefix + name
        }
    }

    private static func decodeDecidedBy(_ raw: String) throws -> DecidedBy {
        if raw == "user" {
            return .user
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
