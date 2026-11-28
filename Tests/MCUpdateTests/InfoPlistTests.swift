import Foundation
import Testing
@testable import MCUpdate

/// The shipped Resources/Info.plist, as build-app.sh copies it before substituting the key.
struct InfoPlistTests {
    static var plistURL: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/Info.plist")
    }

    static func info() throws -> [String: Any] {
        let data = try Data(contentsOf: plistURL)
        return try #require(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
    }

    @Test func theUnbuiltPlistHasOnlyTheKeyPlaceholder() throws {
        let info = try Self.info()
        #expect(info["SUPublicEDKey"] as? String == UpdateConfiguration.publicKeyPlaceholder)
        #expect(throws: UpdateConfigurationError.missingPublicKey) { try UpdateConfiguration.validate(info) }
    }

    @Test func withARealKeyTheShippedSettingsPassEveryCheck() throws {
        var info = try Self.info()
        info["SUPublicEDKey"] = sampleKey
        let configuration = try UpdateConfiguration.validate(info)
        #expect(configuration.feedURL == UpdateConfiguration.feedURL)
    }

    @Test func versionsDefaultToADevelopmentBuild() throws {
        let info = try Self.info()
        #expect(info["CFBundleShortVersionString"] as? String == "0.00.00")
        #expect(info["CFBundleVersion"] as? String == "0")
    }
}
