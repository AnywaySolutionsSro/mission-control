import Foundation
import MCProtocol

public enum SSHCommandError: Error, Equatable, Sendable {
    /// The socket path is not absolute or fails `ShellQuote.isSafeRemoteArgument`.
    case unsafeSocketPath
}

/// The argv for reaching the host's control socket: `ssh … -- <host> "nc -U '<socket>'"`.
public enum SSHCommand {
    public static let executable = URL(fileURLWithPath: "/usr/bin/ssh")

    /// `--` ends ssh's options, and `HostAddress` cannot start with `-`, so the host can
    /// never be read as an option. The socket path is the only text in the remote command
    /// string, so it must be absolute and safe in every common remote login shell.
    public static func arguments(host: HostAddress, socketPath: String) throws -> [String] {
        guard socketPath.hasPrefix("/"), ShellQuote.isSafeRemoteArgument(socketPath) else {
            throw SSHCommandError.unsafeSocketPath
        }
        return [
            "-T", "-o", "BatchMode=yes", "-o", "ServerAliveInterval=15", "-o", "ServerAliveCountMax=2",
            "-o", "ConnectTimeout=10",
            "--", host.value, "nc -U " + ShellQuote.quote(socketPath),
        ]
    }
}
