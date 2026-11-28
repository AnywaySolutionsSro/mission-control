import Foundation

/// Where the supervisor's Anthropic API key comes from (the Keychain in the app). The key
/// is read for each run and passed only in that child's environment: never in an argument,
/// a file, a log line or a message to a client. `nil` (no key stored) leaves the supervisor
/// `notConfigured`.
public protocol APIKeyProvider: Sendable {
    func apiKey() async -> String?
}

/// A usable key: non-empty, printable ASCII, no whitespace, and of a sane length.
enum APIKeyCheck {
    static let maxLength = 512

    static func isUsable(_ key: String?) -> Bool {
        guard let key, !key.isEmpty, key.utf8.count <= maxLength else { return false }
        return key.utf8.allSatisfy { $0 > 0x20 && $0 < 0x7F }
    }
}
