import Foundation

/// Adds the app key's line to an `authorized_keys` file, only ever when the user presses
/// "Install on this Mac" on the Studio.
///
/// The file is rewritten atomically with mode 0600 after a timestamped backup of what was
/// there. Other lines are kept byte for byte. A line for the same key is replaced (so
/// changing the allowed networks does not leave the old, wider line behind), and
/// installing the same line twice changes nothing.
public struct AuthorizedKeysInstaller: Sendable {
    public enum Outcome: Equatable, Sendable {
        case installed
        /// An earlier line for this key was replaced.
        case replaced
        case alreadyInstalled
    }

    static let maxFileBytes = 1 << 20

    /// The `.ssh` directory: the user's own in the app, a temporary one in tests.
    public let directory: URL
    private let clock: @Sendable () -> Date

    public init(directory: URL, clock: @escaping @Sendable () -> Date = { Date() }) {
        self.directory = directory
        self.clock = clock
    }

    /// `~/.ssh` of the account running the app.
    public static func standard() -> AuthorizedKeysInstaller {
        AuthorizedKeysInstaller(directory: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh"))
    }

    public var file: URL { directory.appendingPathComponent("authorized_keys") }

    @discardableResult
    public func install(_ line: AuthorizedKeyLine) throws(AccessError) -> Outcome {
        // sshd's StrictModes accepts a directory others can read but not write.
        try SecureFiles.privateDirectory(directory.path, allowedMode: 0o755)
        let existing = try SecureFiles.regularFile(file.path)
        guard (existing?.data.count ?? 0) <= Self.maxFileBytes else { throw .refusedFile(file.path) }
        let old = existing.map { String(decoding: $0.data, as: UTF8.self) } ?? ""
        var lines = old.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        if lines.last == "" { lines.removeLast() }
        let sameKey = lines.indices.filter { Self.key(ofLine: lines[$0]) == line.key }
        if sameKey.count == 1, lines[sameKey[0]] == line.text, existing?.mode == 0o600 {
            return .alreadyInstalled
        }
        lines = lines.enumerated().filter { !sameKey.contains($0.offset) }.map(\.element) + [line.text]
        if let existing {
            try SecureFiles.replace(existing.data, at: backupPath(), mode: 0o600)
        }
        try SecureFiles.replace(Data((lines.joined(separator: "\n") + "\n").utf8), at: file.path, mode: 0o600)
        return sameKey.isEmpty ? .installed : .replaced
    }

    /// Whether a line for `key` is in the file (false when the file cannot be read).
    public func contains(_ key: SSHPublicKey) -> Bool {
        guard let existing = try? SecureFiles.regularFile(file.path) else { return false }
        return String(decoding: existing.data, as: UTF8.self).split(separator: "\n").contains { Self.key(ofLine: String($0)) == key }
    }

    func backupPath() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return file.path + ".mc-backup-" + formatter.string(from: clock())
    }

    /// The Ed25519 key an `authorized_keys` line is for, wherever its options end.
    static func key(ofLine line: String) -> SSHPublicKey? {
        guard !line.hasPrefix("#"), let range = line.range(of: SSHPublicKey.algorithm + " AAAA", options: .backwards) else { return nil }
        return SSHPublicKey(line: String(line[range.lowerBound...]))
    }
}
