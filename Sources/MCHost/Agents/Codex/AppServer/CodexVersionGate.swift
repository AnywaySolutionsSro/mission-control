import Foundation

/// Octopod supports one Codex minor (spec §4.3): the protocol is experimental and changes
/// between minors. `codex --version` is checked by the inventory, and `initialize`'s
/// `userAgent` again for every process, since the binary can change under a running app.
enum CodexVersionGate {
    static let supported = "0.172"
    static let supportedMajor = 0
    static let supportedMinor = 172

    /// `codex-cli 0.172.3` passes; another minor, or no version at all, does not.
    static func check(versionOutput: String) -> Result<AgentVersion, AgentFailure> {
        guard let version = AgentVersion.parse(versionOutput) else {
            return .failure(.versionUnsupported(found: "unknown", supported: supported))
        }
        return isSupported(version) ? .success(version) : .failure(.versionUnsupported(found: version.description, supported: supported))
    }

    /// `octopod/0.172.0 (Mac OS 26.1.0; arm64) …`: the version right after the client name.
    static func check(userAgent: String) -> Bool {
        version(userAgent: userAgent).map(isSupported) ?? false
    }

    /// The version in the `userAgent`'s first token, for the failure's text.
    static func version(userAgent: String) -> AgentVersion? {
        guard userAgent.utf8.count <= AgentVersion.maxTextBytes,
              let slash = userAgent.firstIndex(of: "/")
        else { return nil }
        let token = userAgent[userAgent.index(after: slash)...].prefix { $0 != " " }
        return AgentVersion.parse(String(token))
    }

    private static func isSupported(_ version: AgentVersion) -> Bool {
        version.major == supportedMajor && version.minor == supportedMinor
    }
}

extension AgentVersion {
    init(_ major: Int, _ minor: Int, _ patch: Int) {
        self.init(major: major, minor: minor, patch: patch)
    }
}
