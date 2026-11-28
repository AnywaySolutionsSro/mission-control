import Foundation
import MCProtocol
import SnapshotTesting
import SwiftUI
import Testing
@testable import MCUI

extension ProjectFixtures {
    /// A live session of this project (`Fixtures.sessions`) and one that is gone.
    static let liveStart = ProposalStart(sessionId: "s-c04e", at: Fixtures.ago(100))
    static let endedStart = ProposalStart(sessionId: "s-gone", at: Fixtures.ago(900))

    /// Ideas: one running its session, one whose session ended, one never started.
    static var startedIdeas: [SupervisorIdea] {
        [ideas[0].with(started: liveStart), ideas[1].with(started: endedStart), ideas[2]]
    }

    /// Proposals: one running, one ended, one carrying out an idea that was started.
    static var startedThread: [ThreadMessage] {
        [
            proposal(1, prompt: "Run the reconnect e2e suite.", idea: nil, age: 400).with(started: liveStart),
            proposal(2, prompt: "Trim the sessions table.", idea: nil, age: 300).with(started: endedStart),
            proposal(3, prompt: "Write the weekly digest.", idea: nil, age: 200),
        ]
    }
}

/// W4-FIX bug 1: a proposal started once is never startable again, as the host records it.
@MainActor
struct ProposalStartUITests {
    typealias F = ProjectFixtures
    let sent = SentMessages()

    func opened(ideas: [SupervisorIdea] = F.startedIdeas, thread: [ThreadMessage] = F.startedThread) -> AppModel {
        let model = Models.projectPage(state: F.state(ideas: ideas, thread: thread))
        let sent = sent
        model.onSend = { sent.record($0) }
        return model
    }

    var starts: [ClientMessage] {
        sent.all.filter { if case .startSession = $0 { true } else { false } }
    }

    @Test func eachCardShowsItsStartAndOnlyTheUnstartedOnesStart() {
        let model = opened()
        #expect(model.startState(.idea(Fixtures.id(101))) == .running(sessionId: "s-c04e"))
        #expect(model.startState(.idea(Fixtures.id(102))) == .ended)
        #expect(model.startState(.idea(Fixtures.id(103))) == .startable)
        #expect(model.startState(.message(Fixtures.id(201))) == .running(sessionId: "s-c04e"))
        #expect(model.startState(.message(Fixtures.id(202))) == .ended)
        #expect(model.startState(.message(Fixtures.id(203))) == .startable)
        for target in [StartTarget.idea(Fixtures.id(101)), .idea(Fixtures.id(102)), .message(Fixtures.id(201)), .message(Fixtures.id(202))] {
            model.openStartPicker(target)
            model.startFromSupervisor(target, mode: .rules)
        }
        #expect(model.projectPage?.startPicker == nil)
        #expect(starts.isEmpty)
        model.startFromSupervisor(.message(Fixtures.id(203)), mode: .rules)
        #expect(starts.count == 1)
    }

    /// Reopening the page (or another client, or a restart): the host's record decides,
    /// not this page's memory. The user's report: the card was startable again.
    @Test func aStartedProposalStaysStartedAfterThePageIsOpenedAgain() {
        let model = opened(ideas: [], thread: [F.proposal(1, idea: nil)])
        let target = StartTarget.message(Fixtures.id(201))
        model.startFromSupervisor(target, mode: .rules)
        #expect(model.startState(target) == .starting)
        model.closeProjectPage()
        model.openProject(F.path)
        model.apply(.projectState(F.state(ideas: [], thread: [F.proposal(1, idea: nil).with(started: F.liveStart)])))
        #expect(model.startState(target) == .running(sessionId: "s-c04e"))
        model.startFromSupervisor(target, mode: .rules)
        #expect(starts.count == 1)
        // The host's push arrives while the page is open; then the session ends.
        model.apply(.threadMessage(F.proposal(1, idea: nil).with(started: F.liveStart)))
        model.apply(.event(seq: 90, .sessionRemoved(id: "s-c04e")))
        #expect(model.startState(target) == .ended)
    }

    @Test func openSessionOpensTheRunningSessionOnly() {
        let model = opened()
        model.openStartedSession(.idea(Fixtures.id(102)))
        model.openStartedSession(.idea(Fixtures.id(103)))
        #expect(model.isShowingProject)
        StartSessionButton(model: model, target: .message(Fixtures.id(201)), help: "").openSession()
        #expect(!model.isShowingProject)
        #expect(model.selection.area == .sessions)
        #expect(model.selection.sessionId == "s-c04e")
        // Without a page, nothing is started or open.
        #expect(model.startState(.idea(Fixtures.id(101))) == .startable)
    }

    @Test func onlyASessionProposalCarriesAStart() {
        let user = F.proposal(1, idea: nil, role: .user).with(started: F.liveStart)
        #expect(ThreadBubbleModel(user).started == nil)
        #expect(ThreadBubbleModel(F.message(2, .supervisor, "plain").with(started: F.liveStart)).started == nil)
        #expect(IdeaCardModel(F.ideas[0].with(started: F.liveStart)).started == F.liveStart)
    }
}

/// Every start state of the idea cards and the thread's proposals, dark and light.
@MainActor
@Suite(.serialized, .snapshots(record: .missing))
struct ProposalStartSnapshotTests {
    typealias F = ProjectFixtures

    @Test func startedRunningEndedAndStartableCards() {
        let model = Models.projectPage(state: F.state(ideas: F.startedIdeas, thread: F.startedThread))
        assertAppearances(of: ProjectPageSnapshotTests.window(model), size: SnapshotSize.window, named: "project-proposal-starts")
    }

    /// The thread's "Proposed session" cards: running, ended, startable.
    @Test func startedRunningEndedAndStartableProposals() {
        let model = Models.projectPage(state: F.state(ideas: [], thread: F.startedThread))
        assertAppearances(of: ProjectPageSnapshotTests.window(model), size: SnapshotSize.window, named: "project-thread-starts")
    }
}
