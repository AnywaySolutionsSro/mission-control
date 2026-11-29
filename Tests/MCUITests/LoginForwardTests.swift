import AppKit
import Foundation
import MCClient
import MCProtocol
import Testing
@testable import MCUI

/// Codex's sign-in page from another Mac: its callback port is forwarded to the Studio, where
/// Codex waits for it, before the page opens; the forward ends with the sheet. When no forward
/// can be made the sheet says so and points at the Studio.
@MainActor
struct LoginForwardTests {
    let sent = SentMessages()

    /// A client (its `ssh -L` launches nothing) with Codex's page sent, or the Studio itself.
    func makeModel(taken: Set<Int> = [], opener: any URLOpening = RecordingOpener(), page: String = AgentFixtures.codexPage)
        -> (AppModel, PortForwarder)
    {
        let forwarder = PortForwarder(host: PortFixtures.studio, launcher: InertForwardLauncher(), probe: OpenLoopback(taken: taken))
        let ports = PortsModel(opener: opener)
        let model = AgentFixtures.model(sent: sent, ports: ports)
        ports.use(forwarder)
        model.beginLogin(.codex)
        model.apply(.loginPrompt(agent: .codex, url: page, userCode: nil, expiresAt: nil))
        return (model, forwarder)
    }

    static let key = ForwardKey(sessionId: "login-codex", remotePort: 1455)

    @Test func theCallbackPortIsForwardedExactlyThenThePageOpens() async throws {
        let opener = RecordingOpener()
        let (model, forwarder) = makeModel(opener: opener)
        await model.openLoginPageNow()
        #expect(forwarder.forwards[Self.key] == 1455)
        #expect(opener.opened.map(\.absoluteString) == [AgentFixtures.codexPage])
        #expect(model.agents.login?.opening == .opened(forwardedPort: 1455))
        // Done (or Cancel) ends the forward.
        model.apply(.loginCompleted(agent: .codex))
        model.closeLogin()
        #expect(forwarder.forwards[Self.key] == nil)
    }

    @Test func aPortTakenHereSaysSoAndPointsAtTheStudio() async {
        let opener = RecordingOpener()
        let (model, forwarder) = makeModel(taken: [1455], opener: opener)
        await model.openLoginPageNow()
        #expect(model.agents.login?.opening == .failed(
            "Couldn’t forward port 1455 to the Studio. Port 1455 is in use on this Mac. Quit what uses it, then try again."
                + " You can sign in on the Studio instead, in Settings › Agents."))
        #expect(opener.opened.isEmpty)
        #expect(forwarder.forwards.isEmpty)
    }

    @Test func aBrowserThatDoesNotOpenEndsTheForward() async {
        let (model, forwarder) = makeModel(opener: FailingOpener())
        await model.openLoginPageNow()
        #expect(model.agents.login?.opening == .failed(SignInModel.noBrowser))
        #expect(forwarder.forwards.isEmpty)
    }

    @Test func aPageWithoutALocalCallbackNeedsNoForward() async {
        let (model, forwarder) = makeModel(page: AgentFixtures.codexLink)
        await model.openLoginPageNow()
        #expect(model.agents.login?.opening == .opened(forwardedPort: nil))
        #expect(forwarder.forwards.isEmpty)
    }

    /// A sheet closed while the page opened keeps no forward.
    @Test func aSheetGoneMeanwhileKeepsNoForward() async {
        let closing = ClosingOpener()
        let (model, forwarder) = makeModel(opener: closing)
        closing.onOpen = { model.closeLogin() }
        await model.openLoginPageNow()
        #expect(closing.opened == 1)
        #expect(forwarder.forwards.isEmpty)
        #expect(model.agents.login == nil)
        // Nothing to open without a page.
        await model.openLoginPageNow()
        #expect(closing.opened == 1)
    }
}

/// Opens nothing, and runs `onOpen` (on the main actor) as the page would open.
final class ClosingOpener: URLOpening, @unchecked Sendable {
    var onOpen: @MainActor () -> Void = {}
    private(set) var opened = 0

    func open(_ url: URL) -> Bool {
        opened += 1
        MainActor.assumeIsolated { onOpen() }
        return true
    }
}
