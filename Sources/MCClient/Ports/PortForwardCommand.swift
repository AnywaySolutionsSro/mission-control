import Foundation
import MCProtocol

public enum PortForwardError: Error, Equatable, Sendable {
    /// A port outside `SessionPort.range`.
    case invalidPort(Int)
    /// `PortForwarder.maxForwards` are open already.
    case tooManyForwards
    /// No local port in `SessionPort.range` can be bound.
    case noFreePort
    /// This port is being opened already.
    case busy
    /// The forward was stopped while it started.
    case stopped
    /// ssh could not be started.
    case launchFailed(String)
    /// ssh ended before the forward worked, with the tail of its stderr if any.
    case exited(String?)
    /// The forward did not accept connections within `PortForwarder.readyTimeout`.
    case notReady
    /// The app's own key is required ("Use only the app's key") but is not set up.
    case identityUnavailable
}

/// The argv of a separate ssh that only forwards one Studio port to this Mac:
/// `ssh -N -T … -L 127.0.0.1:<local>:127.0.0.1:<remote> -- <host>`.
public enum PortForwardCommand {
    public static let executable = SSHCommand.executable

    /// What keeps this ssh off the shared master, whatever `~/.ssh/config` says.
    static let ownConnection = ["-o", "ControlMaster=no", "-o", "ControlPath=none"]
    /// What makes this ssh a forward and nothing more, right before its `-L`.
    static let forwardOnly = [
        "-o", "ExitOnForwardFailure=yes", "-o", "GatewayPorts=no", "-o", "ForwardAgent=no", "-o", "ForwardX11=no",
    ]

    /// The local end is always bound to 127.0.0.1, never to every address, and the Studio
    /// end is always its loopback. No command runs on the Studio (`-N`), a forward that cannot
    /// bind ends ssh (`ExitOnForwardFailure`) and nothing else is forwarded.
    ///
    /// The connection options are the control channel's (`SSHOptions`, with the app's
    /// identity options first when `options` carries one), but never its shared master: a
    /// forward asked through a master belongs to the master, so it would outlive this
    /// process (Stop would leave the local port bound) and die unseen whenever the master is
    /// reset after a dead link. Its own connection ends exactly when this process does.
    public static func arguments(
        host: HostAddress, localPort: Int, remotePort: Int, remoteAddress: ListenAddress,
        options: SSHOptions = .standalone
    ) throws(PortForwardError) -> [String] {
        for port in [localPort, remotePort] where !SessionPort.isValid(port: port) {
            throw .invalidPort(port)
        }
        let spec = "127.0.0.1:\(localPort):\(remoteAddress.forwardTarget):\(remotePort)"
        // First value wins in ssh, so `ownConnection` goes in front of the common options.
        let connection = SSHOptions(controlDirectory: nil, identity: options.identity)
        return ["-N"] + ownConnection
            + connection.arguments(host: host, remoteCommand: nil, extra: forwardOnly + ["-L", spec])
    }
}
