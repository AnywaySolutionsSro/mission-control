import Foundation
import MCProtocol

/// The suggestions feed's two tables in the host's SQLite store (spec §17.3): the items the
/// checks last reported, with the user's dismissals and snoozes, and the mutes.
///
/// The tables are created in place by every method (`IF NOT EXISTS`), not by a migration:
/// the migration list belongs to the structured-sessions plan (task I1), and this keeps the
/// two plans from editing one file.
struct SuggestionStore: Sendable {
    /// `dismissed_facts` holds the facts the user dismissed; the item stays hidden while a
    /// check reports those facts. `reported` is 0 for an item the last check of its kind
    /// left out: it is kept only while it carries a dismissal or a snooze.
    static let schema = [
        """
        CREATE TABLE IF NOT EXISTS supervisor_suggestions (
            id TEXT PRIMARY KEY NOT NULL,
            kind TEXT NOT NULL,
            subject TEXT NOT NULL,
            project_path TEXT,
            title TEXT NOT NULL,
            detail TEXT NOT NULL,
            urgency TEXT NOT NULL,
            facts TEXT NOT NULL,
            action TEXT NOT NULL,
            first_seen REAL NOT NULL,
            reported INTEGER NOT NULL,
            dismissed_facts TEXT,
            snoozed_until REAL
        ) STRICT
        """,
        // An empty subject mutes the whole kind.
        """
        CREATE TABLE IF NOT EXISTS supervisor_suggestion_mutes (
            kind TEXT NOT NULL,
            subject TEXT NOT NULL,
            PRIMARY KEY (kind, subject)
        ) STRICT
        """,
    ]

    /// At most this many items are shown; the rest are counted.
    static let maxShown = 50

    let store: Store

    init(store: Store) {
        self.store = store
    }

    /// Runs `body` with the tables in place.
    private func withTables<T>(_ body: (SQLiteDatabase) throws -> T) throws -> T {
        try store.withDatabase { db in
            for statement in Self.schema { try db.execute(statement) }
            return try body(db)
        }
    }

    /// A check's whole result for `kind`: each fact becomes (or stays) one item, keeping its
    /// first-seen date; items it no longer reports are removed. A dismissal ends when the
    /// facts change.
    func replace(kind: Suggestion.Kind, with facts: [SuggestionFact], now: Date) throws {
        try withTables { db in
            try db.transaction {
                let reported = facts.filter { $0.kind == kind }
                for fact in reported { try upsert(fact, now: now, in: db) }
                let kept = Set(reported.map(\.id))
                let previous = try db.query(
                    "SELECT id FROM supervisor_suggestions WHERE kind = ? AND reported = 1", [.text(kind.rawValue)]
                ) { try $0.text(0) }
                for id in previous where !kept.contains(id) {
                    try db.execute("UPDATE supervisor_suggestions SET reported = 0 WHERE id = ?", [.text(id)])
                }
                try db.execute(
                    """
                    DELETE FROM supervisor_suggestions WHERE reported = 0 AND dismissed_facts IS NULL
                    AND (snoozed_until IS NULL OR snoozed_until <= ?)
                    """,
                    [.real(now.timeIntervalSince1970)])
            }
        }
    }

    private func upsert(_ fact: SuggestionFact, now: Date, in db: SQLiteDatabase) throws {
        let action = String(decoding: try JSONEncoder().encode(fact.action), as: UTF8.self)
        try db.execute(
            """
            INSERT INTO supervisor_suggestions
                (id, kind, subject, project_path, title, detail, urgency, facts, action, first_seen, reported)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 1)
            ON CONFLICT (id) DO UPDATE SET
                project_path = excluded.project_path, title = excluded.title, detail = excluded.detail,
                urgency = excluded.urgency, action = excluded.action,
                first_seen = CASE WHEN reported = 0 THEN excluded.first_seen ELSE first_seen END,
                dismissed_facts = CASE WHEN facts = excluded.facts THEN dismissed_facts ELSE NULL END,
                facts = excluded.facts, reported = 1
            """,
            [.text(fact.id), .text(fact.kind.rawValue), .text(fact.subject), fact.projectPath.map(SQLValue.text) ?? .null,
             .text(fact.title), .text(fact.detail), .text(fact.urgency.rawValue), .text(fact.facts), .text(action),
             .real(now.timeIntervalSince1970)])
    }

    /// The feed at `now`: reported items that are not dismissed for their current facts, not
    /// snoozed and not muted; only `projectPath`'s when one is given. Urgent first, then
    /// soon, then the oldest; at most `maxShown`, with the count of the rest.
    func visible(now: Date, projectPath: String?) throws -> (items: [Suggestion], more: Int) {
        let all = try withTables { db in
            try db.query(
                """
                SELECT id, kind, subject, project_path, title, detail, urgency, facts, action, first_seen
                FROM supervisor_suggestions AS s
                WHERE reported = 1 AND (dismissed_facts IS NULL OR dismissed_facts != facts)
                AND (snoozed_until IS NULL OR snoozed_until <= ?)
                AND (? IS NULL OR project_path = ?)
                AND NOT EXISTS (SELECT 1 FROM supervisor_suggestion_mutes AS m
                                WHERE m.kind = s.kind AND (m.subject = '' OR m.subject = s.subject))
                """,
                [.real(now.timeIntervalSince1970), projectPath.map(SQLValue.text) ?? .null,
                 projectPath.map(SQLValue.text) ?? .null],
                row: Self.suggestion)
        }
        let sorted = all.sorted { lhs, rhs in
            if lhs.urgency != rhs.urgency { return lhs.urgency > rhs.urgency }
            return (lhs.firstSeen, lhs.id) < (rhs.firstSeen, rhs.id)
        }
        return (Array(sorted.prefix(Self.maxShown)), max(0, sorted.count - Self.maxShown))
    }

    /// A stored value a newer host wrote reads leniently: an unknown kind as `.unknown`, an
    /// unknown urgency as `.info`, an unreadable action as `.none`.
    private static func suggestion(_ row: Row) throws -> Suggestion {
        let action = (try? JSONDecoder().decode(Suggestion.Action.self, from: Data(try row.text(8).utf8))) ?? .none
        return Suggestion(
            id: try row.text(0), kind: Suggestion.Kind(rawValue: try row.text(1)) ?? .unknown,
            subject: try row.text(2), projectPath: try row.optionalText(3), title: try row.text(4),
            detail: try row.text(5), urgency: Suggestion.Urgency(rawValue: try row.text(6)) ?? .info,
            facts: try row.text(7), action: action, firstSeen: Date(timeIntervalSince1970: row.real(9)))
    }

    /// Hides item `id` until its facts change. False when no check reports it.
    func dismiss(_ id: String) throws -> Bool {
        try update("UPDATE supervisor_suggestions SET dismissed_facts = facts WHERE id = ? AND reported = 1", [.text(id)])
    }

    /// Hides item `id` until `until`. False when no check reports it.
    func snooze(_ id: String, until: Date) throws -> Bool {
        try update(
            "UPDATE supervisor_suggestions SET snoozed_until = ? WHERE id = ? AND reported = 1",
            [.real(until.timeIntervalSince1970), .text(id)])
    }

    private func update(_ sql: String, _ binds: [SQLValue]) throws -> Bool {
        try withTables { db in
            try db.execute(sql, binds)
            return try db.query("SELECT changes()") { $0.int(0) }[0] > 0
        }
    }

    /// "Don't suggest this again" for one subject of `kind`, or (nil or empty) the whole kind.
    func mute(kind: Suggestion.Kind, subject: String?) throws {
        try withTables { db in
            try db.execute(
                "INSERT OR IGNORE INTO supervisor_suggestion_mutes (kind, subject) VALUES (?, ?)",
                [.text(kind.rawValue), .text(subject ?? "")])
        }
    }

    /// Undoes `mute(kind:subject:)`.
    func unmute(kind: Suggestion.Kind, subject: String?) throws {
        try withTables { db in
            try db.execute(
                "DELETE FROM supervisor_suggestion_mutes WHERE kind = ? AND subject = ?",
                [.text(kind.rawValue), .text(subject ?? "")])
        }
    }

    /// Every mute, by kind then subject; a whole-kind mute has a nil subject and comes first.
    func mutes() throws -> [(kind: Suggestion.Kind, subject: String?)] {
        try withTables { db in
            try db.query("SELECT kind, subject FROM supervisor_suggestion_mutes ORDER BY kind, subject") { row in
                let subject = try row.text(1)
                return (Suggestion.Kind(rawValue: try row.text(0)) ?? .unknown, subject.isEmpty ? nil : subject)
            }
        }
    }
}
