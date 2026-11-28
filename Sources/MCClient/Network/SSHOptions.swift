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

    public init(controlDirectory: SSHControlDirectory?) {
        self.controlDirectory = controlDirectory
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
        if let controlDirectory {
            options += [
                "ControlMaster=auto",
                "ControlPath=" + controlDirectory.controlPath,
                "ControlPersist=\(Self.controlPersist)",
            ]
        }
        return options.flatMap { ["-o", $0] }
    }

    /// `ssh -T|-t <common> <extra> -- <host> [<remote command>]`. `--` ends the options and
    /// `HostAddress` cannot start with `-`, so the host is never read as an option.
    public func arguments(host: HostAddress, remoteCommand: String?, tty: Bool = false, extra: [String] = []) -> [String] {
        [tty ? "-t" : "-T"] + common + extra + ["--", host.value] + (remoteCommand.map { [$0] } ?? [])
    }

    public enum ControlCommand: String, Sendable {
        /// Exit status 0 while a master for the host is running.
        case check
        /// Tells the master to close every channel and exit (dropping a dead TCP connection).
        case exit
    }

    /// `ssh -O <command> -o ControlPath=… -- <host>`, or nil without multiplexing.
    public func control(_ command: ControlCommand, host: HostAddress) -> [String]? {
        guard let controlDirectory else { return nil }
        return ["-O", command.rawValue, "-o", "ControlPath=" + controlDirectory.controlPath, "--", host.value]
    }
}
