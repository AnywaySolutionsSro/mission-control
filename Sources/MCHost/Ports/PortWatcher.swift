import Foundation
import MCProtocol

/// Scans the ports of watched sessions while at least one client watches them, and tells
/// each watching client when a session's ports change.
///
/// Each session is rescanned every `interval`. A new watcher gets the last result at once,
/// or triggers one scan; scans of one session never overlap (a request while one runs is
/// coalesced into it). A session that ends is reported with no ports and stops being watched.
public actor PortWatcher {
    public typealias Send = @Sendable (ServerMessage) async -> Void

    public static let defaultInterval: Duration = .seconds(5)
    /// Sessions one client may watch at once; further watches are refused.
    public static let maxWatchesPerClient = 32
    static let tooManyWatches = "too many port watches"

    private let scanner: any PortScanning
    /// A session's tmux name, or nil once it is gone.
    private let resolve: @Sendable (String) async -> String?
    private let interval: Duration
    private let sleep: @Sendable (Duration) async throws -> Void
    private let log: @Sendable (String) -> Void

    private var clients: [UUID: Send] = [:]
    private var watchers: [String: Set<UUID>] = [:]
    /// What each client was last told, per session.
    private var told: [UUID: [String: [SessionPort]]] = [:]
    private var latest: [String: [SessionPort]] = [:]
    private var scanning: Set<String> = []
    private var loop: Task<Void, Never>?

    public init(
        scanner: any PortScanning,
        resolve: @escaping @Sendable (String) async -> String?,
        interval: Duration = PortWatcher.defaultInterval,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        log: @escaping @Sendable (String) -> Void = { _ in }
    ) {
        self.scanner = scanner
        self.resolve = resolve
        self.interval = interval
        self.sleep = sleep
        self.log = log
    }

    /// Starts telling `client` about `sessionId`'s ports through `send`.
    public func watch(_ sessionId: String, client: UUID, send: @escaping Send) async {
        let watched = watchers.values.filter { $0.contains(client) }.count
        guard watchers[sessionId]?.contains(client) == true || watched < Self.maxWatchesPerClient else {
            await send(.error(Self.tooManyWatches))
            return
        }
        clients[client] = send
        watchers[sessionId, default: []].insert(client)
        if let cached = latest[sessionId] {
            await tell(client, sessionId, cached)
        } else {
            Task { await self.refresh(sessionId) }
        }
        if loop == nil {
            loop = Task { await self.run() }
        }
    }

    public func unwatch(_ sessionId: String, client: UUID) {
        watchers[sessionId]?.remove(client)
        told[client]?[sessionId] = nil
        forgetIfUnwatched(sessionId)
    }

    /// Forgets a client whose connection ended.
    public func drop(client: UUID) {
        for sessionId in watchers.keys {
            unwatch(sessionId, client: client)
        }
        clients[client] = nil
        told[client] = nil
    }

    private func forgetIfUnwatched(_ sessionId: String) {
        guard watchers[sessionId]?.isEmpty ?? true else { return }
        watchers[sessionId] = nil
        latest[sessionId] = nil
    }

    private func run() async {
        while !watchers.isEmpty {
            for sessionId in watchers.keys.sorted() {
                await refresh(sessionId)
            }
            do {
                try await sleep(interval)
            } catch {
                break
            }
        }
        loop = nil
    }

    /// Scans one session (unless a scan of it is already running) and tells its watchers.
    func refresh(_ sessionId: String) async {
        guard watchers[sessionId] != nil, scanning.insert(sessionId).inserted else { return }
        defer { scanning.remove(sessionId) }
        guard let name = await resolve(sessionId) else {
            // The session ended: say so once, then stop watching it.
            await publish(sessionId, [])
            watchers[sessionId] = nil
            latest[sessionId] = nil
            for client in told.keys {
                told[client]?[sessionId] = nil
            }
            return
        }
        let ports: [SessionPort]
        do {
            ports = try await scanner.scan(sessionId: sessionId, tmuxName: name)
        } catch {
            log("host: scanning the ports of session \(sessionId) failed: \(error)")
            ports = []
        }
        await publish(sessionId, ports)
    }

    private func publish(_ sessionId: String, _ ports: [SessionPort]) async {
        guard let clientIds = watchers[sessionId] else { return }
        latest[sessionId] = ports
        for client in clientIds.sorted(by: { $0.uuidString < $1.uuidString }) {
            await tell(client, sessionId, ports)
        }
    }

    /// Sends only what the client was not told already.
    private func tell(_ client: UUID, _ sessionId: String, _ ports: [SessionPort]) async {
        guard told[client]?[sessionId] != ports, let send = clients[client] else { return }
        told[client, default: [:]][sessionId] = ports
        await send(.ports(sessionId: sessionId, ports: ports))
    }

    // MARK: - Test hooks

    var watchedSessions: Set<String> { Set(watchers.keys) }
    var isRunning: Bool { loop != nil }
}
