import AppKit
import Foundation
import MCClient
import MCProtocol
import Observation

/// R1-auth: sign-in pages the sessions show (MCP OAuth, `/login`, Codex) whose callback is
/// `localhost:<port>` on the Studio, and this Mac's sign-ins through them.
///
/// Nothing happens without the user's click. On a client, Sign in first forwards this Mac's
/// `localhost:<port>` to the Studio's (that exact port, over the existing connection: the
/// relay with the app's key, else `ssh -L`), then opens the page in this Mac's browser, so
/// the page's redirect reaches the session. On the Studio the page just opens.
///
/// The session stops listening on the callback port once the page has called back: the
/// sign-in is then done, and the forward closes. A forward still open after
/// `forwardLifetime` closes anyway.
@MainActor
@Observable
public final class SignInModel {
    public enum Phase: Equatable, Sendable {
        case ready
        case opening
        /// The page is open in the browser; `forwarded` while this Mac forwards its callback.
        case waiting(forwarded: Bool)
        case signedIn
        case expired
        case failed(String)

        /// A sign-in under way, which another click must not start again.
        var isUnderWay: Bool {
            switch self {
            case .opening, .waiting: true
            case .ready, .signedIn, .expired, .failed: false
            }
        }
    }

    public struct Card: Equatable, Identifiable, Sendable {
        public let link: SignInLink
        public var phase: Phase
        public var id: String { link.id }
    }

    nonisolated public static let forwardLifetime: Duration = .seconds(600)
    nonisolated public static let taskSleep: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }

    /// The links each session shows now, as the host last reported them.
    public private(set) var links: [String: [SignInLink]] = [:]
    /// The links the user clicked (or dismissed), by link id.
    public private(set) var attempts: [String: Card] = [:]
    public private(set) var dismissed: Set<String> = []
    /// This Mac's name, for the cards (nil when macOS does not say).
    public let thisMac: String?

    @ObservationIgnored private let ports: PortsModel
    @ObservationIgnored private let opener: any URLOpening
    @ObservationIgnored private let sleep: @Sendable (Duration) async throws -> Void
    @ObservationIgnored private var timers: [String: Task<Void, Never>] = [:]

    public init(
        ports: PortsModel, opener: any URLOpening = NSWorkspace.shared, thisMac: String? = Host.current().localizedName,
        sleep: @escaping @Sendable (Duration) async throws -> Void = SignInModel.taskSleep
    ) {
        self.ports = ports
        self.opener = opener
        self.thisMac = thisMac
        self.sleep = sleep
    }

    /// True on a client, where Sign in forwards the callback port first.
    public var forwards: Bool { ports.forwardsPorts }

    /// The cards of one session: sign-ins under way or finished, then new links.
    public func cards(for sessionId: String) -> [Card] {
        let started = attempts.values.filter { $0.link.sessionId == sessionId }.sorted { $0.id < $1.id }
        let fresh = (links[sessionId] ?? [])
            .filter { attempts[$0.id] == nil && !dismissed.contains($0.id) }
            .map { Card(link: $0, phase: .ready) }
        return started + fresh
    }

    // MARK: Host messages

    public func apply(_ message: ServerMessage) {
        switch message {
        case .signInLinks(let sessionId, let list):
            // Checked again here: only a loopback callback is ever forwarded.
            links[sessionId] = list.filter { $0.sessionId == sessionId && $0.isValid }
        case .ports(let sessionId, let list):
            settle(sessionId, listening: Set(list.map(\.port)))
        case .event(_, .sessionRemoved(let id)):
            links[id] = nil
            for card in attempts.values where card.link.sessionId == id {
                forget(card.id)
            }
        default:
            return
        }
    }

    /// A sign-in whose session stopped listening on its callback port got its callback.
    private func settle(_ sessionId: String, listening: Set<Int>) {
        for card in attempts.values where card.link.sessionId == sessionId && !listening.contains(card.link.port) {
            if case .waiting = card.phase { finish(card.id, as: .signedIn) }
        }
    }

    // MARK: Actions

    /// `signIn` from a button.
    func requestSignIn(_ link: SignInLink) {
        Task { await signIn(link) }
    }

    /// Forwards the callback port (on a client), then opens the page in this Mac's browser.
    func signIn(_ link: SignInLink) async {
        guard link.isValid, attempts[link.id]?.phase.isUnderWay != true else { return }
        attempts[link.id] = Card(link: link, phase: .opening)
        let forwarded: Bool
        do {
            forwarded = try await forward(link)
        } catch {
            attempts[link.id]?.phase = .failed(Self.describe(error, port: link.port))
            return
        }
        guard let url = URL(string: link.url), opener.open(url) else {
            if forwarded { stopForward(link) }
            attempts[link.id]?.phase = .failed("Couldn’t open the browser on this Mac.")
            return
        }
        attempts[link.id]?.phase = .waiting(forwarded: forwarded)
        let id = link.id
        let sleep = sleep
        timers[id] = Task {
            do {
                try await sleep(Self.forwardLifetime)
            } catch {
                return
            }
            self.expire(id)
        }
    }

    /// Stops a sign-in under way; the card offers Sign in again.
    func cancel(_ id: String) {
        forget(id)
    }

    /// Hides the card until the session shows the link again from scratch.
    func dismiss(_ id: String) {
        forget(id)
        dismissed.insert(id)
    }

    // MARK: Steps

    /// True when the port is now forwarded; false where the host runs on this Mac.
    private func forward(_ link: SignInLink) async throws(PortForwardError) -> Bool {
        guard let forwarder = ports.forwarder else { return false }
        let listed = ports.ports[link.sessionId]?.first { $0.port == link.port }
        let port = listed ?? SessionPort(sessionId: link.sessionId, port: link.port, processName: "sign-in", address: .loopbackV4)
        let key = ForwardKey(port)
        // A forward of this port on another local port is no use to the page's redirect.
        if let local = forwarder.forwards[key], local != link.port { forwarder.stop(key) }
        _ = try await forwarder.open(port, exactLocalPort: true)
        ports.syncForwards()
        return true
    }

    private func expire(_ id: String) {
        guard case .waiting? = attempts[id]?.phase else { return }
        finish(id, as: .expired)
    }

    private func finish(_ id: String, as phase: Phase) {
        timers.removeValue(forKey: id)?.cancel()
        if let card = attempts[id], card.phase == .waiting(forwarded: true) { stopForward(card.link) }
        attempts[id]?.phase = phase
    }

    private func forget(_ id: String) {
        finish(id, as: .ready)
        attempts[id] = nil
    }

    private func stopForward(_ link: SignInLink) {
        ports.forwarder?.stop(ForwardKey(sessionId: link.sessionId, remotePort: link.port))
        ports.syncForwards()
    }

    static func describe(_ error: PortForwardError, port: Int) -> String {
        if error == .noFreePort {
            return "Port \(port) is in use on this Mac. Quit what uses it, then try again."
        }
        return PortsModel.describe(error) ?? "The forward was stopped."
    }

    // MARK: Test hooks

    var pendingTimers: Int { timers.count }
}
