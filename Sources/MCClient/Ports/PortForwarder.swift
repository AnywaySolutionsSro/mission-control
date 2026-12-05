import Foundation
import MCProtocol
import Synchronization

/// Which Studio port a forward carries, for which session.
public struct ForwardKey: Hashable, Sendable {
    public let sessionId: String
    public let remotePort: Int

    public init(sessionId: String, remotePort: Int) {
        self.sessionId = sessionId
        self.remotePort = remotePort
    }

    public init(_ port: SessionPort) {
        self.init(sessionId: port.sessionId, remotePort: port.port)
    }
}

/// The laptop's forwards of Studio ports, each its own `ssh -N -L 127.0.0.1:…` process
/// (see `PortForwardCommand`). At most `maxForwards` at once; each ends when stopped, when
/// its session or port goes away (`retain`), when ssh exits, or on quit (`stopAll`).
public final class PortForwarder: Sendable {
    public static let maxForwards = 8
    public static let readyTimeout: Duration = .seconds(15)
    static let readyPoll: Duration = .milliseconds(100)

    private struct Entry {
        let token: UUID
        let localPort: Int
        var process: (any ForwardProcess)?
        var ready = false
        var exitReason: String??
    }

    private let host: HostAddress
    private let launcher: any ForwardLaunching
    private let probe: any LocalPortProbing
    private let readyTimeout: Duration
    private let sleep: @Sendable (Duration) async throws -> Void
    private let entries = Mutex<[ForwardKey: Entry]>([:])
    private let onChange: Mutex<@Sendable () -> Void> = Mutex({})

    public init(
        host: HostAddress,
        launcher: any ForwardLaunching = FoundationForwardLauncher(),
        probe: any LocalPortProbing = LoopbackPortProbe(),
        readyTimeout: Duration = PortForwarder.readyTimeout,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.host = host
        self.launcher = launcher
        self.probe = probe
        self.readyTimeout = readyTimeout
        self.sleep = sleep
    }

    /// Called (on any thread) whenever `forwards` changes.
    public func setOnChange(_ handler: @escaping @Sendable () -> Void) {
        onChange.withLock { $0 = handler }
    }

    /// The local port of each forward that accepts connections.
    public var forwards: [ForwardKey: Int] {
        entries.withLock { $0.filter(\.value.ready).mapValues(\.localPort) }
    }

    /// Forwards `port` and returns the local port once it accepts connections; an existing
    /// forward of it is reused. Only one forward per Studio port and session.
    public func open(_ port: SessionPort, exactLocalPort: Bool = false) async throws(PortForwardError) -> Int {
        let key = ForwardKey(port)
        let (token, localPort): (UUID, Int)
        switch try reserve(key, preferred: port.port, exact: exactLocalPort) {
        case .existing(let local): return local
        case .reserved(let newToken, let local): (token, localPort) = (newToken, local)
        }
        let arguments = try PortForwardCommand.arguments(
            host: host, localPort: localPort, remotePort: port.port, remoteAddress: port.address)
        do {
            let process = try launcher.launch(executable: PortForwardCommand.executable, arguments: arguments) { reason in
                self.exited(key, token: token, reason: reason)
            }
            guard attach(process, to: key, token: token) else {
                process.terminate()
                throw PortForwardError.stopped
            }
        } catch {
            remove(key, token: token)
            throw error as? PortForwardError ?? .launchFailed(TextSanitizer.plain("\(error)", maxLength: 160))
        }
        return try await waitUntilReady(key, token: token, localPort: localPort)
    }

    /// Stops one forward. Does nothing when there is none.
    public func stop(_ key: ForwardKey) {
        let removed = entries.withLock { $0.removeValue(forKey: key) }
        removed?.process?.terminate()
        if removed != nil { changed() }
    }

    /// Keeps only the forwards of `sessionId` whose Studio port is still in `ports`.
    public func retain(sessionId: String, ports: [SessionPort]) {
        let live = Set(ports.map(\.port))
        stopAll { $0.sessionId == sessionId && !live.contains($0.remotePort) }
    }

    /// Keeps only the forwards of sessions in `sessionIds`.
    public func retain(sessions sessionIds: Set<String>) {
        stopAll { !sessionIds.contains($0.sessionId) }
    }

    /// Stops every forward at once (SIGTERM to each ssh), for quitting or a role change.
    public func stopAll() {
        stopAll { _ in true }
    }

    private func stopAll(where shouldStop: (ForwardKey) -> Bool) {
        let removed = entries.withLock { entries in
            let doomed = entries.filter { shouldStop($0.key) }
            for key in doomed.keys { entries[key] = nil }
            return doomed
        }
        for entry in removed.values { entry.process?.terminate() }
        if !removed.isEmpty { changed() }
    }

    // MARK: - Steps

    private enum Reservation {
        case existing(Int)
        case reserved(UUID, Int)
    }

    private func reserve(_ key: ForwardKey, preferred: Int, exact: Bool) throws(PortForwardError) -> Reservation {
        guard SessionPort.isValid(port: preferred) else { throw .invalidPort(preferred) }
        let probe = probe
        return try entries.withLock { entries throws(PortForwardError) -> Reservation in
            if let existing = entries[key] {
                guard existing.ready else { throw .busy }
                return .existing(existing.localPort)
            }
            guard entries.count < Self.maxForwards else { throw .tooManyForwards }
            let taken = Set(entries.values.map(\.localPort))
            guard let local = PortSelector.choose(preferred: preferred, taken: taken, exact: exact, isFree: probe.isFree) else {
                throw .noFreePort
            }
            let token = UUID()
            entries[key] = Entry(token: token, localPort: local)
            return .reserved(token, local)
        }
    }

    private func attach(_ process: any ForwardProcess, to key: ForwardKey, token: UUID) -> Bool {
        entries.withLock { entries in
            guard entries[key]?.token == token else { return false }
            entries[key]?.process = process
            return true
        }
    }

    private func waitUntilReady(_ key: ForwardKey, token: UUID, localPort: Int) async throws(PortForwardError) -> Int {
        let deadline = ContinuousClock.now + readyTimeout
        while true {
            switch state(of: key, token: token) {
            case .gone: throw .stopped
            case .ready: return localPort
            case .exited(let reason):
                remove(key, token: token)
                throw .exited(reason)
            case .starting: break
            }
            if probe.accepts(localPort) {
                markReady(key, token: token)
                continue
            }
            guard ContinuousClock.now < deadline else { break }
            do {
                try await sleep(Self.readyPoll)
            } catch {
                break
            }
        }
        stop(key)
        throw .notReady
    }

    private enum Phase {
        case gone, starting, ready, exited(String?)
    }

    private func state(of key: ForwardKey, token: UUID) -> Phase {
        entries.withLock { entries in
            guard let entry = entries[key], entry.token == token else { return .gone }
            if let reason = entry.exitReason { return .exited(reason) }
            return entry.ready ? .ready : .starting
        }
    }

    private func markReady(_ key: ForwardKey, token: UUID) {
        let marked = entries.withLock { entries in
            guard entries[key]?.token == token, entries[key]?.exitReason == nil else { return false }
            entries[key]?.ready = true
            return true
        }
        if marked { changed() }
    }

    /// ssh ended: a working forward is gone; a starting one is failed by `waitUntilReady`.
    private func exited(_ key: ForwardKey, token: UUID, reason: String?) {
        let wasReady = entries.withLock { entries -> Bool in
            guard let entry = entries[key], entry.token == token else { return false }
            guard entry.ready else {
                entries[key]?.exitReason = .some(reason)
                return false
            }
            entries[key] = nil
            return true
        }
        if wasReady { changed() }
    }

    private func remove(_ key: ForwardKey, token: UUID) {
        entries.withLock { entries in
            if entries[key]?.token == token { entries[key] = nil }
        }
    }

    private func changed() {
        onChange.withLock { $0 }()
    }
}
