import CryptoKit
import Foundation

/// What a button on a phone push asks for. `test` decides nothing (Settings' test push).
public enum PhoneVerdict: String, Sendable, CaseIterable {
    case allow = "a"
    case deny = "d"
    case test = "t"
}

/// The signed content of one button: which decision, which verdict, until when, a nonce
/// that makes it single use, and the SHA-256 of the exact command the push showed, so the
/// button answers that command and no other.
public struct PhoneToken: Equatable, Sendable {
    static let nonceByteCount = 16

    public let decision: UUID
    public let verdict: PhoneVerdict
    /// Unix seconds; the token is refused from this moment on.
    public let expiry: Int64
    /// 16 random bytes, base64url.
    public let nonce: String
    /// `commandHash(of:)` the decision's detail when the button was made.
    public let command: String

    public init(decision: UUID, verdict: PhoneVerdict, expiry: Int64, nonce: String, command: String) {
        self.decision = decision
        self.verdict = verdict
        self.expiry = expiry
        self.nonce = nonce
        self.command = command
    }

    /// SHA-256 of the exact bytes of `detail`, base64url (43 characters). Notes, when there
    /// are any, are hashed with it, each after a NUL (a byte no detail or note is shown
    /// with), so a detail with notes never hashes like a detail without.
    public static func commandHash(of detail: String, notes: [String] = []) -> String {
        let whole = notes.reduce(detail) { $0 + "\u{0}" + $1 }
        return Base64URL.encode(Data(SHA256.hash(data: Data(whole.utf8))))
    }

    /// A fresh 16 byte nonce from the system's secure generator.
    public static func makeNonce() -> String {
        var generator = SystemRandomNumberGenerator()
        return Base64URL.encode(Data((0..<nonceByteCount).map { _ in UInt8.random(in: .min ... .max, using: &generator) }))
    }
}

/// Signs and checks phone tokens with HMAC-SHA256 under a 32 byte secret that never
/// leaves this Mac.
///
/// Wire form, ASCII, 164 bytes: `mc2.<decision uuid>.<a|d|t>.<expiry>.<nonce>.<command hash>.<mac>` where
/// `mac` is the base64url HMAC of everything before its dot. Every field has one accepted
/// spelling, so two different strings never verify as the same token, and the verdict is
/// inside the signed bytes: a deny token cannot be turned into an approve.
public struct PhoneTokenSigner: Sendable {
    public static let secretByteCount = 32
    /// Longer replies are refused before any parsing.
    public static let maxTokenBytes = 200
    static let version = "mc2"
    static let macLength = 43
    static let nonceLength = 22
    static let hashLength = 43
    static let maxExpiryDigits = 12

    private let key: SymmetricKey

    /// `nil` unless `secret` is exactly 32 bytes.
    public init?(secret: Data) {
        guard secret.count == Self.secretByteCount else { return nil }
        key = SymmetricKey(data: secret)
    }

    init(key: SymmetricKey) {
        self.key = key
    }

    public func sign(_ token: PhoneToken) -> String {
        let signed = [
            Self.version, token.decision.uuidString.lowercased(), token.verdict.rawValue, String(token.expiry), token.nonce,
            token.command,
        ].joined(separator: ".")
        return seal(signed)
    }

    /// The token, when `text` is well formed and its signature is right. Says nothing about
    /// expiry or reuse: `PhoneApprovals` checks those. The signature is compared in constant
    /// time, and before any field is looked at.
    public func verify(_ text: String) -> PhoneToken? {
        guard text.utf8.count <= Self.maxTokenBytes else { return nil }
        let parts = text.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        // The MAC must be spelled canonically too: base64 has spare bits in its last character.
        guard parts.count == 7, parts[6].utf8.count == Self.macLength,
              let given = Base64URL.decode(parts[6]), Base64URL.encode(given) == parts[6]
        else { return nil }
        let signed = parts[0..<6].joined(separator: ".")
        guard HMAC<SHA256>.isValidAuthenticationCode(given, authenticating: Data(signed.utf8), using: key) else {
            return nil
        }
        // Only a holder of the secret can have produced these fields; they are still parsed strictly.
        guard parts[0] == Self.version,
              let decision = UUID(uuidString: parts[1]), decision.uuidString.lowercased() == parts[1],
              let verdict = PhoneVerdict(rawValue: parts[2]),
              parts[3].utf8.count <= Self.maxExpiryDigits, let expiry = Int64(parts[3]), String(expiry) == parts[3],
              parts[4].utf8.count == Self.nonceLength, Base64URL.decode(parts[4]) != nil,
              parts[5].utf8.count == Self.hashLength, let hash = Base64URL.decode(parts[5]), Base64URL.encode(hash) == parts[5]
        else { return nil }
        return PhoneToken(decision: decision, verdict: verdict, expiry: expiry, nonce: parts[4], command: parts[5])
    }

    /// `signed` followed by a dot and its MAC.
    func seal(_ signed: String) -> String {
        signed + "." + Base64URL.encode(Data(HMAC<SHA256>.authenticationCode(for: Data(signed.utf8), using: key)))
    }
}

/// Base64 with `-` and `_` and no padding (RFC 4648 §5), so tokens need no quoting in an
/// ntfy `Actions` header.
enum Base64URL {
    private static let alphabet = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_".utf8)

    static func encode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// `nil` for anything outside the alphabet (padding included) or an impossible length.
    static func decode(_ text: String) -> Data? {
        guard text.utf8.allSatisfy(alphabet.contains) else { return nil }
        let standard = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        return Data(base64Encoded: standard + String(repeating: "=", count: (4 - standard.utf8.count % 4) % 4))
    }
}
