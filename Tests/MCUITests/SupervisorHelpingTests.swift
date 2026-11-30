import AppKit
import Foundation
import MCProtocol
import SwiftUI
import Testing
@testable import MCUI

/// Settings › Supervisor › "Is it helping?" (assistant spec §11): asked of a host that serves
/// it, drawn from the host's counts only.
@MainActor
@Suite(.timeLimit(.minutes(1))) struct SupervisorHelpingTests {
    static let report = HelpingReport(
        since: Fixtures.ago(7 * 86_400), until: Fixtures.now,
        cards: [
            HelpingReport.Cards(kind: .savePlan, shown: 2, accepted: 2, dismissed: 0, left: 0),
            HelpingReport.Cards(kind: .startBrief, shown: 4, accepted: 3, dismissed: 1, left: 0),
            HelpingReport.Cards(kind: .retireNote, shown: 5, accepted: 1, dismissed: 3, left: 1),
        ],
        feedShown: 6, feedPutAway: 2, stepsDone: 3, reviewLatency: 1_500, reviewsCounted: 4, turns: 18, dollars: 2.4,
        underused: [.retireNote])

    static func model(features: Set<HostFeature> = HostFeature.current) -> (AppModel, SentMessages) {
        let model = AppModel(now: Fixtures.now, clock: { Fixtures.now })
        let sent = SentMessages()
        model.onSend = { sent.record($0) }
        model.apply(.connected)
        model.apply(hostFeatures: features)
        sent.clear()
        return (model, sent)
    }

    func render(_ view: some View, size: CGSize = CGSize(width: 680, height: 900)) {
        let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height))
        host.frame = CGRect(origin: .zero, size: size)
        host.layoutSubtreeIfNeeded()
        _ = host.fittingSize
    }

    @Test func theCardAsksAHostThatServesItAndShowsItsAnswer() {
        let (model, sent) = Self.model()
        #expect(model.hostServesHelping && model.supervisorHelping == nil)
        render(SupervisorSettingsPage(host: nil, key: nil, budget: nil, model: model))
        #expect(sent.all.filter { $0 == .supervisorHelping }.count == 1)
        model.apply(.supervisorHelping(Self.report))
        #expect(model.supervisorHelping == Self.report)
        // An older host is asked nothing, and the page has no such card.
        let (older, none) = Self.model(features: [.supervisorAssistant, .grants])
        #expect(!older.hostServesHelping)
        render(SupervisorSettingsPage(host: nil, key: nil, budget: nil, model: older))
        older.requestSupervisorHelping()
        #expect(none.all.allSatisfy { $0 != .supervisorHelping })
    }

    @Test func theCardDrawsTheReport() {
        let (model, _) = Self.model()
        let waiting = SupervisorHelpingCard(model: model).padding().frame(width: 560).background(Palette.canvas)
        assertAppearances(of: waiting, size: CGSize(width: 560, height: 200), named: "helping-waiting")
        model.apply(.supervisorHelping(Self.report))
        let card = SupervisorHelpingCard(model: model).padding().frame(width: 560).background(Palette.canvas)
        assertAppearances(of: card, size: CGSize(width: 560, height: 420), named: "helping")
        let quiet = HelpingReport(
            since: Fixtures.ago(7 * 86_400), until: Fixtures.now, cards: [], feedShown: 0, feedPutAway: 0, stepsDone: 0,
            reviewLatency: nil, reviewsCounted: 0, turns: 0, dollars: 0, underused: [])
        model.apply(.supervisorHelping(quiet))
        let empty = SupervisorHelpingCard(model: model).padding().frame(width: 560).background(Palette.canvas)
        assertAppearances(of: empty, size: CGSize(width: 560, height: 320), named: "helping-quiet")
    }

    @Test func theWordsAreBuiltFromNumbersAndKinds() {
        #expect(CardKind.allCases.map(HelpingWords.title) == [
            "Plans", "Sessions", "Batches of sessions", "Notes", "Notes to retire", "Grants", "Messages to sessions",
            "Session controls", "Other cards",
        ])
        #expect(HelpingWords.cards(Self.report.cards[1]) == "3 of 4 accepted (75%) · 1 dismissed · 0 left")
        #expect(HelpingWords.cards(HelpingReport.Cards(kind: .saveNote, shown: 0, accepted: 0, dismissed: 0, left: 0))
            == "0 of 0 accepted · 0 dismissed · 0 left")
        #expect(HelpingWords.feed(Self.report) == "6 new · 2 dismissed or snoozed")
        #expect(HelpingWords.review(Self.report) == "median 25 min over 4 sessions")
        let one = HelpingReport(
            since: Fixtures.now, until: Fixtures.now, cards: [], feedShown: 0, feedPutAway: 0, stepsDone: 0, reviewLatency: 9_000,
            reviewsCounted: 1, turns: 0, dollars: 0, underused: [])
        #expect(HelpingWords.review(one) == "median 2.5 h over 1 session")
        #expect(HelpingWords.spend(Self.report) == "18 · $2.40")
        #expect(HelpingWords.underused([.retireNote, .startBrief]).hasPrefix("Offered less: notes to retire, sessions."))
    }
}
