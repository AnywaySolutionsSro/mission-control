import CryptoKit
import Foundation
import MCProtocol

/// One row of the grants' audit trail: a grant given, used, revoked or expired.
///
/// A `used` row holds the proposal's id and the SHA-256 of its action, never the action
/// itself, so the trail never repeats a prompt. Every other kind holds neither.
struct AuditEntry: Sendable, Equatable {
    enum Kind: String, Sendable {
        case given, used, revoked, expired
    }

    let kind: Kind
    let grantId: UUID
    let proposalId: UUID?
    /// Lowercase hex SHA-256 of the action's JSON (keys sorted), on a `used` row only.
    let payloadHash: String?
    let at: Date

    private init(kind: Kind, grantId: UUID, proposalId: UUID?, payloadHash: String?, at: Date) {
        self.kind = kind
        self.grantId = grantId
        self.proposalId = proposalId
        self.payloadHash = payloadHash
        self.at = at
    }

    static func given(grantId: UUID, at: Date) -> AuditEntry {
        AuditEntry(kind: .given, grantId: grantId, proposalId: nil, payloadHash: nil, at: at)
    }

    static func revoked(grantId: UUID, at: Date) -> AuditEntry {
        AuditEntry(kind: .revoked, grantId: grantId, proposalId: nil, payloadHash: nil, at: at)
    }

    static func expired(grantId: UUID, at: Date) -> AuditEntry {
        AuditEntry(kind: .expired, grantId: grantId, proposalId: nil, payloadHash: nil, at: at)
    }

    /// The row written before an action is carried out under the grant. Throws when the
    /// action cannot be encoded.
    static func used(grantId: UUID, proposalId: UUID, action: ThreadAction, at: Date) throws -> AuditEntry {
        AuditEntry(kind: .used, grantId: grantId, proposalId: proposalId, payloadHash: try payloadHash(of: action), at: at)
    }

    static func payloadHash(of action: ThreadAction) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return SHA256.hash(data: try encoder.encode(action)).map { String(format: "%02x", $0) }.joined()
    }

    /// A stored row, or nil when its kind is unknown, an id is not a UUID, or it does not have
    /// a proposal id and a 64-character lowercase hex hash exactly when it is `used`.
    static func read(kind: String, grantId: String, proposalId: String?, payloadHash: String?, at: Date) -> AuditEntry? {
        guard let kind = Kind(rawValue: kind), let grant = UUID(uuidString: grantId) else { return nil }
        let proposal = proposalId.flatMap(UUID.init(uuidString:))
        guard (proposal == nil) == (proposalId == nil) else { return nil }
        if kind == .used {
            guard let proposal, let payloadHash, isHash(payloadHash) else { return nil }
            return AuditEntry(kind: kind, grantId: grant, proposalId: proposal, payloadHash: payloadHash, at: at)
        }
        guard proposal == nil, payloadHash == nil else { return nil }
        return AuditEntry(kind: kind, grantId: grant, proposalId: nil, payloadHash: nil, at: at)
    }

    private static func isHash(_ text: String) -> Bool {
        text.utf8.count == 64 && text.utf8.allSatisfy { (0x30...0x39).contains($0) || (0x61...0x66).contains($0) }
    }
}

/// The append-only audit trail of standing grants, `supervisor_audit` in the host's SQLite
/// store. Triggers refuse every update, every delete, and an insert that would replace a row
/// (`INSERT OR REPLACE` deletes without firing a delete trigger). Not a
/// numbered migration: every method first runs `schema`, which is idempotent.
struct AuditStore: Sendable {
    static let schema = [
        """
        CREATE TABLE IF NOT EXISTS supervisor_audit (
            seq INTEGER PRIMARY KEY,
            kind TEXT NOT NULL,
            grant_id TEXT NOT NULL,
            proposal_id TEXT,
            payload_hash TEXT,
            at REAL NOT NULL
        ) STRICT
        """,
        "CREATE INDEX IF NOT EXISTS supervisor_audit_grant ON supervisor_audit (grant_id, kind)",
        """
        CREATE TRIGGER IF NOT EXISTS supervisor_audit_no_replace BEFORE INSERT ON supervisor_audit
        WHEN EXISTS (SELECT 1 FROM supervisor_audit WHERE seq = NEW.seq)
        BEGIN SELECT RAISE(ABORT, 'the supervisor audit is append-only'); END
        """,
        """
        CREATE TRIGGER IF NOT EXISTS supervisor_audit_no_update BEFORE UPDATE ON supervisor_audit
        BEGIN SELECT RAISE(ABORT, 'the supervisor audit is append-only'); END
        """,
        """
        CREATE TRIGGER IF NOT EXISTS supervisor_audit_no_delete BEFORE DELETE ON supervisor_audit
        BEGIN SELECT RAISE(ABORT, 'the supervisor audit is append-only'); END
        """,
    ]

    /// The most rows one read returns.
    static let maxRead = 512
    /// Characters of a stored text column read back: longer than any valid value, so a cut
    /// value fails its check.
    static let maxColumnCharacters = 80
    /// Seconds since 1970 an entry's time may be.
    static let validTimes = 0...Date.distantFuture.timeIntervalSince1970

    let store: Store

    init(store: Store) {
        self.store = store
    }

    /// Adds the entry. A time outside `validTimes` is a store error and nothing is written.
    func append(_ entry: AuditEntry) throws {
        try store.withDatabase { db in
            try Self.makeSchema(db)
            try Self.insert(entry, into: db)
        }
    }

    /// The newest entries first, at most `limit` (clamped to 0...`maxRead`). Rows of an
    /// unknown shape or with a time outside `validTimes` are left out.
    func latest(limit: Int) throws -> [AuditEntry] {
        let count = min(max(limit, 0), Self.maxRead)
        guard count > 0 else { return [] }
        return try store.withDatabase { db in
            try Self.makeSchema(db)
            return try db.query(
                """
                SELECT substr(kind, 1, ?1), substr(grant_id, 1, ?1), substr(proposal_id, 1, ?1),
                       substr(payload_hash, 1, ?1), at
                FROM supervisor_audit ORDER BY seq DESC LIMIT ?2
                """,
                [.int(Int64(Self.maxColumnCharacters)), .int(Int64(count))]
            ) { row -> AuditEntry? in
                let seconds = row.real(4)
                guard Self.validTimes.contains(seconds) else { return nil }
                return AuditEntry.read(
                    kind: try row.text(0), grantId: try row.text(1), proposalId: try row.optionalText(2),
                    payloadHash: try row.optionalText(3), at: Date(timeIntervalSince1970: seconds))
            }.compactMap { $0 }
        }
    }

    /// Writes the entry on a connection already in use: `GrantStore` calls it inside its own
    /// transaction, so a grant and its audit row are written together or not at all.
    static func insert(_ entry: AuditEntry, into db: SQLiteDatabase) throws {
        let seconds = entry.at.timeIntervalSince1970
        guard validTimes.contains(seconds) else { throw StoreError.invalid("audit time out of range") }
        try db.execute(
            "INSERT INTO supervisor_audit (kind, grant_id, proposal_id, payload_hash, at) VALUES (?, ?, ?, ?, ?)",
            [.text(entry.kind.rawValue), .text(entry.grantId.uuidString),
             entry.proposalId.map { .text($0.uuidString) } ?? .null, entry.payloadHash.map(SQLValue.text) ?? .null,
             .real(seconds)])
    }

    static func makeSchema(_ db: SQLiteDatabase) throws {
        for statement in schema {
            try db.execute(statement)
        }
    }
}
