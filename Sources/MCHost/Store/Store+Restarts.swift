import CryptoKit
import Foundation
import MCProtocol

/// What the host must still know after it restarted: the processes each terminal window
/// ran when it opened (a return then waits for them), the presence proofs already used
/// (one is never accepted twice, before or after a restart), and the sessions the user set
/// aside whose helper folder could not be checked (housekeeping lists those folders).
extension Store {
    /// The most processes kept for one terminal (`TerminalHandoff.maxProcesses`).
    static let maxTerminalProcesses = 8

    /// The most set-aside sessions kept: older ones are forgotten (their folders then stay
    /// where they are, unlisted).
    static let maxSetAside = 512

    /// 21: one row per process of a session's terminal window, one per presence proof that
    /// was used, keyed by the SHA-256 of what was signed, until it expires, and one per
    /// session set aside with its helper folder unchecked.
    static let restartsMigration = [
        """
        CREATE TABLE IF NOT EXISTS terminal_processes (
            session_id TEXT NOT NULL,
            pid INTEGER NOT NULL,
            pgid INTEGER NOT NULL,
            started_us INTEGER NOT NULL
        ) STRICT
        """,
        "CREATE INDEX IF NOT EXISTS terminal_processes_session ON terminal_processes (session_id)",
        """
        CREATE TABLE IF NOT EXISTS spent_presence (
            message_hash TEXT PRIMARY KEY NOT NULL,
            signed_at REAL NOT NULL
        ) STRICT
        """,
        """
        CREATE TABLE IF NOT EXISTS set_aside_folders (
            session_id TEXT PRIMARY KEY NOT NULL,
            set_aside_at REAL NOT NULL
        ) STRICT
        """,
    ]

    // MARK: Terminal processes

    /// Replaces the processes kept for the session's terminal (none forgets them). At most
    /// `maxTerminalProcesses` are kept; a time that cannot be a process's start is skipped.
    func saveTerminalProcesses(_ processes: [ProcessIdentity], sessionId: String) throws {
        try queue.sync {
            try database.transaction {
                try database.execute("DELETE FROM terminal_processes WHERE session_id = ?", [.text(sessionId)])
                for process in processes.prefix(Self.maxTerminalProcesses) {
                    guard let started = OrphanReaper.microseconds(process.startedAt) else { continue }
                    try database.execute(
                        "INSERT INTO terminal_processes (session_id, pid, pgid, started_us) VALUES (?, ?, ?, ?)",
                        [.text(sessionId), .int(Int64(process.pid)), .int(Int64(process.pgid)), .int(started)])
                }
            }
        }
    }

    /// The processes kept for the session's terminal, in the order they were saved. A row
    /// whose numbers do not fit a process is skipped.
    func terminalProcesses(sessionId: String) throws -> [ProcessIdentity] {
        try queue.sync {
            try database.query(
                "SELECT pid, pgid, started_us FROM terminal_processes WHERE session_id = ? ORDER BY rowid LIMIT ?",
                [.text(sessionId), .int(Int64(Self.maxTerminalProcesses))]
            ) { row -> ProcessIdentity? in
                guard let pid = Int32(exactly: row.int(0)), let pgid = Int32(exactly: row.int(1)) else { return nil }
                return ProcessIdentity(
                    pid: pid, pgid: pgid, startedAt: Date(timeIntervalSince1970: Double(row.int(2)) / OrphanReaper.microsecondsPerSecond))
            }.compactMap { $0 }
        }
    }

    // MARK: Spent presence proofs

    /// Records that the proof over `message`, signed at `signedAt`, was used. Proofs signed
    /// before `forgetBefore` are forgotten first: they are refused as stale anyway. False
    /// when the proof was used before, or when `limit` proofs are already kept.
    func spendPresence(_ message: Data, signedAt: Date, forgetBefore: Date, limit: Int) throws -> Bool {
        let key = SHA256.hash(data: message).map { String(format: "%02x", $0) }.joined()
        return try queue.sync {
            try database.transaction {
                try database.execute(
                    "DELETE FROM spent_presence WHERE signed_at < ?", [.real(forgetBefore.timeIntervalSince1970)])
                let seen = try database.query("SELECT 1 FROM spent_presence WHERE message_hash = ?", [.text(key)]) { _ in true }
                let kept = try database.query("SELECT 1 FROM spent_presence LIMIT ?", [.int(Int64(limit))]) { _ in true }.count
                guard seen.isEmpty, kept < limit else { return false }
                try database.execute(
                    "INSERT INTO spent_presence (message_hash, signed_at) VALUES (?, ?)",
                    [.text(key), .real(signedAt.timeIntervalSince1970)])
                return true
            }
        }
    }

    // MARK: Sessions set aside

    /// Records that session `sessionId` was set aside with its helper folder left as it
    /// was. At most `maxSetAside` are kept, the newest.
    func setAside(sessionId: String, at date: Date) throws {
        try queue.sync {
            try database.transaction {
                try database.execute(
                    "INSERT OR REPLACE INTO set_aside_folders (session_id, set_aside_at) VALUES (?, ?)",
                    [.text(sessionId), .real(date.timeIntervalSince1970)])
                try database.execute(
                    """
                    DELETE FROM set_aside_folders WHERE session_id NOT IN
                        (SELECT session_id FROM set_aside_folders ORDER BY set_aside_at DESC, rowid DESC LIMIT ?)
                    """, [.int(Int64(Self.maxSetAside))])
            }
        }
    }

    /// The sessions set aside, newest first.
    func setAsideSessions() throws -> [String] {
        try queue.sync {
            try database.query(
                "SELECT session_id FROM set_aside_folders ORDER BY set_aside_at DESC, rowid DESC LIMIT ?",
                [.int(Int64(Self.maxSetAside))]) { try $0.text(0) }
        }
    }
}
