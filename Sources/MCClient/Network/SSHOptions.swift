import Foundation
import MCProtocol

/// The ssh options every connection to the Studio uses, so the control channel, live
/// terminals and port forwards authenticate, time out and keep alive alike.
///
/// With multiplexing there are two masters per key, each one authenticated TCP connection
/// that a new channel opens on in milliseconds instead of a handshake:
/// - the control channel's own (`Channel.control`), with compression. ssh compresses per
///   connection, not per channel, so only a connection of its own can compress the JSON
///   stream without also compressing terminals. It also keeps a busy terminal's bytes from
///   queueing in front of an approval on one TCP connection;
/// - the shared one (`Channel.shared`) for live terminals.
/// A port forward uses neither: it always opens its own connection (`PortForwardCommand`).
///
/// Build argv with `arguments(host:remoteCommand:tty:extra:)`; add forwarding flags (`-N`,
/// `-L …`) through `extra`. Never pass user text as an option.
public struct SSHOptions: Sendable, Equatable {
    /// What a connection carries, which decides its master and whether it is compressed.
    public enum Channel: Sendable, Equatable {
        /// Live terminals, and anything else that is not the control channel.
        case shared
        /// The control channel: JSON lines to and from the host.
        case control
    }

    public static let executable = URL(fileURLWithPath: "/usr/bin/ssh")
    /// Seconds between ssh's own keep-alives, and how many may go unanswered. A terminal
    /// or a forward gives up on a dead connection after about 30 s.
    public static let serverAliveInterval = 15
    public static let serverAliveCountMax = 2
    /// The control channel's: ssh gives up after about 9 s. The app's heartbeat
    /// (`Heartbeat`) is the first to notice; this bounds a write stuck in a dead ssh.
    public static let controlAliveInterval = 3
    public static let controlAliveCountMax = 3
    public static let connectTimeout = 10
    /// How long an idle master stays up after its last channel closes, in seconds.
    public static let controlPersist = 60

    /// Where the multiplexing sockets live, or nil to open a separate connection each time.
    public let controlDirectory: SSHControlDirectory?
    /// The app's own key and pinned host key (G5), or nil for the user's ssh setup.
    public let identity: SSHIdentity?
    public let channel: Channel

    public init(controlDirectory: SSHControlDirectory?, identity: SSHIdentity? = nil, channel: Channel = .shared) {
        self.controlDirectory = controlDirectory
        self.identity = identity
        self.channel = channel
    }

    /// The same options authenticating with `identity` (nil: the user's ssh setup).
    public func with(identity: SSHIdentity?) -> SSHOptions {
        SSHOptions(controlDirectory: controlDirectory, identity: identity, channel: channel)
    }

    /// The same options for the control channel: its own master, compressed.
    public var forControlChannel: SSHOptions {
        SSHOptions(controlDirectory: controlDirectory, identity: identity, channel: .control)
    }

    /// The `ControlPath` value. A connection made with the app's key never shares a master
    /// with one made with the user's own keys: riding the other's authenticated connection
    /// would skip the restrictions (`mc-relay`) or the pinning that key stands for. The
    /// control channel has a master of its own for each key.
    public var controlPath: String? {
        controlDirectory.map { $0.controlPath(appKey: identity != nil, controlChannel: channel == .control) }
    }

    /// Without multiplexing: what this client used before.
    public static let standalone = SSHOptions(controlDirectory: nil)

    /// `-o` options shared by every invocation: no prompts, fast failure, keep-alives,
    /// compression for the control channel, and the channel's master when multiplexing.
    public var common: [String] {
        let isControl = channel == .control
        var options = [
            "BatchMode=yes",
            "ServerAliveInterval=\(isControl ? Self.controlAliveInterval : Self.serverAliveInterval)",
            "ServerAliveCountMax=\(isControl ? Self.controlAliveCountMax : Self.serverAliveCountMax)",
            "ConnectTimeout=\(Self.connectTimeout)",
        ]
        if isControl {
            options.append("Compression=yes")
        }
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
