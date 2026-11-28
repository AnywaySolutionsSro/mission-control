import Foundation

/// A device that reached the host's control socket through `mc-relay`: where it came from
/// and which key let it in. The host keeps one record per (address, key) pair.
public struct ClientDevice: Codable, Sendable, Hashable, Identifiable {
    public static let unknownAddress = "unknown"
    static let maxAddressLength = 64
    private static let addressScalars = Set("0123456789abcdefABCDEF.:".unicodeScalars)
    private static let fingerprintPrefix = "SHA256:"
    private static let fingerprintScalars = Set(
        "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789+/".unicodeScalars
    )
    /// A SHA-256 digest in unpadded base64.
    private static let fingerprintDigestLength = 43

    /// The client's IP address as sshd saw it (`SSH_CONNECTION`), or `unknownAddress`.
    public let address: String
    /// The `SHA256:…` fingerprint of the key named on the `authorized_keys` line, if any.
    public let keyFingerprint: String?
    public let firstSeen: Date
    public let lastSeen: Date
    /// How many times this device has connected.
    public let connections: Int

    public var id: String { address + "|" + (keyFingerprint ?? "") }

    public init(address: String, keyFingerprint: String?, firstSeen: Date, lastSeen: Date, connections: Int) {
        self.address = address
        self.keyFingerprint = keyFingerprint
        self.firstSeen = firstSeen
        self.lastSeen = lastSeen
        self.connections = connections
    }

    /// `raw` when it is an IP address literal (digits, hex, `.` and `:` only, at most 64
    /// characters); anything else reads as `unknownAddress`, so text from a relay can never
    /// carry markup, control characters or a made-up name into the log or a notification.
    public static func address(from raw: String?) -> String {
        guard let raw, !raw.isEmpty, raw.unicodeScalars.count <= maxAddressLength,
              raw.unicodeScalars.allSatisfy(addressScalars.contains)
        else { return unknownAddress }
        return raw
    }

    /// The client's address in sshd's `SSH_CONNECTION` ("client-ip client-port server-ip server-port").
    public static func address(fromConnection connection: String?) -> String {
        address(from: connection?.split(separator: " ").first.map(String.init))
    }

    /// `raw` when it is exactly `SHA256:` and 43 base64 characters, else nil.
    public static func fingerprint(from raw: String?) -> String? {
        guard let raw, raw.hasPrefix(fingerprintPrefix) else { return nil }
        let digest = raw.dropFirst(fingerprintPrefix.count).unicodeScalars
        guard digest.count == fingerprintDigestLength, digest.allSatisfy(fingerprintScalars.contains) else { return nil }
        return raw
    }
}
