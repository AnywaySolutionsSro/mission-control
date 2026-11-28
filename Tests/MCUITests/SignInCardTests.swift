import AppKit
import MCClient
import MCProtocol
import SwiftUI
import Testing
@testable import MCUI

/// R1-auth: the conversation's sign-in cards, in every state, on a client and on the Studio.
@MainActor
@Suite(.snapshots(record: .missing))
struct SignInCardTests {
    static let size = CGSize(width: 880, height: 600)
    static let none = SignInCardActions(signIn: {}, cancel: {}, dismiss: {})

    func card(_ phase: SignInModel.Phase, link: SignInLink = SignInFixtures.link, forwards: Bool = true) -> SignInCard {
        SignInCard(card: SignInModel.Card(link: link, phase: phase), forwards: forwards, thisMac: "MacBook Air", actions: Self.none)
    }

    @Test func everyStateOnAClient() {
        let view = Canvas(alignment: .top) {
            VStack(spacing: Metrics.sm) {
                card(.ready)
                card(.opening, link: SignInFixtures.codex)
                card(.waiting(forwarded: true))
                card(.signedIn)
                card(.failed("Port 54321 is in use on this Mac. Quit what uses it, then try again."))
                card(.expired)
            }
        }
        assertAppearances(of: view, size: Self.size, named: "sign-in-cards")
    }

    @Test func onTheStudio() {
        let view = Canvas(alignment: .top) { card(.ready, forwards: false) }
        assertAppearances(of: view, size: CGSize(width: 880, height: 140), named: "sign-in-card-studio")
    }

    @Test func theWordsSayWhichMacTheBrowserOpensOn() {
        #expect(SignInText.whereItOpens(port: 1455, forwards: true, thisMac: "MacBook Air")
            == "Opens in the browser on this Mac (MacBook Air), not on the Studio. Its port 1455 is forwarded to the Studio until you’re signed in (10 min at most).")
        #expect(SignInText.whereItOpens(port: 1455, forwards: false, thisMac: nil)
            == "Opens in the browser on this Mac, the Studio this session runs on.")
        #expect(SignInText.title(SignInFixtures.codex) == "Sign-in page from auth.openai.com")
        #expect(SignInText.status(.ready) == nil)
    }

    @Test func theCardsButtonsReachTheModel() async {
        let opener = RecordingOpener()
        let ports = PortsModel(opener: RecordingOpener())
        let model = SignInModel(ports: ports, opener: opener, thisMac: nil)
        model.apply(.signInLinks(sessionId: "s-7f3a", links: [SignInFixtures.link, SignInFixtures.codex]))
        let cards = SignInCards(model: model, sessionId: "s-7f3a")
        #expect(renderPNG(NSHostingController(rootView: cards), size: CGSize(width: 880, height: 300)) != nil)
        let first = cards.actions(for: SignInModel.Card(link: SignInFixtures.link, phase: .ready))
        first.signIn()
        #expect(await waitUntil { opener.opened.count == 1 })
        first.cancel()
        cards.actions(for: SignInModel.Card(link: SignInFixtures.codex, phase: .ready)).dismiss()
        #expect(model.cards(for: "s-7f3a").map(\.phase) == [.ready])
    }

    @Test func theSessionViewShowsTheCards() {
        let model = AppModel(now: Fixtures.now, clock: { Fixtures.now })
        model.apply(.connected)
        model.apply(.event(seq: 1, .snapshot(sessions: Fixtures.sessions, pending: [])))
        model.show(.sessions)
        model.select(session: "s-7f3a")
        model.apply(.signInLinks(sessionId: "s-7f3a", links: [SignInFixtures.link]))
        let session = try? #require(model.selectedSession)
        guard let session else { return }
        let view = SessionView(model: model, session: session, host: nil)
        #expect(renderPNG(NSHostingController(rootView: view), size: CGSize(width: 900, height: 700)) != nil)
    }
}
