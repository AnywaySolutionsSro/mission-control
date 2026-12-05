import AppKit
import MCProtocol
import SnapshotTesting
import SwiftUI
import Testing
@testable import MCUI

/// SES2: a put-away notice returns with its problem; the narrow inspector never covers the
/// approvals or the composer; the folded header lists running agents; plan steps keep ids.
@MainActor
@Suite(.snapshots(record: .missing))
struct SessionNoticeFollowUpTests {
    static let id = "s-7f3a"

    static func lifecycle(crashed: Bool) -> SessionLifecycleState {
        SessionLifecycleState(
            sessionId: id, needsLogin: false, model: nil, effort: nil, restartAvailable: false, busy: false, paused: nil,
            crashed: crashed)
    }

    /// The typical model with `id` open, its status `status`.
    static func model(status: SessionStatus) throws -> AppModel {
        let model = Models.typical()
        model.show(.sessions)
        model.select(session: id)
        try setStatus(model, status, seq: 50)
        return model
    }

    static func setStatus(_ model: AppModel, _ status: SessionStatus, seq: Int64) throws {
        let session = try #require(model.sessions.first { $0.id == id })
        model.apply(.event(seq: seq, .sessionUpdated(session.with(status: status, lastActivity: Fixtures.now))))
    }

    @Test func aDismissedCrashComesBackWhenTheAgentCrashesAgain() throws {
        let model = try Self.model(status: .errored)
        model.apply(.sessionLifecycle(Self.lifecycle(crashed: true)))
        #expect(model.notices(for: Self.id) == [.crashed])
        model.dismissNotice(.crashed, sessionId: Self.id)
        #expect(model.notices(for: Self.id).isEmpty)
        // Still crashed: another message keeps it put away.
        model.apply(.sessionLifecycle(Self.lifecycle(crashed: true)))
        #expect(model.notices(for: Self.id).isEmpty)
        // Resumed: the problem clears, and the put-away notice is forgotten.
        model.apply(.sessionLifecycle(Self.lifecycle(crashed: false)))
        try Self.setStatus(model, .working, seq: 51)
        #expect(model.sessionInspector.dismissed(in: Self.id).isEmpty)
        // It crashes again: the notice is back, with Resume.
        try Self.setStatus(model, .errored, seq: 52)
        model.apply(.sessionLifecycle(Self.lifecycle(crashed: true)))
        #expect(model.notices(for: Self.id) == [.crashed])
        let actions = SessionBannerActions(openInTerminal: {}, signIn: {}, openMcp: {}, resume: {})
        #expect(actions.button(for: .crashed)?.title == "Resume")
    }

    @Test func aGoneSessionForgetsWhatWasPutAway() throws {
        let model = try Self.model(status: .errored)
        model.apply(.sessionLifecycle(Self.lifecycle(crashed: true)))
        model.dismissNotice(.crashed, sessionId: Self.id)
        model.apply(.event(seq: 60, .sessionRemoved(id: Self.id)))
        #expect(model.sessionInspector.dismissedNotices.isEmpty)
    }

    /// Checked by eye: on a 1,100 pt window the overlay stops above the pending approval
    /// (Deny, Approve, Reply) and the composer (Send).
    @Test func theNarrowInspectorLeavesTheApprovalAndTheComposerUncovered() throws {
        let model = Models.typical()
        model.show(.sessions)
        model.select(session: Self.id)
        model.apply(.timeline(sessionId: Self.id, items: SessionViewSnapshotTests.planAndTools, reset: true))
        model.sessionResized(to: SessionWidthClass(width: 660, windowWidth: 1_100))
        #expect(model.toggleInspector())
        #expect(!model.sessionDecisions(for: Self.id).isEmpty)
        assertAppearances(
            of: RootView(model: model, terminalHost: SessionViewSnapshotTests.studio),
            size: CGSize(width: 1_100, height: 820), named: "inspector-over-the-list")
    }

    @Test func theFoldedLinesListRunningAgentsWithTheAgentsChips() throws {
        let model = try Self.model(status: .working)
        let row = try #require(model.shownSession)
        let tight = SessionHeader.folded(fit: .minimal, session: row, mode: .rules, branch: nil, runningAgents: 2)
        #expect(tight.contains("2 agents running · ⇧⌘A"))
        #expect(!SessionHeader.folded(fit: .minimal, session: row, mode: .rules, branch: nil).contains { $0.contains("agents") })
        #expect(!SessionHeader.folded(fit: .chips, session: row, mode: .rules, branch: nil, runningAgents: 2).contains { $0.contains("agents") })
        let header = SessionHeader(model: model, session: row, isEnded: false, isLocal: false, fit: .minimal)
        #expect(header.folded().first == "Claude")
    }

    @Test func planStepsKeepTheirIdsAsTheyChange() {
        let before = InspectorPlanSection.keyed([
            PlanStep(title: "Test", state: .active), PlanStep(title: "Build", state: .pending),
            PlanStep(title: "Test", state: .pending),
        ])
        #expect(before.map(\.id) == ["Test", "Build", "Test#2"])
        let after = InspectorPlanSection.keyed([
            PlanStep(title: "Lint", state: .done), PlanStep(title: "Test", state: .done),
            PlanStep(title: "Build", state: .active), PlanStep(title: "Test", state: .pending),
        ])
        #expect(after.map(\.id) == ["Lint", "Test", "Build", "Test#2"])
        #expect(after[1].step.state == .done)
    }
}
