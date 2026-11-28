import AppKit
import MCProtocol
import SnapshotTesting
import SwiftUI
import Testing
@testable import MCUI

/// W7: the session view in the window, dark and light, in each of its states.
@MainActor
@Suite(.snapshots(record: .missing))
struct SessionViewSnapshotTests {
    static let studio = HostAddress("studio.local")

    /// `withPlan`'s newest plan, then the `toolHeavy` turn: a plan, tools and two replies,
    /// short enough to show whole (offscreen rendering does not apply the bottom anchor).
    static let planAndTools: [TimelineItem] = TimelineFixtures.withPlan.filter { $0.id == "p-2" }
        + TimelineFixtures.toolHeavy

    /// The typical model with `id` open in the Sessions area, its timeline answered with
    /// `items` (nil: no answer yet).
    static func open(_ id: String, items: [TimelineItem]?, connection: ConnectionState = .connected) -> AppModel {
        let model = Models.typical(connection: connection)
        model.show(.sessions)
        model.select(session: id)
        if let items {
            model.apply(.timeline(sessionId: id, items: items, reset: true))
        }
        return model
    }

    static func window(_ model: AppModel) -> RootView {
        RootView(model: model, terminalHost: studio)
    }

    @Test func conversationWithPlanToolsAndApproval() {
        let model = Self.open("s-7f3a", items: Self.planAndTools)
        model.composerDraft = "Also check /blog"
        assertAppearances(of: Self.window(model), size: SnapshotSize.window, named: "session-conversation")
    }

    /// The Now card's caption and the composer's chips name the model and the context use
    /// once the agent's status line has reported them.
    @Test func conversationWithModelAndContext() throws {
        let model = Self.open("s-7f3a", items: Self.planAndTools)
        let session = try #require(model.sessions.first { $0.id == "s-7f3a" })
        let reported = session.with(model: "Opus 5.5", contextUsedPercent: 42, costUSD: 1.25)
        model.apply(.event(seq: 60, .sessionUpdated(reported)))
        assertAppearances(of: Self.window(model), size: SnapshotSize.window, named: "session-model-context")
    }

    /// A Codex session before its first hook: no conversation yet, and the terminal offered.
    @Test func sessionThatNeedsItsTerminal() throws {
        let model = Self.open("s-9b10", items: nil)
        let session = try #require(model.sessions.first { $0.id == "s-9b10" })
        model.apply(.event(seq: 60, .sessionUpdated(session.with(needsTerminal: true))))
        model.apply(.error("timeline not available"))
        assertAppearances(of: Self.window(model), size: SnapshotSize.window, named: "session-needs-terminal")
    }

    @Test func conversationLoading() {
        let model = Self.open("s-9b10", items: nil)
        assertAppearances(of: Self.window(model), size: SnapshotSize.window, named: "session-loading")
    }

    @Test func conversationEmpty() {
        let model = Self.open("s-9b10", items: [])
        assertAppearances(of: Self.window(model), size: SnapshotSize.window, named: "session-empty")
    }

    @Test func conversationUnavailable() {
        let model = Self.open("s-e5d2", items: nil)
        model.apply(.error("timeline not available"))
        assertAppearances(of: Self.window(model), size: SnapshotSize.window, named: "session-unavailable")
    }

    @Test func conversationEnded() {
        let model = Self.open("s-9b10", items: TimelineFixtures.toolHeavy)
        model.apply(.event(seq: 50, .sessionRemoved(id: "s-9b10")))
        assertAppearances(of: Self.window(model), size: SnapshotSize.window, named: "session-ended")
    }

    @Test func conversationEndedEmpty() {
        let model = Self.open("s-9b10", items: [])
        model.apply(.event(seq: 50, .sessionRemoved(id: "s-9b10")))
        assertAppearances(of: Self.window(model), size: SnapshotSize.window, named: "session-ended-empty")
    }

    @Test func terminalPane() {
        let model = Self.open("s-7f3a", items: Self.planAndTools)
        model.sessionPane = .terminal
        assertAppearances(of: Self.window(model), size: SnapshotSize.window, named: "session-terminal")
    }

    @Test func turnCursorAndListShown() {
        let model = Self.open("s-7f3a", items: TimelineFixtures.withPlan)
        #expect(model.perform(.movePrevious))
        model.showSessionList()
        assertAppearances(of: Self.window(model), size: SnapshotSize.window, named: "session-with-list")
    }
}
