import Foundation
import MCProtocol
import Testing
@testable import MCUI

/// A verdict lost in a disconnect: re-sent once after reconnecting, then surfaced again.
@MainActor
struct ReconnectResendTests {
    let sent = SentMessages()

    func makeModel() -> AppModel {
        let sent = sent
        let model = AppModel(now: Fixtures.now, clock: { Fixtures.now })
        model.onSend = { sent.record($0) }
        model.apply(.connected)
        model.apply(.event(seq: 1, .snapshot(sessions: Fixtures.sessions, pending: Fixtures.decisions)))
        return model
    }

    func reconnect(_ model: AppModel, pending: [DecisionRecord] = Fixtures.decisions, seq: Int64 = 10) {
        model.apply(.reconnecting(attempt: 1))
        model.apply(.connected)
        model.apply(.event(seq: seq, .snapshot(sessions: Fixtures.sessions, pending: pending)))
    }

    @Test func aVerdictStillPendingAfterReconnectIsResentOnceWithItsMessage() {
        let model = makeModel()
        model.decide(id: Fixtures.id(2), verdict: .deny, message: "  use the staging db ")
        reconnect(model)
        #expect(sent.all == [
            .decide(id: Fixtures.id(2), verdict: .deny, message: "use the staging db"),
            .decide(id: Fixtures.id(2), verdict: .deny, message: "use the staging db"),
        ])
        #expect(!model.pending.contains { $0.id == Fixtures.id(2) })
        #expect(model.toast == nil)
    }

    @Test func stillPendingAfterTheResendShowsTheCardAgainWithAToast() throws {
        let model = makeModel()
        model.decide(id: Fixtures.id(1), verdict: .allow)
        reconnect(model, seq: 10)
        reconnect(model, seq: 20)
        #expect(sent.all.count == 2)
        #expect(model.pending.contains { $0.id == Fixtures.id(1) })
        let toast = try #require(model.toast)
        #expect(toast.kind == .error)
        #expect(toast.message.contains("couldn’t send — try again"))
        #expect(toast.message.contains("Push to main"))
        // The card is decidable again.
        model.decide(id: Fixtures.id(1), verdict: .deny)
        #expect(sent.all.last == .decide(id: Fixtures.id(1), verdict: .deny, message: nil))
    }

    @Test func aResolutionAfterTheResendIsReconciledQuietly() {
        let model = makeModel()
        model.decide(id: Fixtures.id(1), verdict: .allow)
        reconnect(model)
        model.apply(.event(seq: 11, .decisionResolved(Fixtures.resolved(Fixtures.decisions[0], .allowed))))
        #expect(model.toast == nil)
        #expect(model.decided.first?.id == Fixtures.id(1))
        reconnect(model, pending: Array(Fixtures.decisions.dropFirst()), seq: 20)
        #expect(sent.all.count == 2)
    }

    @Test func aVerdictTheHostAlreadyResolvedIsNotResent() {
        let model = makeModel()
        model.decide(id: Fixtures.id(1), verdict: .allow)
        reconnect(model, pending: Array(Fixtures.decisions.dropFirst()))
        #expect(sent.all.count == 1)
        #expect(model.toast == nil)
    }
}
