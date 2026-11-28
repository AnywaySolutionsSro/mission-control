import Foundation
import MCProtocol

/// What this Mac does: `both` on the Studio (host plus the full local window), `client` on
/// the laptop (the window, over ssh), `host` headless (`--host-only`).
public enum AppRole: String, Codable, CaseIterable, Sendable {
    case host, client, both

    /// Whether this Mac runs the host engine and its sockets.
    public var runsHost: Bool { self != .client }
}

/// Where the laptop finds the Studio: an ssh destination and the host's control socket path.
/// The laptop cannot compute the Studio's home directory, so the path is stored.
public struct ClientConfig: Codable, Equatable, Sendable {
    public let host: HostAddress
    public let socketPath: String

    /// Nil unless `host` is a valid `HostAddress` and `socketPath` is safe (see `isValidSocketPath`).
    /// Surrounding whitespace is ignored.
    public init?(host: String, socketPath: String) {
        let path = socketPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let address = HostAddress(host.trimmingCharacters(in: .whitespacesAndNewlines)),
              Self.isValidSocketPath(path)
        else { return nil }
        self.host = address
        self.socketPath = path
    }

    /// Absolute, and safe inside the single-quoted remote `nc -U` command in any common shell.
    public static func isValidSocketPath(_ path: String) -> Bool {
        path.hasPrefix("/") && ShellQuote.isSafeRemoteArgument(path)
    }

    /// The host's standard control socket for the remote user in `user@host`, or nil when
    /// no (valid) user is given.
    public static func defaultSocketPath(forHost raw: String) -> String? {
        guard let address = HostAddress(raw.trimmingCharacters(in: .whitespacesAndNewlines)),
              let at = address.value.firstIndex(of: "@")
        else { return nil }
        let user = address.value[..<at]
        return "/Users/\(user)/Library/Application Support/MissionControl/control.sock"
    }

    private enum CodingKeys: String, CodingKey {
        case host, socketPath
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let host = try container.decode(HostAddress.self, forKey: .host)
        let path = try container.decode(String.self, forKey: .socketPath)
        guard let config = ClientConfig(host: host.value, socketPath: path) else {
            throw DecodingError.dataCorruptedError(forKey: .socketPath, in: container, debugDescription: "Unsafe socket path")
        }
        self = config
    }
}

/// The role and client settings, persisted in `UserDefaults`. No secrets live here.
/// Anything stored is validated again on load; invalid values read as unset.
public struct RoleStore: @unchecked Sendable {
    static let roleKey = "MissionControl.role"
    static let clientKey = "MissionControl.clientConfig"

    // UserDefaults is documented thread-safe.
    private let defaults: UserDefaults

    public init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    public var role: AppRole? {
        defaults.string(forKey: Self.roleKey).flatMap(AppRole.init(rawValue:))
    }

    public var clientConfig: ClientConfig? {
        defaults.data(forKey: Self.clientKey).flatMap { try? JSONDecoder().decode(ClientConfig.self, from: $0) }
    }

    public func save(role: AppRole, clientConfig: ClientConfig?) {
        defaults.set(role.rawValue, forKey: Self.roleKey)
        if let data = clientConfig.flatMap({ try? JSONEncoder().encode($0) }) {
            defaults.set(data, forKey: Self.clientKey)
        } else {
            defaults.removeObject(forKey: Self.clientKey)
        }
    }

    /// The app preferences, kept in the same defaults.
    public var preferences: AppPreferences {
        AppPreferences(defaults: defaults)
    }

    /// Forgets the role, so the next launch shows the role picker again.
    public func reset() {
        defaults.removeObject(forKey: Self.roleKey)
    }
}
