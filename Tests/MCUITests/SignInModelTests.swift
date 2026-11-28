import AppKit
import Foundation
import MCClient
import MCProtocol
import Synchronization
import Testing
@testable import MCUI

/// Opens nothing and says so.
final class FailingOpener: URLOpening {
    func open(_ url: URL) -> Bool { false }
}

enum SignInFixtures {
    static let url = "https://auth.example.com/authorize?client_id=x&redirect_uri=http%3A%2F%2Flocalhost%3A54321%2Fcallback"
    static let link = SignInLink(sessionId: "s-7f3a", url: url)!
    static let codex = SignInLink(
        sessionId: "s-7f3a", url: "https://auth.openai.com/oauth/authorize?redirect_uri=http://localhost:1455/auth/callback")!
    static let callback = SessionPort(sessionId: "s-7f3a", port: 54321, processName: "claude", address: .loopbackV4)
}

/// R1-auth on the client: the cards' states, the forward of the exact callback port, and
/// its end on success, on timeout, on Cancel and when the session goes.
@MainActor
struct SignInModelTests {
    let opener = RecordingOpener()
    static let immediately: @Sendable (Duration) async throws -> Void = { _ in }
    static let anHour: @Sendable (Duration) async throws -> Void = { _ in try await Task.sleep(for: .seconds(3_600)) }

    /// A client (forwarding with `ssh -L` that launches nothing) or the Studio itself.
    func makeModel(client: Bool = true, taken: Set<Int> = [], opener: (any URLOpening)? = nil, expiresAtOnce: Bool = false) -> (SignInModel, PortsModel) {
        let ports = PortsModel(opener: RecordingOpener())
        ports.use(client ? PortForwarder(host: PortFixtures.studio, launcher: InertForwardLauncher(), probe: OpenLoopback(taken: taken)) : nil)
        let model = SignInModel(
            ports: ports, opener: opener ?? self.opener, thisMac: "MacBook Air",
            sleep: expiresAtOnce ? Self.immediately : Self.anHour)
        return (model, ports)
    }

    @Test func cardsComeFromTheHostsValidLinksOnly() throws {
        let (model, _) = makeModel()
        var json = String(decoding: try JSONEncoder().encode(SignInFixtures.link), as: UTF8.self)
        json = json.replacingOccurrences(of: "54321", with: "22")
        let forged = try JSONDecoder().decode(SignInLink.self, from: Data(json.utf8))
        let otherSession = try #require(SignInLink(sessionId: "s-21c9", url: SignInFixtures.url))
        model.apply(.signInLinks(sessionId: "s-7f3a", links: [SignInFixtures.link, forged, otherSession]))
        #expect(model.cards(for: "s-7f3a").map(\.link) == [SignInFixtures.link])
        #expect(model.cards(for: "s-7f3a").first?.phase == .ready)
        #expect(model.cards(for: "s-21c9").isEmpty)
        model.apply(.pong(nonce: 1))
        #expect(model.forwards)
    }

    @Test func onAClientSignInForwardsTheExactPortThenOpensTheBrowser() async {
        let (model, ports) = makeModel()
        ports.watch(["s-7f3a"])
        ports.apply(.ports(sessionId: "s-7f3a", ports: [SignInFixtures.callback]))
        model.apply(.signInLinks(sessionId: "s-7f3a", links: [SignInFixtures.link]))
        await model.signIn(SignInFixtures.link)
        #expect(ports.forwards == [ForwardKey(SignInFixtures.callback): 54321])
        #expect(opener.opened == [URL(string: SignInFixtures.url)!])
        #expect(model.cards(for: "s-7f3a").map(\.phase) == [.waiting(forwarded: true)])
        #expect(model.pendingTimers == 1)
        // A second click while it waits does nothing.
        await model.signIn(SignInFixtures.link)
        #expect(opener.opened.count == 1)
        // The page called back: the session stops listening, the forward closes.
        ports.apply(.ports(sessionId: "s-7f3a", ports: []))
        model.apply(.ports(sessionId: "s-7f3a", ports: []))
        #expect(model.cards(for: "s-7f3a").map(\.phase) == [.signedIn])
        #expect(ports.forwards.isEmpty)
        #expect(model.pendingTimers == 0)
        model.dismiss(SignInFixtures.link.id)
        #expect(model.cards(for: "s-7f3a").isEmpty)
    }

    @Test func aForwardOnAnotherLocalPortIsReplacedAndAnUnlistedPortStillForwards() async {
        let (model, ports) = makeModel(taken: [54321])
        ports.watch(["s-7f3a"])
        ports.apply(.ports(sessionId: "s-7f3a", ports: [SignInFixtures.callback]))
        await ports.open(SignInFixtures.callback)
        #expect(ports.forwards[ForwardKey(SignInFixtures.callback)] == 54322)
        // 54321 is busy on this Mac: the sign-in cannot keep its port.
        await model.signIn(SignInFixtures.link)
        #expect(model.attempts[SignInFixtures.link.id]?.phase == .failed("Port 54321 is in use on this Mac. Quit what uses it, then try again."))
        #expect(ports.forwards.isEmpty)
        // Codex's port was never listed here: it is forwarded all the same (the host checks it).
        await model.signIn(SignInFixtures.codex)
        #expect(ports.forwards[ForwardKey(sessionId: "s-7f3a", remotePort: 1455)] == 1455)
    }

    @Test func onTheStudioThePageJustOpens() async {
        let (model, ports) = makeModel(client: false)
        await model.signIn(SignInFixtures.link)
        #expect(opener.opened.count == 1)
        #expect(ports.forwards.isEmpty)
        #expect(!model.forwards)
        #expect(model.attempts[SignInFixtures.link.id]?.phase == .waiting(forwarded: false))
        // Other sessions' ports, or the port still listening, settle nothing.
        model.apply(.ports(sessionId: "s-21c9", ports: []))
        model.apply(.ports(sessionId: "s-7f3a", ports: [SignInFixtures.callback]))
        #expect(model.attempts[SignInFixtures.link.id]?.phase == .waiting(forwarded: false))
        model.apply(.ports(sessionId: "s-7f3a", ports: []))
        #expect(model.attempts[SignInFixtures.link.id]?.phase == .signedIn)
        // Signed in already: nothing more settles it.
        model.apply(.ports(sessionId: "s-7f3a", ports: []))
        #expect(model.attempts[SignInFixtures.link.id]?.phase == .signedIn)
    }

    @Test func aBrowserThatDoesNotOpenClosesTheForward() async {
        let (model, ports) = makeModel(opener: FailingOpener())
        await model.signIn(SignInFixtures.link)
        #expect(model.attempts[SignInFixtures.link.id]?.phase == .failed("Couldn’t open the browser on this Mac."))
        #expect(ports.forwards.isEmpty)
        // A failed sign-in may be tried again.
        await model.signIn(SignInFixtures.link)
        #expect(model.attempts[SignInFixtures.link.id]?.phase == .failed("Couldn’t open the browser on this Mac."))
        let (studio, _) = makeModel(client: false, opener: FailingOpener())
        await studio.signIn(SignInFixtures.link)
        #expect(studio.attempts[SignInFixtures.link.id]?.phase == .failed("Couldn’t open the browser on this Mac."))
    }

    @Test func theForwardClosesAfterTenMinutes() async {
        let (model, ports) = makeModel(expiresAtOnce: true)
        await model.signIn(SignInFixtures.link)
        #expect(await waitUntil { model.attempts[SignInFixtures.link.id]?.phase == .expired })
        #expect(ports.forwards.isEmpty)
        #expect(SignInModel.forwardLifetime == .seconds(600))
    }

    @Test func aTimerForAFinishedSignInDoesNothing() async {
        let gate = AsyncGate()
        let ports = PortsModel(opener: RecordingOpener())
        let model = SignInModel(ports: ports, opener: opener, thisMac: nil, sleep: { _ in await gate.wait() })
        await model.signIn(SignInFixtures.link)
        model.apply(.ports(sessionId: "s-7f3a", ports: []))
        model.requestSignIn(SignInFixtures.codex)
        #expect(await waitUntil { opener.opened.count == 2 })
        model.cancel(SignInFixtures.codex.id)
        await gate.open()
        try? await Task.sleep(for: .milliseconds(20))
        #expect(model.attempts[SignInFixtures.link.id]?.phase == .signedIn)
        #expect(model.attempts[SignInFixtures.codex.id] == nil)
    }

    @Test func cancelDismissAndAnEndedSessionClearCards() async {
        let (model, ports) = makeModel()
        model.apply(.signInLinks(sessionId: "s-7f3a", links: [SignInFixtures.link, SignInFixtures.codex]))
        await model.signIn(SignInFixtures.link)
        model.cancel(SignInFixtures.link.id)
        #expect(ports.forwards.isEmpty)
        #expect(model.cards(for: "s-7f3a").map(\.phase) == [.ready, .ready])
        model.dismiss(SignInFixtures.codex.id)
        #expect(model.cards(for: "s-7f3a").map(\.link) == [SignInFixtures.link])
        await model.signIn(SignInFixtures.codex)
        await model.signIn(SignInFixtures.link)
        #expect(model.cards(for: "s-7f3a").count == 2)
        model.apply(.event(seq: 2, .sessionRemoved(id: "s-7f3a")))
        #expect(model.cards(for: "s-7f3a").isEmpty)
        #expect(ports.forwards.isEmpty)
    }

    @Test func describesForwardFailures() {
        #expect(SignInModel.describe(.noFreePort, port: 1455) == "Port 1455 is in use on this Mac. Quit what uses it, then try again.")
        #expect(SignInModel.describe(.notReady, port: 1455) == "The forward didn’t start in time.")
        #expect(SignInModel.describe(.stopped, port: 1455) == "The forward was stopped.")
    }

    @Test func theRealTimerEndsWhenCancelled() async {
        let model = SignInModel(ports: PortsModel(opener: RecordingOpener()), opener: opener)
        await model.signIn(SignInFixtures.link)
        model.cancel(SignInFixtures.link.id)
        try? await Task.sleep(for: .milliseconds(20))
        #expect(model.pendingTimers == 0)
        try? await SignInModel.taskSleep(.milliseconds(1))
    }

    @Test func theAppModelPassesMessagesOn() {
        let model = AppModel(now: Fixtures.now, clock: { Fixtures.now })
        model.apply(.signInLinks(sessionId: "s-7f3a", links: [SignInFixtures.link]))
        #expect(model.signIn.cards(for: "s-7f3a").count == 1)
    }
}

/// Holds waiters until opened.
actor AsyncGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        waiters.forEach { $0.resume() }
        waiters = []
    }
}
