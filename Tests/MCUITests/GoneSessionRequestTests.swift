import Foundation
import MCProtocol
import Testing
@testable import MCUI

/// W4-FIX (scope addition): ending a session showed an "unknown session" toast. The
/// ended conversation stays open, and its per-session refreshers (the artifact chips'
/// listing, the Git chip, ports, review) kept asking the host about a session it had
/// already forgotten.
@MainActor
struct GoneSessionRequestTests {
    let sent = SentMessages()
    static let ended = SessionIsolationTests.ended
    static let live = SessionIsolationTests.live

    func makeModel() -> AppModel {
        let sent = sent
        let model = AppModel(now: Fixtures.now, clock: { Fixtures.now })
        model.onSend = { sent.record($0) }
        model.apply(.connected)
        model.apply(.event(seq: 1, .snapshot(sessions: [Self.ended, Self.live], pending: [])))
        model.openLiveView(sessionId: Self.ended.id)
        model.apply(.timeline(sessionId: Self.ended.id, items: SessionIsolationTests.endedItems, reset: true))
        return model
    }

    /// Everything a session view and its panels ask the host about one session.
    func askAbout(_ id: String, in model: AppModel) {
        model.artifacts.refreshForMentions(in: "Wrote ./report.html", sessionId: id)
        model.artifacts.refresh(sessionId: id)
        model.artifacts.pin("report.html", sessionId: id)
        model.git.refresh(.session(id: id))
        model.refreshChangeCount(sessionId: id)
        model.ports.send(.watchPorts(sessionId: id))
    }

    /// Requests naming the session; stopping what was watched for it is not asking about it.
    func mentions(_ id: String) -> [ClientMessage] {
        sent.all.filter { message in
            switch message {
            case .unwatchTimeline, .unwatchPorts: false
            default: String(describing: message).contains(id)
            }
        }
    }

    @Test func endingTheShownSessionSendsNothingMoreAboutItAndShowsNoToast() {
        let model = makeModel()
        model.retire(sessionId: Self.ended.id)
        let before = mentions(Self.ended.id).count
        // Still shown (read-only) after End: its views keep refreshing.
        askAbout(Self.ended.id, in: model)
        model.apply(.event(seq: 2, .sessionRemoved(id: Self.ended.id)))
        #expect(model.shownSession?.id == Self.ended.id)
        askAbout(Self.ended.id, in: model)
        #expect(mentions(Self.ended.id).count == before)
        // The live sibling is still asked about.
        askAbout(Self.live.id, in: model)
        #expect(mentions(Self.live.id).count >= 5)
        #expect(model.toast == nil)
    }

    /// A request sent just before the session went away: its "unknown session" answer is
    /// not shown. One about a session the client still thinks exists is.
    @Test func anUnknownSessionAnswerIsQuietOnlyForAGoneSession() {
        let model = makeModel()
        model.artifacts.refresh(sessionId: Self.ended.id)
        model.apply(.event(seq: 2, .sessionRemoved(id: Self.ended.id)))
        model.apply(.error("unknown session"))
        #expect(model.toast == nil)
        // Each quiet answer matches one request: a second is shown.
        model.apply(.error("unknown session"))
        #expect(model.toast?.message == "unknown session")
        model.dismissToast()
        model.artifacts.refresh(sessionId: Self.live.id)
        model.apply(.error("unknown session"))
        #expect(model.toast?.message == "unknown session")
    }

    @Test func aSessionGoneFromASnapshotIsGoneAndOneThatComesBackIsNot() {
        let model = makeModel()
        model.apply(.event(seq: 2, .snapshot(sessions: [Self.live], pending: [])))
        model.git.refresh(.session(id: Self.ended.id))
        #expect(mentions(Self.ended.id).filter { if case .gitStatus = $0 { true } else { false } }.isEmpty)
        model.apply(.event(seq: 3, .sessionUpdated(Self.ended)))
        model.git.refresh(.session(id: Self.ended.id))
        #expect(sent.all.last == .gitStatus(target: .session(id: Self.ended.id)))
        // Requests about no session, or a project, always go.
        model.git.refresh(.project(path: Self.ended.projectPath))
        #expect(sent.all.last == .gitStatus(target: .project(path: Self.ended.projectPath)))
    }
}
