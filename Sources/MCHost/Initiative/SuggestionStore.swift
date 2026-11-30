import Foundation
import MCProtocol

/// The suggestions feed's two tables in the host's SQLite store (spec §17.3): the items the
/// checks last reported, with the user's dismissals and snoozes, and the mutes. The tables
/// are migration 17 (`Migrations.all`).
struct SuggestionStore: Sendable {
    /// `dismissed_facts` holds the facts the user dismissed; the item stays hidden while a
    /// check reports those facts. `reported` is 0 for an item the last check of its kind
    /// left out, since `unreported_since`: it is kept only while it carries a dismissal or a
    /// snooze, and for at most `unreportedRetention`.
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
            unreported_since REAL,
            dismissed_facts TEXT,
            snoozed_until REAL
        ) STRICT
        """,
        // The kind is stored as sent, so a newer host's mute can still be listed and removed.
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
    /// At most this many items per kind are kept from one check; the rest are dropped.
    static let maxPerKind = 200
    /// A fact whose subject is longer than this (UTF-8 bytes) is dropped: it is part of the id.
    static let maxSubjectBytes = 256
    /// Longer texts are cut, with "…".
    static let maxTitleBytes = 200
    static let maxDetailBytes = 1000
    static let maxFactsBytes = 256
    /// A dismissal or snooze of an item no check reports ends after this long.
    static let unreportedRetention: TimeInterval = 7 * 86_400

    let store: Store

    init(store: Store) {
        self.store = store
    }

    /// A check's whole result for `kind`: each fact becomes (or stays) one item, keeping its
    /// first-seen date; items it no longer reports are removed. A dismissal ends when the
    /// facts change; a snooze ends when the urgency rises. Facts of another kind, a repeated
    /// id (the first one is kept), an over-long subject and facts past `maxPerKind` are dropped.
    /// A time that is not finite is refused (`StoreError.invalid`) and changes nothing.
    func replace(kind: Suggestion.Kind, with facts: [SuggestionFact], now: Date) throws {
        guard now.timeIntervalSince1970.isFinite else { throw StoreError.invalid("a suggestion time must be finite") }
        let accepted = Self.accepted(facts, kind: kind)
        let time = SQLValue.real(now.timeIntervalSince1970)
        try store.withDatabase { db in
            try db.transaction {
                try db.execute(
                    "DELETE FROM supervisor_suggestions WHERE reported = 0 AND unreported_since <= ?",
                    [.real(now.timeIntervalSince1970 - Self.unreportedRetention)])
                for fact in accepted { try upsert(fact, now: now, in: db) }
                let kept = Set(accepted.map(\.id))
                let previous = try db.query(
                    "SELECT id FROM supervisor_suggestions WHERE kind = ? AND reported = 1", [.text(kind.rawValue)]
                ) { try $0.text(0) }
                for id in previous where !kept.contains(id) {
                    try db.execute(
                        "UPDATE supervisor_suggestions SET reported = 0, unreported_since = ? WHERE id = ?",
                        [time, .text(id)])
                }
                try db.execute(
                    """
                    DELETE FROM supervisor_suggestions WHERE reported = 0 AND dismissed_facts IS NULL
                    AND (snoozed_until IS NULL OR snoozed_until <= ?)
                    """,
                    [time])
            }
        }
    }

    /// One item the host posts by itself (a wake's `stepReady` or `reviewReady`), the others
    /// of its kind kept. Bounded like `replace`'s; a dismissal ends when the facts change. A
    /// fact `replace` would drop, or a time that is not finite, is refused (`StoreError.invalid`).
    func post(_ fact: SuggestionFact, now: Date) throws {
        guard now.timeIntervalSince1970.isFinite else { throw StoreError.invalid("a suggestion time must be finite") }
        guard let accepted = Self.accepted([fact], kind: fact.kind).first else { throw StoreError.invalid("a suggestion out of bounds") }
        try store.withDatabase { db in try upsert(accepted, now: now, in: db) }
    }

    /// Items of `kinds` whose id is not in `keep` are no longer reported; like an item a check
    /// left out, one is kept only while it carries a dismissal or a snooze.
    func retire(kinds: [Suggestion.Kind], keeping keep: Set<String>, now: Date) throws {
        let time = SQLValue.real(now.timeIntervalSince1970)
        try store.withDatabase { db in
            try db.transaction {
                let reported = try db.query(
                    "SELECT id FROM supervisor_suggestions WHERE kind IN (\(BoardStore.placeholders(kinds.count))) AND reported = 1",
                    kinds.map { .text($0.rawValue) }
                ) { try $0.text(0) }
                for id in reported where !keep.contains(id) {
                    try db.execute(
                        "UPDATE supervisor_suggestions SET reported = 0, unreported_since = ? WHERE id = ?", [time, .text(id)])
                }
                try db.execute(
                    """
                    DELETE FROM supervisor_suggestions WHERE reported = 0 AND dismissed_facts IS NULL
                    AND (snoozed_until IS NULL OR snoozed_until <= ?)
                    """,
                    [time])
            }
        }
    }

    /// Whether the user put `subject`'s items away, in one read: an item of any of `kinds`
    /// about it is dismissed for exactly `facts` or snoozed past `now`, or `kind` is muted
    /// (whole, or for `subject`).
    func isPutAway(_ kind: Suggestion.Kind, subject: String, facts: String, kinds: [Suggestion.Kind], now: Date) throws -> Bool {
        let names = kinds.map { SQLValue.text($0.rawValue) }
        return try store.withDatabase { db in
            try db.query(
                """
                SELECT EXISTS (SELECT 1 FROM supervisor_suggestions WHERE subject = ? AND kind IN (\(BoardStore.placeholders(kinds.count)))
                               AND (dismissed_facts = ? OR snoozed_until > ?))
                    OR EXISTS (SELECT 1 FROM supervisor_suggestion_mutes WHERE kind = ? AND subject IN ('', ?))
                """,
                [.text(subject)] + names + [.text(facts), .real(now.timeIntervalSince1970), .text(kind.rawValue), .text(subject)]
            ) { $0.int(0) }[0] != 0
        }
    }

    /// The facts `replace` keeps, with their texts bounded.
    static func accepted(_ facts: [SuggestionFact], kind: Suggestion.Kind) -> [SuggestionFact] {
        var seen = Set<String>()
        let kept = facts.filter { fact in
            fact.kind == kind && fact.subject.utf8.count <= maxSubjectBytes && seen.insert(fact.id).inserted
        }
        return kept.prefix(maxPerKind).map { fact in
            SuggestionFact(
                kind: fact.kind, subject: fact.subject, projectPath: fact.projectPath,
                title: Headline.truncate(fact.title, maxBytes: maxTitleBytes),
                detail: Headline.truncate(fact.detail, maxBytes: maxDetailBytes), urgency: fact.urgency,
                facts: Headline.truncate(fact.facts, maxBytes: maxFactsBytes), action: fact.action)
        }
    }

    /// `column`'s urgency as a number, `info` 0 to `urgent` 2. Built from the enum's own
    /// fixed raw values, never from stored text.
    static func urgencyRank(_ column: String) -> String {
        let cases = Suggestion.Urgency.allCases.enumerated().map { "WHEN '\($0.element.rawValue)' THEN \($0.offset)" }
        return "CASE \(column) \(cases.joined(separator: " ")) ELSE 0 END"
    }

    private func upsert(_ fact: SuggestionFact, now: Date, in db: SQLiteDatabase) throws {
        let action = String(decoding: try JSONEncoder().encode(fact.action), as: UTF8.self)
        // Every SET expression reads the row as it was before this statement.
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
                snoozed_until = CASE WHEN \(Self.urgencyRank("excluded.urgency")) > \(Self.urgencyRank("urgency"))
                    THEN NULL ELSE snoozed_until END,
                facts = excluded.facts, reported = 1, unreported_since = NULL
            """,
            [.text(fact.id), .text(fact.kind.rawValue), .text(fact.subject), fact.projectPath.map(SQLValue.text) ?? .null,
             .text(fact.title), .text(fact.detail), .text(fact.urgency.rawValue), .text(fact.facts), .text(action),
             .real(now.timeIntervalSince1970)])
    }

    /// The feed at `now`: reported items that are not dismissed for their current facts, not
    /// snoozed and not muted; only `projectPath`'s when one is given. Urgent first, then
    /// soon, then the oldest; at most `maxShown`, with the count of the rest.
    func visible(now: Date, projectPath: String?) throws -> (items: [Suggestion], more: Int) {
        let project = projectPath.map(SQLValue.text) ?? .null
        let all = try store.withDatabase { db in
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
                [.real(now.timeIntervalSince1970), project, project],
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

    /// Hides item `id` until `until`, or until its urgency rises. False when no check reports it.
    func snooze(_ id: String, until: Date) throws -> Bool {
        try update(
            "UPDATE supervisor_suggestions SET snoozed_until = ? WHERE id = ? AND reported = 1",
            [.real(until.timeIntervalSince1970), .text(id)])
    }

    private func update(_ sql: String, _ binds: [SQLValue]) throws -> Bool {
        try store.withDatabase { db in
            try db.execute(sql, binds)
            return try db.query("SELECT changes()") { $0.int(0) }[0] > 0
        }
    }
}
