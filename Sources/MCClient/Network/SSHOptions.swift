import Foundation
import MCProtocol

/// The ssh options every connection to the Studio uses, so the control channel, live
/// terminals, port forwards and downloads behave alike and, with multiplexing, share one
/// authenticated TCP connection (a new channel then opens in milliseconds, not a handshake).
///
/// Build argv with `arguments(host:remoteCommand:tty:extra:)`; add forwarding flags (`-N`,
/// `-L …`) through `extra`. Never pass user text as an option.
public struct SSHOptions: Sendable, Equatable {
    public static let executable = URL(fileURLWithPath: "/usr/bin/ssh")
    /// Seconds between ssh's own keep-alives, and how many may go unanswered.
    public static let serverAliveInterval = 15
    public static let serverAliveCountMax = 2
    public static let connectTimeout = 10
    /// How long an idle master stays up after its last channel closes, in seconds.
    public static let controlPersist = 60

    /// Where the multiplexing sockets live, or nil to open a separate connection each time.
    public let controlDirectory: SSHControlDirectory?
    /// The app's own key and pinned host key (G5), or nil for the user's ssh setup.
    public let identity: SSHIdentity?

    public init(controlDirectory: SSHControlDirectory?, identity: SSHIdentity? = nil) {
        self.controlDirectory = controlDirectory
        self.identity = identity
    }

    /// The same options authenticating with `identity` (nil: the user's ssh setup).
    public func with(identity: SSHIdentity?) -> SSHOptions {
        SSHOptions(controlDirectory: controlDirectory, identity: identity)
    }

    /// The `ControlPath` value. A connection made with the app's key never shares a master
    /// with one made with the user's own keys: riding the other's authenticated connection
    /// would skip the restrictions (`mc-relay`) or the pinning that key stands for.
    public var controlPath: String? {
        controlDirectory.map { identity == nil ? $0.controlPath : $0.appKeyControlPath }
    }

    /// Without multiplexing: what this client used before.
    public static let standalone = SSHOptions(controlDirectory: nil)

    /// `-o` options shared by every invocation: no prompts, fast failure, keep-alives, and
    /// the shared master when multiplexing.
    public var common: [String] {
        var options = [
            "BatchMode=yes",
            "ServerAliveInterval=\(Self.serverAliveInterval)",
            "ServerAliveCountMax=\(Self.serverAliveCountMax)",
            "ConnectTimeout=\(Self.connectTimeout)",
        ]
        if let controlPath {
            options += [
                "ControlMaster=auto",
                "ControlPath=" + controlPath,
                "ControlPersist=\(Self.controlPersist)",
            ]
        }
        return options.flatMap { ["-o", $0] }
    }

    /// `ssh [<identity>] -T|-t <common> <extra> -- <host> [<remote command>]`. `--` ends the
    /// options and `HostAddress` cannot start with `-`, so the host is never read as an
    /// option. The identity's options come first: ssh keeps the first value of each option.
    public func arguments(host: HostAddress, remoteCommand: String?, tty: Bool = false, extra: [String] = []) -> [String] {
        (identity?.options ?? []) + [tty ? "-t" : "-T"] + common + extra + ["--", host.value]
            + (remoteCommand.map { [$0] } ?? [])
    }

    public enum ControlCommand: String, Sendable {
        /// Exit status 0 while a master for the host is running.
        case check
        /// Tells the master to close every channel and exit (dropping a dead TCP connection).
        case exit
    }

    /// `ssh -O <command> [<identity>] -o ControlPath=… -- <host>`, or nil without
    /// multiplexing. The identity's options ride along here too: no ssh this client starts
    /// for the app's key ever runs with the user's own keys or an unpinned host key.
    public func control(_ command: ControlCommand, host: HostAddress) -> [String]? {
        guard let controlPath else { return nil }
        return ["-O", command.rawValue] + (identity?.options ?? []) + ["-o", "ControlPath=" + controlPath, "--", host.value]
    }
}
