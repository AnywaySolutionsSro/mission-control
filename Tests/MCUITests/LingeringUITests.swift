import AppKit
import MCProtocol
import SnapshotTesting
import SwiftUI
import Testing
@testable import MCUI

enum LingeringFixtures {
    static let conversation = "aaaaaaaa-0000-4000-8000-0000000000a7"

    static func terminal(_ n: Int, agent: AgentKind = .claude) -> LingeringSession {
        LingeringSession(
            id: "terminal:atelier-\(n)", kind: .terminal, agent: agent, name: "atelier-\(n)", conversationId: conversation,
            cwd: "/Users/someone/code/atelier")
    }

    static let agent = LingeringSession(
        id: "agent:s-1", kind: .agent, agent: .codex, name: "Harbor cleanup", conversationId: nil, cwd: "/Users/someone/code/harbor")
    static let newer = LingeringSession(id: "pane:1", kind: .unknown, agent: .unknown, name: "pane", conversationId: nil, cwd: nil)

    @MainActor static func model(_ list: [LingeringSession], connection: ConnectionState = .connected) -> AppModel {
        let model = AppModel(now: Fixtures.now, clock: { Fixtures.now })
        model.apply(connection)
        model.apply(.event(seq: 1, .snapshot(sessions: Fixtures.sessions, pending: [])))
        model.apply(.lingeringSessions(list))
        return model
    }
}

@MainActor
@Suite struct LingeringModelTests {
    @Test func endSendsOneIdOnceAndWaitsForTheNextList() {
        let model = LingeringFixtures.model([LingeringFixtures.terminal(1), LingeringFixtures.agent, LingeringFixtures.newer])
        let sent = SentMessages()
        model.onSend = { sent.record($0) }
        let first = LingeringFixtures.terminal(1)
        model.endLingering(first)
        model.endLingering(first)
        model.endLingering(LingeringFixtures.terminal(9))
        model.endLingering(LingeringFixtures.newer)
        #expect(sent.all == [.endLingeringSessions(ids: [first.id])])
        #expect(!model.canEndLingering(first))
        // End all leaves out what is already being ended and what this client does not know.
        model.endAllLingering()
        #expect(sent.all.last == .endLingeringSessions(ids: [LingeringFixtures.agent.id]))
        model.endAllLingering()
        #expect(sent.all.count == 2)
        // The host's next list is the truth, and frees the buttons.
        model.apply(.lingeringSessions([LingeringFixtures.agent]))
        #expect(model.lingering.sessions == [LingeringFixtures.agent])
        #expect(model.canEndLingering(LingeringFixtures.agent))
    }

    @Test func aLaptopProvesItsEndAndDecliningSendsNothing() async {
        let model = LingeringFixtures.model([LingeringFixtures.terminal(1), LingeringFixtures.agent])
        let sent = SentMessages()
        model.onSend = { sent.record($0) }
        let signer = FakePresenceSigner()
        model.presenceSigner = signer
        signer.declines = true
        model.endLingering(LingeringFixtures.terminal(1))
        #expect(await waitUntil { model.lingering.ending.isEmpty })
        #expect(sent.all.isEmpty && signer.signed == [.endLingering(ids: [LingeringFixtures.terminal(1).id])])
        signer.declines = false
        model.endAllLingering()
        #expect(await waitUntil { !sent.all.isEmpty })
        let ids = [LingeringFixtures.terminal(1).id, LingeringFixtures.agent.id]
        guard case .endLingeringSessions(let sentIds, let proof?)? = sent.all.first else { Issue.record("no proof: \(sent.all)"); return }
        #expect(sentIds == ids && sent.all.count == 1)
        #expect(signer.signed.last == .endLingering(ids: ids) && proof.signedAt == Date(timeIntervalSince1970: 1_800_000_000))
    }

    @Test func aStuckCheckOffersRetryAndContinueOnce() async {
        let model = LingeringFixtures.model([])
        let sent = SentMessages()
        model.onSend = { sent.record($0) }
        #expect(!model.lingering.isShown && !model.canDecideLingeringCheck)
        model.retryLingeringCheck()
        model.skipLingeringCheck()
        #expect(sent.all.isEmpty)
        model.apply(.lingeringCheckFailed(true))
        #expect(model.lingering.isShown && model.canDecideLingeringCheck)
        LingeringCheckRow(model: model).model.retryLingeringCheck()
        model.skipLingeringCheck()
        #expect(sent.all == [.retryLingeringCheck])
        model.apply(.lingeringCheckFailed(true))
        model.skipLingeringCheck()
        #expect(sent.all.last == .skipLingeringCheck(proof: nil))
        model.apply(.lingeringCheckFailed(false))
        #expect(!model.lingering.isShown)
        // A snapshot forgets it until the Studio says it again.
        model.apply(.lingeringCheckFailed(true))
        model.apply(.event(seq: 3, .snapshot(sessions: Fixtures.sessions, pending: [])))
        #expect(!model.lingering.checkFailed)
    }

    @Test func aRefusedRetryOrSkipFreesTheButtons() {
        let model = LingeringFixtures.model([])
        model.apply(.lingeringCheckFailed(true))
        model.retryLingeringCheck()
        #expect(!model.canDecideLingeringCheck)
        let subject = HostErrorSubject(request: RequestName.retryLingeringCheck, sessionId: nil, path: nil, itemId: nil)
        model.apply(.failure(HostError(.busy, message: "too many requests", subject: subject)))
        #expect(model.canDecideLingeringCheck)
        model.skipLingeringCheck()
        #expect(!model.canDecideLingeringCheck)
        model.apply(.error("session is busy"))
        #expect(model.canDecideLingeringCheck)
    }

    @Test func aLaptopProvesItContinuesWithoutChecking() async {
        let model = LingeringFixtures.model([])
        model.apply(.lingeringCheckFailed(true))
        let sent = SentMessages()
        model.onSend = { sent.record($0) }
        let signer = FakePresenceSigner()
        model.presenceSigner = signer
        signer.declines = true
        model.skipLingeringCheck()
        #expect(await waitUntil { !model.lingering.deciding })
        #expect(sent.all.isEmpty && signer.signed == [.skipLingeringCheck])
        signer.declines = false
        model.skipLingeringCheck()
        #expect(await waitUntil { !sent.all.isEmpty })
        guard case .skipLingeringCheck(let proof?)? = sent.all.first else { Issue.record("no proof: \(sent.all)"); return }
        #expect(proof.signedAt == Date(timeIntervalSince1970: 1_800_000_000))
    }

    @Test func nothingIsEndedWhileOffline() {
        let model = LingeringFixtures.model([LingeringFixtures.terminal(1)], connection: .reconnecting(attempt: 1))
        let sent = SentMessages()
        model.onSend = { sent.record($0) }
        model.endLingering(LingeringFixtures.terminal(1))
        model.endAllLingering()
        #expect(sent.all.isEmpty)
    }

    @Test func aNewSnapshotForgetsTheListUntilTheHostSendsItAgain() {
        let model = LingeringFixtures.model([LingeringFixtures.terminal(1)])
        model.apply(.event(seq: 2, .snapshot(sessions: Fixtures.sessions, pending: [])))
        #expect(model.lingering.sessions.isEmpty)
    }

    @Test func theTitleCountsWhatRuns() {
        #expect(AppModel.lingeringTitle(terminals: 1, agents: 0) == "1 terminal session from before the update is still running")
        #expect(AppModel.lingeringTitle(terminals: 3, agents: 1) == "3 terminal sessions from before the update are still running")
        #expect(AppModel.lingeringTitle(terminals: 0, agents: 1) == "1 agent Octopod cannot take over is still running")
        #expect(AppModel.lingeringTitle(terminals: 0, agents: 2) == "2 agents Octopod cannot take over are still running")
    }

    @Test func eachRowSaysWhatItIs() {
        #expect(LingeringRow.detail(LingeringFixtures.terminal(1)) == "Terminal · /Users/someone/code/atelier")
        #expect(LingeringRow.detail(LingeringFixtures.newer) == "Shown by a newer Studio")
        #expect(LingeringRow.detail(LingeringFixtures.agent).hasPrefix("Codex no longer trusts"))
        let bare = LingeringSession(id: "terminal:x", kind: .terminal, agent: .claude, name: "x", conversationId: nil, cwd: nil)
        #expect(LingeringRow.detail(bare) == "Terminal")
        let model = LingeringFixtures.model([bare])
        let sent = SentMessages()
        model.onSend = { sent.record($0) }
        LingeringRow(model: model, item: bare).end()
        #expect(sent.all == [.endLingeringSessions(ids: ["terminal:x"])])
    }
}

/// The banner, dark and light.
@MainActor
@Suite(.serialized, .snapshots(record: .missing))
struct LingeringSnapshotTests {
    @Test func bannerWithMoreRowsThanItShows() {
        let list = (1...4).map { LingeringFixtures.terminal($0, agent: $0 == 2 ? .codex : .claude) } + [LingeringFixtures.agent]
        let model = LingeringFixtures.model(list)
        assertAppearances(
            of: LingeringBanner(model: model).frame(width: 860, height: 440, alignment: .top).background(Palette.canvas),
            size: CGSize(width: 860, height: 440), named: "lingering-banner")
    }

    @Test func bannerForOneAgentWhileDisconnected() {
        let model = LingeringFixtures.model([LingeringFixtures.agent], connection: .reconnecting(attempt: 1))
        assertAppearances(
            of: LingeringBanner(model: model).frame(width: 860, height: 220, alignment: .top).background(Palette.canvas),
            size: CGSize(width: 860, height: 220), named: "lingering-banner-one")
    }

    @Test func windowWithTheBanner() {
        let model = LingeringFixtures.model([LingeringFixtures.terminal(1), LingeringFixtures.terminal(2, agent: .codex)])
        model.show(.sessions)
        assertAppearances(
            of: RootView(model: model, terminalHost: nil, sidebar: SidebarLayout(isPinned: true)), size: SnapshotSize.window,
            named: "lingering-window")
    }

    @Test func bannerWhileTheCheckIsStuck() {
        let model = LingeringFixtures.model([LingeringFixtures.terminal(1)])
        model.apply(.lingeringCheckFailed(true))
        assertAppearances(
            of: LingeringBanner(model: model).frame(width: 860, height: 300, alignment: .top).background(Palette.canvas),
            size: CGSize(width: 860, height: 300), named: "lingering-banner-stuck")
    }

    @Test func noBannerWithNothingListed() {
        let model = LingeringFixtures.model([])
        let controller = NSHostingController(rootView: LingeringBanner(model: model))
        #expect(renderPNG(controller, size: CGSize(width: 200, height: 50)) != nil)
    }
}
