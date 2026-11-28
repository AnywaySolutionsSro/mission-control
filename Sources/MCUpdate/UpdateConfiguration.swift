import Foundation

/// Why the updater stays off.
public enum UpdateConfigurationError: Error, Equatable, Sendable {
    /// No real key was substituted into Info.plist (a development build).
    case missingPublicKey
    case invalidPublicKey
    case missingFeedURL
    case insecureFeedURL
    /// An HTTPS feed, but not the project's pinned one.
    case unexpectedFeedURL
    /// A Sparkle setting is missing or weaker than the policy (named by its Info.plist key).
    case unsafeSetting(String)

    public var message: String {
        switch self {
        case .missingPublicKey: "no Sparkle public key in Info.plist (development build)"
        case .invalidPublicKey: "SUPublicEDKey is not a valid EdDSA public key"
        case .missingFeedURL: "no update feed (SUFeedURL) in Info.plist"
        case .insecureFeedURL: "the update feed must be an HTTPS URL"
        case .unexpectedFeedURL: "the update feed must be \(UpdateConfiguration.feedURL.absoluteString)"
        case .unsafeSetting(let key): "Info.plist setting \(key) is missing or unsafe"
        }
    }
}

/// The update policy, checked against the app's Info.plist before Sparkle is started.
///
/// Sparkle itself refuses an update whose archive is not EdDSA-signed by `SUPublicEDKey`
/// once `SUVerifyUpdateBeforeExtraction` is on, and an unsigned appcast once
/// `SURequireSignedFeed` is on. This check makes sure those switches are set, that the feed
/// is HTTPS, and that nothing is ever installed without asking.
public struct UpdateConfiguration: Equatable, Sendable {
    public static let feedURL = URL(
        string: "https://github.com/AnywaySolutionsSro/mission-control/releases/latest/download/appcast.xml"
    )!
    public static let checkInterval = 86400
    /// What build-app.sh replaces with `MC_SPARKLE_PUBLIC_KEY`.
    public static let publicKeyPlaceholder = "__SPARKLE_PUBLIC_ED_KEY__"
    static let ed25519KeyLength = 32

    /// Boolean settings and the only value each may have.
    static let requiredFlags: [(key: String, value: Bool)] = [
        ("SUEnableAutomaticChecks", true),
        ("SUAutomaticallyUpdate", false),
        ("SUAllowsAutomaticUpdates", false),
        ("SUVerifyUpdateBeforeExtraction", true),
        ("SURequireSignedFeed", true),
    ]
    /// Settings that must be absent: legacy DSA keys, and JavaScript in release notes.
    static let forbiddenKeys = ["SUPublicDSAKey", "SUPublicDSAKeyFile", "SUEnableJavaScript"]

    public let feedURL: URL
    public let publicKey: String

    public static func validate(_ info: [String: Any]?) throws(UpdateConfigurationError) -> UpdateConfiguration {
        let info = info ?? [:]
        let publicKey = try validKey(info["SUPublicEDKey"])
        let feedURL = try validFeed(info["SUFeedURL"])
        for flag in requiredFlags where info[flag.key] as? Bool != flag.value {
            throw .unsafeSetting(flag.key)
        }
        guard (info["SUScheduledCheckInterval"] as? NSNumber)?.doubleValue == Double(checkInterval) else {
            throw .unsafeSetting("SUScheduledCheckInterval")
        }
        if let key = forbiddenKeys.first(where: { info[$0] != nil }) {
            throw .unsafeSetting(key)
        }
        return UpdateConfiguration(feedURL: feedURL, publicKey: publicKey)
    }

    private static func validKey(_ value: Any?) throws(UpdateConfigurationError) -> String {
        if value == nil { throw .missingPublicKey }
        if let text = value as? String, text.isEmpty || text == publicKeyPlaceholder {
            throw .missingPublicKey
        }
        guard let text = value as? String,
              Data(base64Encoded: text)?.count == ed25519KeyLength
        else { throw .invalidPublicKey }
        return text
    }

    private static func validFeed(_ value: Any?) throws(UpdateConfigurationError) -> URL {
        guard let text = value as? String, !text.isEmpty, let url = URL(string: text) else {
            throw .missingFeedURL
        }
        guard url.scheme?.lowercased() == "https", url.host()?.isEmpty == false else {
            throw .insecureFeedURL
        }
        guard url == feedURL else { throw .unexpectedFeedURL }
        return url
    }
}
