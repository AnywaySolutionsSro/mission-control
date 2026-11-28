import Foundation

/// How the host keeps the Studio usable from afar, in `resilience.json` in the host folder
/// (0600, replaced atomically). A missing or unreadable file reads as the defaults.
public struct ResilienceConfig: Codable, Equatable, Sendable {
    static let maxBytes = 4_096

    /// Hold off idle sleep while any session works or waits on the user.
    public var keepAwake: Bool
    /// Resume interrupted sessions as soon as the host starts.
    public var autoResume: Bool
    /// A LaunchAgent starts the app at login and again after a crash (`RelaunchAgent`).
    public var relaunchAfterCrash: Bool

    public init(keepAwake: Bool = true, autoResume: Bool = false, relaunchAfterCrash: Bool = false) {
        self.keepAwake = keepAwake
        self.autoResume = autoResume
        self.relaunchAfterCrash = relaunchAfterCrash
    }

    private enum CodingKeys: String, CodingKey {
        case keepAwake, autoResume, relaunchAfterCrash
    }

    /// A key that is missing (an older file) keeps its default.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = ResilienceConfig()
        keepAwake = try container.decodeIfPresent(Bool.self, forKey: .keepAwake) ?? defaults.keepAwake
        autoResume = try container.decodeIfPresent(Bool.self, forKey: .autoResume) ?? defaults.autoResume
        relaunchAfterCrash = try container.decodeIfPresent(Bool.self, forKey: .relaunchAfterCrash)
            ?? defaults.relaunchAfterCrash
    }

    public static func load(from url: URL) -> ResilienceConfig {
        guard let data = try? HostPaths.existingFile(url.path)?.data, data.count <= maxBytes,
              let config = try? JSONDecoder().decode(ResilienceConfig.self, from: data)
        else { return ResilienceConfig() }
        return config
    }

    public func save(to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try HostPaths.replaceAtomically(try encoder.encode(self), at: url.path, mode: 0o600)
    }
}
