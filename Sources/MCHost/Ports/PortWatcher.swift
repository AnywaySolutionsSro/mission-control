import Foundation
import MCProtocol

/// Scans the ports of watched sessions while at least one client watches them, and tells
/// each watching client when a session's ports change.
///
/// Each session is rescanned every `interval`. A new watcher gets the last result at once,
/// or triggers one scan; scans of one session never overlap (a request while one runs is
/// coalesced into it). A session that ends is reported with no ports and stops being watched.
///
/// With `signIns`, each scan also looks for sign-in pages the session shows whose localhost
/// callback it listens on (R1-auth), told as `signInLinks` whenever they change.
public actor PortWatcher {
    public typealias Send = @Sendable (ServerMessage) async -> Void
    /// The sign-in links of a session (its id and tmux name) that listens on `ports`.
    public typealias SignInScan = @Sendable (_ sessionId: String, _ tmuxName: String, _ ports: [SessionPort]) async -> [SignInLink]

    /// What one scan found.
    struct Report: Equatable {
        var ports: [SessionPort]
        var links: [SignInLink] = []
    }

    public static let defaultInterval: Duration = .seconds(5)
    /// Sessions one client may watch at once; further watches are refused.
    public static let maxWatchesPerClient = 32
    static let tooManyWatches = "too many port watches"
    /// Forwards (`authorizeForward` leases) open at once across every connection (P2).
    public static let maxForwards = 32
    /// How old a scan may be and still authorize a forward.
    public static let authorizationMaxAge: Duration = .seconds(2)

    private let scanner: any PortScanning
    /// A session's tmux name, or nil once it is gone.
    private let resolve: @Sendable (String) async -> String?
    /// The ids of every session the host knows, for authorizing forwards.
    private let sessions: @Sendable () async -> [String]
    private let signIns: SignInScan?
    private let logins: @Sendable () async -> [LoginCallback]
    private let interval: Duration
    private let sleep: @Sendable (Duration) async throws -> Void
    private let log: @Sendable (String) -> Void

    private var clients: [UUID: Send] = [:]
    private var watchers: [String: Set<UUID>] = [:]
    /// What each client was last told, per session.
    private var told: [UUID: [String: Report]] = [:]
    private var latest: [String: Report] = [:]
    private var scanning: Set<String> = []
    private var loop: Task<Void, Never>?
    /// Forwards each connection holds; released when it ends (`drop`).
    private var leases: [UUID: Int] = [:]
    /// The last scan of every session, and the one running now (shared by every caller).
    private var fullScan: (at: ContinuousClock.Instant, ports: [SessionPort])?
    private var fullScanTask: Task<[SessionPort], Never>?

    public init(
        scanner: any PortScanning,
        resolve: @escaping @Sendable (String) async -> String?,
        sessions: @escaping @Sendable () async -> [String] = { [] },
        signIns: SignInScan? = nil,
        logins: @escaping @Sendable () async -> [LoginCallback] = { [] },
        interval: Duration = PortWatcher.defaultInterval,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        log: @escaping @Sendable (String) -> Void = { _ in }
    ) {
        self.scanner = scanner
        self.resolve = resolve
        self.sessions = sessions
        self.signIns = signIns
        self.logins = logins
        self.interval = interval
        self.sleep = sleep
        self.log = log
    }

    /// Starts telling `client` about `sessionId`'s ports through `send`.
    public func watch(_ sessionId: String, client: UUID, send: @escaping Send) async {
        let watched = watchers.values.filter { $0.contains(client) }.count
        guard watchers[sessionId]?.contains(client) == true || watched < Self.maxWatchesPerClient else {
            await send(ServerMessage.error(Self.tooManyWatches).answering(.watchPorts(sessionId: sessionId)))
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
        leases[client] = nil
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
            await publish(sessionId, Report(ports: []))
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
        let links = await signIns?(sessionId, name, ports) ?? []
        await publish(sessionId, Report(ports: ports, links: links))
    }

    private func publish(_ sessionId: String, _ report: Report) async {
        guard let clientIds = watchers[sessionId] else { return }
        latest[sessionId] = report
        for client in clientIds.sorted(by: { $0.uuidString < $1.uuidString }) {
            await tell(client, sessionId, report)
        }
    }

    /// Sends only what the client was not told already (no links being nothing to tell).
    private func tell(_ client: UUID, _ sessionId: String, _ report: Report) async {
        let before = told[client]?[sessionId]
        guard before != report, let send = clients[client] else { return }
        told[client, default: [:]][sessionId] = report
        if before?.ports != report.ports {
            await send(.ports(sessionId: sessionId, ports: report.ports))
        }
        if before?.links ?? [] != report.links {
            await send(.signInLinks(sessionId: sessionId, links: report.links))
        }
    }

    // MARK: - Forwards (P2)

    /// Where a live session listens on `port`, by a scan of every session at most
    /// `authorizationMaxAge` old, or else where an agent sign-in under way listens on exactly
    /// its own callback port (`loginListener`); nil for a privileged or invalid port, a port
    /// neither listens on, or when `maxForwards` are open. An answer takes a lease for `client`.
    public func authorize(port: Int, client: UUID) async -> ListenAddress? {
        guard SessionPort.isValid(port: port) else { return nil }
        guard leases.values.reduce(0, +) < Self.maxForwards else {
            log("host: refused a forward of port \(port): \(Self.maxForwards) forwards are open")
            return nil
        }
        var listening = await currentPorts().first { $0.port == port }
        if listening == nil { listening = await loginListener(port) }
        // Checked again: other forwards may have been authorized while this one waited.
        guard let listening, leases.values.reduce(0, +) < Self.maxForwards else {
            log("host: refused a forward of port \(port)")
            return nil
        }
        leases[client, default: 0] += 1
        return listening.address
    }

    /// The listener on `port` of a sign-in under way whose callback port it is: a fresh scan
    /// of that sign-in's own processes, so another program on the port never counts.
    private func loginListener(_ port: Int) async -> SessionPort? {
        for login in await logins() where login.port == port {
            let found = (try? await scanner.scan(sessionId: login.owner, tmuxName: login.owner)) ?? []
            if let match = found.first(where: { $0.port == port }) { return match }
        }
        return nil
    }

    private func currentPorts() async -> [SessionPort] {
        if let fullScan, ContinuousClock.now - fullScan.at <= Self.authorizationMaxAge { return fullScan.ports }
        if let fullScanTask { return await fullScanTask.value }
        let task = Task { await self.scanAll() }
        fullScanTask = task
        let ports = await task.value
        fullScan = (ContinuousClock.now, ports)
        fullScanTask = nil
        return ports
    }

    private func scanAll() async -> [SessionPort] {
        var found: [SessionPort] = []
        for sessionId in await sessions() {
            guard let name = await resolve(sessionId) else { continue }
            do {
                found += try await scanner.scan(sessionId: sessionId, tmuxName: name)
            } catch {
                log("host: scanning the ports of session \(sessionId) failed: \(error)")
            }
        }
        return found
    }

    // MARK: - Test hooks

    var openForwards: Int { leases.values.reduce(0, +) }

    var watchedSessions: Set<String> { Set(watchers.keys) }
    var isRunning: Bool { loop != nil }
}

/// An agent sign-in under way that waits on a loopback callback (Codex's ChatGPT sign-in):
/// `owner` names its processes to the scanner, and `port` is the callback port in the
/// sign-in page the host itself received. Only that port is ever authorized for it.
public struct LoginCallback: Sendable, Equatable {
    public let owner: String
    public let port: Int

    public init(owner: String, port: Int) {
        self.owner = owner
        self.port = port
    }
}
