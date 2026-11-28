import Foundation
import MCProtocol

/// The devices that have connected through `mc-relay` (G5), one row per address and key.
extension Store {
    /// The most devices kept; the least recently seen go first.
    public static let maxClients = 500

    /// Whether this address and key pair has connected before.
    public func isKnownClient(address: String, keyFingerprint: String?) throws -> Bool {
        try queue.sync {
            try !database.query(
                "SELECT 1 FROM clients WHERE address = ? AND key_fingerprint = ?",
                [.text(address), .text(keyFingerprint ?? "")]
            ) { $0.int(0) }.isEmpty
        }
    }

    /// Records one connection at `now`. `isNew` is true the first time this address and
    /// key pair is seen. The table keeps the `maxClients` most recently seen devices.
    public func recordClient(address: String, keyFingerprint: String?, at now: Date) throws -> (device: ClientDevice, isNew: Bool) {
        try queue.sync {
            let key = keyFingerprint ?? ""
            let time = now.timeIntervalSince1970
            return try database.transaction {
                let known = try database.query(
                    "SELECT 1 FROM clients WHERE address = ? AND key_fingerprint = ?", [.text(address), .text(key)]
                ) { $0.int(0) }
                try database.execute(
                    """
                    INSERT INTO clients (address, key_fingerprint, first_seen, last_seen, connections)
                    VALUES (?, ?, ?, ?, 1)
                    ON CONFLICT (address, key_fingerprint)
                    DO UPDATE SET last_seen = excluded.last_seen, connections = connections + 1
                    """,
                    [.text(address), .text(key), .real(time), .real(time)]
                )
                let device = try database.query(
                    Self.clientColumns + " WHERE address = ? AND key_fingerprint = ?", [.text(address), .text(key)],
                    row: Self.client
                )[0]
                try database.execute(
                    "DELETE FROM clients WHERE rowid NOT IN"
                        + " (SELECT rowid FROM clients ORDER BY last_seen DESC, rowid DESC LIMIT ?)",
                    [.int(Int64(Self.maxClients))]
                )
                return (device, known.isEmpty)
            }
        }
    }

    /// Every known device, the most recently connected first.
    public func clients() throws -> [ClientDevice] {
        try queue.sync {
            try database.query(Self.clientColumns + " ORDER BY last_seen DESC, address", row: Self.client)
        }
    }

    private static let clientColumns = "SELECT address, key_fingerprint, first_seen, last_seen, connections FROM clients"

    private static func client(_ row: Row) throws -> ClientDevice {
        let key = try row.text(1)
        return ClientDevice(
            address: try row.text(0),
            keyFingerprint: key.isEmpty ? nil : key,
            firstSeen: Date(timeIntervalSince1970: row.real(2)),
            lastSeen: Date(timeIntervalSince1970: row.real(3)),
            connections: Int(row.int(4))
        )
    }
}
