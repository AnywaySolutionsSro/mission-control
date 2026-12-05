import Foundation
import MCProtocol
import Synchronization

/// The laptop's forwards of Studio ports, whichever way they travel.
public protocol PortForwarding: AnyObject, Sendable {
    /// Called (on any thread) whenever `forwards` changes.
    func setOnChange(_ handler: @escaping @Sendable () -> Void)
    /// The local port of each forward that accepts connections.
    var forwards: [ForwardKey: Int] { get }
    /// Forwards `port` and returns its local port; an existing forward of it is reused.
    /// `exactLocalPort` listens on the Studio's port number or fails (`noFreePort`).
    func open(_ port: SessionPort, exactLocalPort: Bool) async throws(PortForwardError) -> Int
    func stop(_ key: ForwardKey)
    /// Keeps only the forwards of `sessionId` whose Studio port is still in `ports`.
    func retain(sessionId: String, ports: [SessionPort])
    /// Keeps only the forwards of sessions in `sessionIds`.
    func retain(sessions sessionIds: Set<String>)
    func stopAll()
}

extension PortForwarder: PortForwarding {}

/// Picks the way each forward travels when it is opened:
///
/// - The app's own key in use (G5 "Use only the app's key"): its `authorized_keys` line
///   allows no ssh forwarding, so each connection goes through `mc-relay`'s forward mode
///   (`RelayPortForwarder`), which the host checks port by port.
/// - Otherwise the user's own ssh setup: `ssh -N -L 127.0.0.1:…` (`PortForwarder`).
/// - The app's key required but not set up: nothing is forwarded.
///
/// A port opened one way stops its forward the other way first, so a key is never forwarded twice.
public final class AutoPortForwarder: PortForwarding {
    private let direct: any PortForwarding
    private let relay: RelayPortForwarder
    private let identity: @Sendable () throws -> SSHIdentity?

    public init(direct: any PortForwarding, relay: RelayPortForwarder, identity: @escaping @Sendable () throws -> SSHIdentity?) {
        self.direct = direct
        self.relay = relay
        self.identity = identity
    }

    /// The live wiring for one Studio.
    public convenience init(host: HostAddress, identity: @escaping @Sendable () throws -> SSHIdentity?) {
        self.init(direct: PortForwarder(host: host), relay: RelayPortForwarder(host: host), identity: identity)
    }

    public func setOnChange(_ handler: @escaping @Sendable () -> Void) {
        direct.setOnChange(handler)
        relay.setOnChange(handler)
    }

    public var forwards: [ForwardKey: Int] {
        direct.forwards.merging(relay.forwards) { _, relayed in relayed }
    }

    public func open(_ port: SessionPort, exactLocalPort: Bool = false) async throws(PortForwardError) -> Int {
        let appKey: SSHIdentity?
        do {
            appKey = try identity()
        } catch {
            throw .identityUnavailable
        }
        guard let appKey else {
            relay.stop(ForwardKey(port))
            return try await direct.open(port, exactLocalPort: exactLocalPort)
        }
        direct.stop(ForwardKey(port))
        return try relay.open(port, identity: appKey, exactLocalPort: exactLocalPort)
    }

    public func stop(_ key: ForwardKey) {
        direct.stop(key)
        relay.stop(key)
    }

    public func retain(sessionId: String, ports: [SessionPort]) {
        direct.retain(sessionId: sessionId, ports: ports)
        relay.retain(sessionId: sessionId, ports: ports)
    }

    public func retain(sessions sessionIds: Set<String>) {
        direct.retain(sessions: sessionIds)
        relay.retain(sessions: sessionIds)
    }

    public func stopAll() {
        direct.stopAll()
        relay.stopAll()
    }
}
