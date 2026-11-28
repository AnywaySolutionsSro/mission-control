import AppKit
import Foundation
import MCClient
import MCProtocol
import Observation

/// Opens a URL in the user's browser; `NSWorkspace` is the real one.
public protocol URLOpening: Sendable {
    @discardableResult
    func open(_ url: URL) -> Bool
}

extension NSWorkspace: URLOpening {}

/// The ports of the sessions on screen and this Mac's forwards of them.
///
/// Watching: a session is watched on the host while a view shows its ports or one of its
/// ports is forwarded; watches are sent again on every new connection (each starts with a
/// snapshot). A host that predates ports answers a watch with "invalid message"; ports are
/// then off until the role changes.
///
/// Opening: where the host runs on this Mac, `http://localhost:<port>` opens directly.
/// As a client, the port is first forwarded (`AutoPortForwarder`: through the Studio's
/// relay with the app's key, else `ssh -L`), then the forward's local port opens. Forwards stop on Stop, when the port or session goes away, and on quit.
@MainActor
@Observable
public final class PortsModel {
    public enum Status: Equatable, Sendable {
        case idle, opening
        case forwarded(localPort: Int)
    }

    static let oldHostMessage = "invalid message"

    /// The latest ports of each watched session, by session id.
    public private(set) var ports: [String: [SessionPort]] = [:]
    /// The local port of each working forward.
    public private(set) var forwards: [ForwardKey: Int] = [:]
    public private(set) var opening: Set<ForwardKey> = []
    /// Why the last Open failed, shown in the popover until the next Open.
    public private(set) var problem: String?
    public private(set) var hostSupportsPorts = true

    /// Where watch messages go (the app model's `onSend`).
    @ObservationIgnored var send: (ClientMessage) -> Void = { _ in }
    @ObservationIgnored private(set) var forwarder: (any PortForwarding)?
    @ObservationIgnored private let opener: any URLOpening
    @ObservationIgnored private var viewWatches: [String: Int] = [:]
    @ObservationIgnored private(set) var sentWatches: Set<String> = []

    public init(opener: any URLOpening = NSWorkspace.shared) {
        self.opener = opener
    }

    /// True on a client, where opening a port forwards it first.
    public var forwardsPorts: Bool { forwarder != nil }

    /// Starts over for a role: `forwarder` for a client, nil where the host runs here.
    /// Every forward of the previous role is stopped.
    public func use(_ forwarder: (any PortForwarding)?) {
        self.forwarder?.stopAll()
        self.forwarder = forwarder
        forwarder?.setOnChange { [weak self] in
            Task { @MainActor in self?.syncForwards() }
        }
        ports = [:]
        forwards = [:]
        opening = []
        problem = nil
        hostSupportsPorts = true
        sentWatches = []
    }

    /// A client forwards through ssh to its Studio, the way the app's identity (asked at
    /// each Open; none without the access setup) allows; where the host runs, nothing is
    /// forwarded.
    static func forwarder(role: AppRole, client: ClientConfig?, identity: AppIdentityProvider?) -> (any PortForwarding)? {
        guard role == .client, let client else { return nil }
        return AutoPortForwarder(host: client.host, identity: { try identity?.identity() })
    }

    /// Stops every forward at once (quitting).
    public func stopAll() {
        forwarder?.stopAll()
        syncForwards()
    }

    // MARK: Watching

    func watch(_ sessionIds: [String]) {
        for id in sessionIds { viewWatches[id, default: 0] += 1 }
        reconcileWatches()
    }

    func unwatch(_ sessionIds: [String]) {
        for id in sessionIds {
            let count = viewWatches[id, default: 0] - 1
            viewWatches[id] = count > 0 ? count : nil
        }
        reconcileWatches()
    }

    /// Sends the watches and unwatches that make the host's set match what is wanted.
    private func reconcileWatches() {
        guard hostSupportsPorts else { return }
        let wanted = Set(viewWatches.keys).union(forwards.keys.map(\.sessionId)).union(opening.map(\.sessionId))
        for id in wanted.subtracting(sentWatches).sorted() { send(.watchPorts(sessionId: id)) }
        for id in sentWatches.subtracting(wanted).sorted() {
            send(.unwatchPorts(sessionId: id))
            ports[id] = nil
        }
        sentWatches = wanted
    }

    // MARK: Reading

    /// The ports of `sessionIds`, by port then session.
    func ports(for sessionIds: [String]) -> [SessionPort] {
        sessionIds.flatMap { ports[$0, default: []] }.sorted { ($0.port, $0.sessionId) < ($1.port, $1.sessionId) }
    }

    func status(of port: SessionPort) -> Status {
        let key = ForwardKey(port)
        if let local = forwards[key] { return .forwarded(localPort: local) }
        return opening.contains(key) ? .opening : .idle
    }

    // MARK: Messages

    public func apply(_ message: ServerMessage) {
        switch message {
        case .ports(let sessionId, let list):
            guard sentWatches.contains(sessionId) else { return }
            let valid = list.filter { $0.sessionId == sessionId && SessionPort.isValid(port: $0.port) }
            ports[sessionId] = valid
            forwarder?.retain(sessionId: sessionId, ports: valid)
            syncForwards()
        case .event(_, .snapshot(let sessions, _, _, _)):
            let ids = Set(sessions.map(\.id))
            forwarder?.retain(sessions: ids)
            ports = ports.filter { ids.contains($0.key) }
            // A new connection: the host knows none of this client's watches.
            sentWatches = []
            syncForwards()
        case .event(_, .sessionRemoved(let id)):
            forwarder?.retain(sessionId: id, ports: [])
            ports[id] = nil
            syncForwards()
        case .error(Self.oldHostMessage) where !sentWatches.isEmpty:
            hostSupportsPorts = false
            sentWatches = []
            ports = [:]
        default:
            return
        }
    }

    // MARK: Actions

    /// Opens `port` in the browser, forwarding it first on a client.
    func open(_ port: SessionPort) async {
        problem = nil
        guard let forwarder else {
            openBrowser(port.port)
            return
        }
        let key = ForwardKey(port)
        opening.insert(key)
        reconcileWatches()
        do {
            let local = try await forwarder.open(port, exactLocalPort: false)
            openBrowser(local)
        } catch {
            problem = Self.describe(error)
        }
        opening.remove(key)
        syncForwards()
    }

    /// `open` from a button.
    func requestOpen(_ port: SessionPort) {
        Task { await open(port) }
    }

    func stop(_ port: SessionPort) {
        forwarder?.stop(ForwardKey(port))
        syncForwards()
    }

    func syncForwards() {
        let current = forwarder?.forwards ?? [:]
        if current != forwards { forwards = current }
        reconcileWatches()
    }

    private func openBrowser(_ port: Int) {
        if let url = Self.url(port: port) { opener.open(url) }
    }

    static func url(port: Int) -> URL? {
        URL(string: "http://localhost:\(port)")
    }

    static func describe(_ error: PortForwardError) -> String? {
        switch error {
        case .invalidPort(let port): "Port \(port) can’t be forwarded."
        case .tooManyForwards: "At most \(PortForwarder.maxForwards) ports can be forwarded at once — stop one first."
        case .noFreePort: "No free port on this Mac to forward to."
        case .busy: "That port is already opening."
        case .stopped: nil
        case .launchFailed(let reason): "Couldn’t start ssh: \(reason)"
        case .exited(let reason): reason.map { "The forward ended: \($0)" } ?? "The forward ended."
        case .notReady: "The forward didn’t start in time."
        case .identityUnavailable: "The app’s SSH key isn’t set up — finish Settings › Security first."
        }
    }
}
