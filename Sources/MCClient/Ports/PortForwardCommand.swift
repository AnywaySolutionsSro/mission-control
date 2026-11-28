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

    /// The local end is always bound to 127.0.0.1, never to every address, and the Studio
    /// end is always its loopback. No command runs on the Studio (`-N`), a forward that cannot
    /// bind ends ssh (`ExitOnForwardFailure`), nothing else is forwarded, and an ssh control
    /// master is never used (stopping this process must end the forward). The connection
    /// options are the control channel's.
    public static func arguments(
        host: HostAddress, localPort: Int, remotePort: Int, remoteAddress: ListenAddress
    ) throws(PortForwardError) -> [String] {
        for port in [localPort, remotePort] where !SessionPort.isValid(port: port) {
            throw .invalidPort(port)
        }
        let spec = "127.0.0.1:\(localPort):\(remoteAddress.forwardTarget):\(remotePort)"
        return [
            "-N", "-T", "-o", "BatchMode=yes", "-o", "ExitOnForwardFailure=yes",
            "-o", "ServerAliveInterval=15", "-o", "ServerAliveCountMax=2", "-o", "ConnectTimeout=10",
            "-o", "GatewayPorts=no", "-o", "ControlMaster=no", "-o", "ControlPath=none",
            "-o", "ForwardAgent=no", "-o", "ForwardX11=no",
            "-L", spec,
            "--", host.value,
        ]
    }
}
