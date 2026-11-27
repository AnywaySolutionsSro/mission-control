import Foundation
import Testing
@testable import MCUpdate

/// A valid Ed25519 public key: 32 bytes, base64.
let sampleKey = Data(repeating: 7, count: 32).base64EncodedString()

/// An Info.plist dictionary that passes every check.
func validInfo(_ changes: [String: Any?] = [:]) -> [String: Any] {
    var info: [String: Any] = [
        "SUFeedURL": UpdateConfiguration.feedURL.absoluteString,
        "SUPublicEDKey": sampleKey,
        "SUEnableAutomaticChecks": true,
        "SUScheduledCheckInterval": 86400,
        "SUAutomaticallyUpdate": false,
        "SUAllowsAutomaticUpdates": false,
        "SUVerifyUpdateBeforeExtraction": true,
        "SURequireSignedFeed": true,
    ]
    for (key, value) in changes {
        info[key] = value
    }
    return info
}

struct UpdateConfigurationTests {
    @Test func aCompleteConfigurationIsAccepted() throws {
        let configuration = try UpdateConfiguration.validate(validInfo())
        #expect(configuration.feedURL == UpdateConfiguration.feedURL)
        #expect(configuration.publicKey == sampleKey)
    }

    @Test func theFeedIsTheProjectsLatestReleaseAppcast() {
        #expect(
            UpdateConfiguration.feedURL.absoluteString
                == "https://github.com/AnywaySolutionsSro/mission-control/releases/latest/download/appcast.xml"
        )
        #expect(UpdateConfiguration.checkInterval == 86400)
        #expect(UpdateConfiguration.publicKeyPlaceholder == "__SPARKLE_PUBLIC_ED_KEY__")
    }

    @Test(arguments: [
        ("SUPublicEDKey", nil, UpdateConfigurationError.missingPublicKey),
        ("SUPublicEDKey", "__SPARKLE_PUBLIC_ED_KEY__", .missingPublicKey),
        ("SUPublicEDKey", "", .missingPublicKey),
        ("SUPublicEDKey", "not base64!", .invalidPublicKey),
        ("SUPublicEDKey", Data(repeating: 1, count: 31).base64EncodedString(), .invalidPublicKey),
        ("SUPublicEDKey", 42, .invalidPublicKey),
        ("SUFeedURL", nil, .missingFeedURL),
        ("SUFeedURL", 42, .missingFeedURL),
        ("SUFeedURL", "", .missingFeedURL),
        ("SUFeedURL", "http://github.com/appcast.xml", .insecureFeedURL),
        ("SUFeedURL", "HTTP://github.com/appcast.xml", .insecureFeedURL),
        ("SUFeedURL", "file:///tmp/appcast.xml", .insecureFeedURL),
        ("SUFeedURL", "https:///appcast.xml", .insecureFeedURL),
        ("SUFeedURL", "https://attacker.example/appcast.xml", .unexpectedFeedURL),
        ("SUFeedURL", "https://github.com/AnywaySolutionsSro/mission-control/releases/download/appcast.xml", .unexpectedFeedURL),
        ("SUEnableAutomaticChecks", false, .unsafeSetting("SUEnableAutomaticChecks")),
        ("SUEnableAutomaticChecks", nil, .unsafeSetting("SUEnableAutomaticChecks")),
        ("SUAutomaticallyUpdate", true, .unsafeSetting("SUAutomaticallyUpdate")),
        ("SUAutomaticallyUpdate", nil, .unsafeSetting("SUAutomaticallyUpdate")),
        ("SUAllowsAutomaticUpdates", true, .unsafeSetting("SUAllowsAutomaticUpdates")),
        ("SUAllowsAutomaticUpdates", nil, .unsafeSetting("SUAllowsAutomaticUpdates")),
        ("SUVerifyUpdateBeforeExtraction", false, .unsafeSetting("SUVerifyUpdateBeforeExtraction")),
        ("SURequireSignedFeed", false, .unsafeSetting("SURequireSignedFeed")),
        ("SURequireSignedFeed", "YES", .unsafeSetting("SURequireSignedFeed")),
        ("SUScheduledCheckInterval", 3600, .unsafeSetting("SUScheduledCheckInterval")),
        ("SUScheduledCheckInterval", nil, .unsafeSetting("SUScheduledCheckInterval")),
        ("SUPublicDSAKey", "legacy", .unsafeSetting("SUPublicDSAKey")),
        ("SUPublicDSAKeyFile", "dsa_pub.pem", .unsafeSetting("SUPublicDSAKeyFile")),
        ("SUEnableJavaScript", true, .unsafeSetting("SUEnableJavaScript")),
    ] as [(String, (any Sendable)?, UpdateConfigurationError)])
    func anUnsafeOrIncompleteConfigurationIsRefused(key: String, value: (any Sendable)?, error: UpdateConfigurationError) {
        #expect(throws: error) {
            try UpdateConfiguration.validate(validInfo([key: value]))
        }
    }

    @Test func noInfoDictionaryMeansNoKey() {
        #expect(throws: UpdateConfigurationError.missingPublicKey) { try UpdateConfiguration.validate(nil) }
    }

    @Test func theIntervalMayBeAFloatingPointNumber() throws {
        _ = try UpdateConfiguration.validate(validInfo(["SUScheduledCheckInterval": 86400.0]))
    }

    @Test func everyErrorExplainsItself() {
        #expect(UpdateConfigurationError.missingPublicKey.message.contains("no Sparkle public key"))
        #expect(UpdateConfigurationError.invalidPublicKey.message.contains("not a valid EdDSA public key"))
        #expect(UpdateConfigurationError.missingFeedURL.message.contains("no update feed"))
        #expect(UpdateConfigurationError.insecureFeedURL.message.contains("HTTPS"))
        #expect(UpdateConfigurationError.unexpectedFeedURL.message.contains(UpdateConfiguration.feedURL.absoluteString))
        #expect(UpdateConfigurationError.unsafeSetting("SUAutomaticallyUpdate").message.contains("SUAutomaticallyUpdate"))
    }
}
