import Foundation
import MCProtocol

/// The app's own key and pinned host key (G5). With it, ssh offers that key and nothing
/// else, asks no agent, trusts only the pinned host key, and forwards nothing.
public struct SSHIdentity: Equatable, Sendable {
    public let keyPath: String
    public let knownHostsPath: String

    /// Nil unless both paths are absolute and free of `"`, backslashes and newlines, which
    /// ssh's option parser would read as syntax.
    public init?(keyPath: String, knownHostsPath: String) {
        guard Self.isPlain(keyPath), Self.isPlain(knownHostsPath) else { return nil }
        self.keyPath = keyPath
        self.knownHostsPath = knownHostsPath
    }

    static func isPlain(_ path: String) -> Bool {
        path.hasPrefix("/") && !path.unicodeScalars.contains { $0 == "\"" || $0 == "\\" || $0.properties.generalCategory == .control }
    }

    /// Options that go before `--`. Given on the command line they win over `~/.ssh/config`,
    /// which is still read for the user's host aliases.
    ///
    /// - `-i` with `IdentitiesOnly=yes` and `IdentityAgent=none`: only this key is offered,
    ///   and no agent (or a key forwarded into one) is asked.
    /// - `UserKnownHostsFile` (the app's file), `GlobalKnownHostsFile=/dev/null` and
    ///   `StrictHostKeyChecking=yes`: the Studio must present the pinned key; a new or
    ///   changed key ends the connection, it is never learned silently.
    /// - No password or keyboard-interactive fallback, no agent or X11 forwarding.
    public var options: [String] {
        [
            "-i", keyPath,
            "-o", "IdentitiesOnly=yes",
            "-o", "IdentityAgent=none",
            "-o", "UserKnownHostsFile=\"\(knownHostsPath)\"",
            "-o", "GlobalKnownHostsFile=/dev/null",
            "-o", "StrictHostKeyChecking=yes",
            "-o", "UpdateHostKeys=no",
            "-o", "PreferredAuthentications=publickey",
            "-o", "PasswordAuthentication=no",
            "-o", "KbdInteractiveAuthentication=no",
            "-o", "ForwardAgent=no",
            "-o", "ForwardX11=no",
        ]
    }
}

extension SSHCommand {
    /// `arguments(host:socketPath:)` with the app's identity options in front. The remote
    /// command is unchanged: behind the app's key the Studio runs `mc-relay` whatever it says.
    public static func arguments(host: HostAddress, socketPath: String, identity: SSHIdentity?) throws -> [String] {
        try arguments(host: host, socketPath: socketPath, options: SSHOptions.standalone.with(identity: identity))
    }
}
