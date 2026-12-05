import Foundation
import MCProtocol

public enum SSHCommandError: Error, Equatable, Sendable {
    /// The socket path is not absolute or fails `ShellQuote.isSafeRemoteArgument`.
    case unsafeSocketPath
}

/// The argv for reaching the host's control socket: `ssh … -- <host> "nc -U '<socket>'"`,
/// always with the control channel's options (`SSHOptions.Channel.control`: its own master
/// and compression).
public enum SSHCommand {
    public static let executable = SSHOptions.executable

    /// The socket path is the only text in the remote command string, so it must be
    /// absolute and safe in every common remote login shell. See `SSHOptions.arguments`.
    public static func arguments(
        host: HostAddress,
        socketPath: String,
        options: SSHOptions = .standalone
    ) throws -> [String] {
        guard socketPath.hasPrefix("/"), ShellQuote.isSafeRemoteArgument(socketPath) else {
            throw SSHCommandError.unsafeSocketPath
        }
        return options.forControlChannel.arguments(host: host, remoteCommand: "nc -U " + ShellQuote.quote(socketPath))
    }
}
