import Darwin
import Foundation
import MCProtocol
import Synchronization

/// The argv of one forwarded connection through the Studio's `mc-relay` (P2):
/// `ssh <app key options> -T … -- <host> forward <port>`.
public enum RelayForwardCommand {
    public static let executable = SSHCommand.executable

    /// The app's key and pinned host key (`SSHIdentity.options`), the control channel's
    /// connection options, no forwarding of any kind (the relay carries the bytes, not ssh)
    /// and never an ssh control master, so ending this ssh ends the connection. Behind the
    /// app's key, sshd runs `mc-relay` whatever the command says; `forward <port>` is
    /// what selects its forward mode.
    public static func arguments(host: HostAddress, identity: SSHIdentity, remotePort: Int) throws(PortForwardError) -> [String] {
        guard SessionPort.isValid(port: remotePort) else { throw .invalidPort(remotePort) }
        return identity.options + [
            "-T", "-o", "BatchMode=yes", "-o", "ServerAliveInterval=15", "-o", "ServerAliveCountMax=2",
            "-o", "ConnectTimeout=10", "-o", "ControlMaster=no", "-o", "ControlPath=none",
            "-o", "ClearAllForwardings=yes", "-o", "LogLevel=ERROR",
            "--", host.value, "forward", String(remotePort),
        ]
    }
}

/// Forwards of Studio ports through `mc-relay`, for the app's restricted key (P2).
///
/// Each forward is a listener on 127.0.0.1 (its port picked like `PortForwarder`'s: free on
/// both 127.0.0.1 and ::1). Each connection it accepts starts its own
/// `ssh … forward <port>` with the connection's socket as stdin and stdout, so ssh carries
/// the bytes both ways and the Studio's relay asks the host before it connects. At most
/// `maxForwards` forwards and `maxConnections` connections per forward; a forward ends
/// (its listener closed, its ssh processes terminated) when stopped, when its session or
/// port goes away (`retain`), or on quit (`stopAll`).
public final class RelayPortForwarder: Sendable {
    public static let maxForwards = PortForwarder.maxForwards
    /// Matches the host's `PortWatcher.maxForwards`; a connection beyond it is closed at once.
    public static let maxConnections = 32

    private struct Entry {
        let token: UUID
        let listener: LoopbackListener
        let identity: SSHIdentity
        /// Each connection's ssh; nil while it starts.
        var connections: [UUID: (any ForwardProcess)?] = [:]
    }

    private let host: HostAddress
    private let launcher: any ConnectionLaunching
    private let probe: any LocalPortProbing
    private let entries = Mutex<[ForwardKey: Entry]>([:])
    private let onChange: Mutex<@Sendable () -> Void> = Mutex({})
    /// Why the last connection's ssh ended, when it said.
    private let lastExit = Mutex<String?>(nil)

    public init(
        host: HostAddress,
        launcher: any ConnectionLaunching = FoundationForwardLauncher(),
        probe: any LocalPortProbing = LoopbackPortProbe()
    ) {
        self.host = host
        self.launcher = launcher
        self.probe = probe
    }

    public func setOnChange(_ handler: @escaping @Sendable () -> Void) {
        onChange.withLock { $0 = handler }
    }

    public var forwards: [ForwardKey: Int] {
        entries.withLock { $0.mapValues(\.listener.port) }
    }

    /// Open connections of one forward.
    public func connectionCount(_ key: ForwardKey) -> Int {
        entries.withLock { $0[key]?.connections.count ?? 0 }
    }

    /// The stderr summary of the last connection whose ssh ended with one.
    public var lastProblem: String? { lastExit.withLock { $0 } }

    /// Listens for `port` on 127.0.0.1 and returns the local port; an existing forward of
    /// it is reused. Each connection then reaches the Studio with `identity`.
    public func open(_ port: SessionPort, identity: SSHIdentity, exactLocalPort: Bool = false) throws(PortForwardError) -> Int {
        let key = ForwardKey(port)
        guard SessionPort.isValid(port: port.port) else { throw .invalidPort(port.port) }
        let probe = probe
        let opened = try entries.withLock { entries throws(PortForwardError) -> (UUID, LoopbackListener)? in
            if entries[key] != nil { return nil }
            guard entries.count < Self.maxForwards else { throw .tooManyForwards }
            let taken = Set(entries.values.map(\.listener.port))
            // The bind decides: a port the probe found free can be taken before it, if only
            // for a moment (a process being started holds a copy of every open socket).
            // Nil unless the port chosen is bound.
            var bound: LoopbackListener?
            _ = PortSelector.choose(preferred: port.port, taken: taken, exact: exactLocalPort) { candidate in
                bound = probe.isFree(candidate) ? LoopbackListener.bind(port: candidate) : nil
                return bound != nil
            }
            guard let listener = bound else { throw .noFreePort }
            let token = UUID()
            entries[key] = Entry(token: token, listener: listener, identity: identity)
            return (token, listener)
        }
        guard let (token, listener) = opened else { return forwards[key]! }
        listener.start { [weak self] connection in
            self?.accepted(connection, key: key, token: token)
        }
        changed()
        return listener.port
    }

    public func stop(_ key: ForwardKey) {
        stopAll { $0 == key }
    }

    public func retain(sessionId: String, ports: [SessionPort]) {
        let live = Set(ports.map(\.port))
        stopAll { $0.sessionId == sessionId && !live.contains($0.remotePort) }
    }

    public func retain(sessions sessionIds: Set<String>) {
        stopAll { !sessionIds.contains($0.sessionId) }
    }

    public func stopAll() {
        stopAll { _ in true }
    }

    private func stopAll(where shouldStop: (ForwardKey) -> Bool) {
        let removed = entries.withLock { entries in
            let doomed = entries.filter { shouldStop($0.key) }
            for key in doomed.keys { entries[key] = nil }
            return doomed
        }
        for entry in removed.values {
            entry.listener.stop()
            entry.connections.values.forEach { $0?.terminate() }
        }
        if !removed.isEmpty { changed() }
    }

    // MARK: - Connections

    /// One accepted connection (the listener closes it afterwards; ssh holds its own copy):
    /// its own ssh, unless the forward is gone or has `maxConnections` already.
    private func accepted(_ connection: Int32, key: ForwardKey, token: UUID) {
        let id = UUID()
        let identity = entries.withLock { entries -> SSHIdentity? in
            guard let entry = entries[key], entry.token == token, entry.connections.count < Self.maxConnections else { return nil }
            entries[key]?.connections[id] = .some(nil)
            return entry.identity
        }
        guard let identity else { return }
        let arguments = try? RelayForwardCommand.arguments(host: host, identity: identity, remotePort: key.remotePort)
        let process = arguments.flatMap { arguments in
            try? launcher.launch(
                executable: RelayForwardCommand.executable, arguments: arguments, stdio: connection,
                onExit: { [weak self] reason in self?.ended(id, key: key, token: token, reason: reason) })
        }
        let kept = entries.withLock { entries in
            guard entries[key]?.token == token, entries[key]?.connections[id] != nil, let process else {
                entries[key]?.connections[id] = nil
                return false
            }
            entries[key]?.connections[id] = process
            return true
        }
        // Stopped (or already ended) while ssh started: it must not outlive its forward.
        if !kept { process?.terminate() }
    }

    private func ended(_ id: UUID, key: ForwardKey, token: UUID, reason: String?) {
        if let reason { lastExit.withLock { $0 = reason } }
        entries.withLock { entries in
            if entries[key]?.token == token { entries[key]?.connections[id] = nil }
        }
    }

    deinit {
        stopAll()
    }

    private func changed() {
        onChange.withLock { $0 }()
    }
}
