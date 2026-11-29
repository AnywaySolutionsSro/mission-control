import AppKit
import MCProtocol
import SnapshotTesting
import SwiftUI
import Testing
@testable import MCUI

/// Every view in dark and light, with empty, typical and hostile data.
@MainActor
@Suite(.snapshots(record: .missing))
struct ViewSnapshotTests {
    static let studio = HostAddress("studio.local")

    /// The window with the sidebar pinned open, so the full sidebar shows.
    static func pinned(_ model: AppModel, _ host: HostAddress?) -> RootView {
        RootView(model: model, terminalHost: host, sidebar: SidebarLayout(isPinned: true))
    }

    // MARK: Root, sidebar rail

    @Test func inboxCompactRail() {
        let model = Models.typical()
        assertAppearances(of: RootView(model: model, terminalHost: Self.studio), size: SnapshotSize.window, named: "inbox-rail")
    }

    @Test func sessionsCompactRail() {
        let model = Models.typical(connection: .reconnecting(attempt: 2))
        model.show(.sessions)
        model.select(session: "s-9b10")
        assertAppearances(of: RootView(model: model, terminalHost: nil), size: SnapshotSize.window, named: "sessions-rail")
    }

    /// Hovered, the sidebar opens over the content (which keeps the rail's layout).
    @Test func inboxHoverExpandedOverlay() async {
        let model = Models.typical()
        let sidebar = SidebarLayout(delays: .init(enter: .zero, exit: .zero), sleep: { _ in })
        sidebar.setPointerInside(true)
        await sidebar.pendingHover?.value
        assertAppearances(
            of: RootView(model: model, terminalHost: Self.studio, sidebar: sidebar),
            size: SnapshotSize.window,
            named: "inbox-hover"
        )
    }

    // MARK: Root, inbox

    @Test func inboxTypical() {
        let model = Models.typical()
        assertAppearances(of: Self.pinned(model, Self.studio), size: SnapshotSize.window, named: "inbox")
    }

    @Test func inboxEmpty() {
        let model = Models.empty()
        assertAppearances(of: Self.pinned(model, nil), size: SnapshotSize.window, named: "inbox-empty")
    }

    @Test func inboxHostile() {
        let model = Models.hostile()
        assertAppearances(of: Self.pinned(model, Self.studio), size: SnapshotSize.window, named: "inbox-hostile")
    }

    @Test func inboxNoMatchesWhileReconnecting() {
        let model = Models.typical(connection: .reconnecting(attempt: 3))
        model.query = "nothing-matches-this"
        assertAppearances(of: Self.pinned(model, Self.studio), size: SnapshotSize.window, named: "inbox-no-matches")
    }

    @Test func inboxConflictToast() {
        let model = Models.typical()
        model.approveSelected()
        model.apply(.event(seq: 30, .decisionResolved(Fixtures.resolved(Fixtures.decisions[0], .denied))))
        assertAppearances(of: Self.pinned(model, Self.studio), size: SnapshotSize.window, named: "inbox-toast")
    }

    // MARK: Root, other areas

    /// The open session shows its conversation (W7), fed through the store.
    @Test func sessionsWithLiveView() {
        let model = Models.typical()
        model.show(.sessions)
        model.select(session: "s-9b10")
        model.apply(.timeline(sessionId: "s-9b10", items: TimelineFixtures.toolHeavy, reset: true))
        assertAppearances(of: Self.pinned(model, Self.studio), size: SnapshotSize.window, named: "sessions")
    }

    @Test func sessionsConfirmingEnd() {
        let model = Models.typical()
        model.show(.sessions)
        model.select(session: "s-9b10")
        model.apply(.timeline(sessionId: "s-9b10", items: TimelineFixtures.withPlan, reset: true))
        model.requestEndSelected()
        assertAppearances(of: RootView(model: model, terminalHost: Self.studio), size: SnapshotSize.window, named: "sessions-ending")
    }

    @Test func inboxReplyingWithATasklessSession() {
        let model = Models.typical()
        let quiet = SessionInfo(id: "s-q", name: "notes-0001", projectPath: "/p/notes", status: .done, lastActivity: Fixtures.ago(1), task: nil)
        model.apply(.event(seq: 40, .sessionUpdated(quiet)))
        model.beginReply()
        model.replyDraft = "Use a feature branch"
        assertAppearances(of: Self.pinned(model, Self.studio), size: SnapshotSize.window, named: "inbox-replying")
    }

    @Test func sessionsUnsafeNameAndNoTask() {
        let model = Models.empty()
        let odd = SessionInfo(id: "s-x", name: "Bad Name;", projectPath: "/p/odd", status: .idle, lastActivity: Fixtures.ago(30), task: nil)
        model.apply(.event(seq: 2, .sessionUpdated(odd)))
        model.show(.sessions)
        model.select(session: "s-x")
        model.sessionPane = .terminal
        assertAppearances(of: Self.pinned(model, nil), size: SnapshotSize.window, named: "sessions-unsafe")
    }

    @Test func sessionsNothingSelected() {
        let model = Models.typical(connection: .connecting)
        model.show(.sessions)
        assertAppearances(of: Self.pinned(model, nil), size: SnapshotSize.window, named: "sessions-unselected")
    }

    @Test func sessionsEmptyAndNoMatches() {
        let empty = Models.empty()
        empty.show(.sessions)
        assertAppearances(of: Self.pinned(empty, nil), size: SnapshotSize.window, named: "sessions-empty")
        let filtered = Models.typical()
        filtered.show(.sessions)
        filtered.query = "zzz"
        assertAppearances(of: Self.pinned(filtered, nil), size: SnapshotSize.window, named: "sessions-no-matches")
    }

    @Test func decidedFeed() {
        let model = Models.typical()
        model.show(.decided)
        assertAppearances(of: Self.pinned(model, Self.studio), size: SnapshotSize.window, named: "decided")
        let empty = Models.empty()
        empty.show(.decided)
        assertAppearances(of: Self.pinned(empty, nil), size: SnapshotSize.window, named: "decided-empty")
    }

    @Test func newSessionComposer() {
        let model = Models.typical()
        model.beginNewSession()
        model.newSessionPrompt = "Polish the gallery grid spacing"
        assertAppearances(of: Self.pinned(model, Self.studio), size: SnapshotSize.window, named: "new-session")
        let loading = Models.empty()
        loading.beginNewSession()
        assertAppearances(of: Self.pinned(loading, nil), size: SnapshotSize.window, named: "new-session-loading")
    }

    // MARK: Components

    @Test func decisionCardReplying() {
        let model = Models.typical()
        model.beginReply()
        model.replyDraft = "Push to a feature branch and open a PR instead"
        let card = model.cards[0]
        let view = Canvas {
            DecisionCard(model: model, card: card, isSelected: true, isReplying: true, canDecide: true)
        }
        assertAppearances(of: view, size: SnapshotSize.card, named: "card-replying")
    }

    @Test func decisionCardHostileUnselected() {
        let model = Models.hostile()
        let card = model.cards[1]
        let view = Canvas {
            DecisionCard(model: model, card: card, isSelected: false, isReplying: false, canDecide: true)
        }
        assertAppearances(of: view, size: CGSize(width: 860, height: 420), named: "card-hostile")
    }

    /// F1: a cut command offers "Open full command" instead of Approve, then shows every line.
    @Test func decisionCardFullCommand() {
        let command = "npm test # " + String(repeating: "padding ", count: 70) + "\nrm -rf ~/x"
        let record = Fixtures.decision(5, session: "s-7f3a", headline: "atelier · Bash: npm test", detail: command, age: 30)
        let model = Models.typical()
        model.apply(.event(seq: 30, .decisionCreated(record)))
        let card = model.cards.first { $0.id == record.id }!
        let closed = Canvas {
            DecisionCard(model: model, card: card, isSelected: true, isReplying: false, canDecide: true)
        }
        assertAppearances(of: closed, size: SnapshotSize.card, named: "card-open-full")
        model.openFullDetail(id: card.id)
        let opened = Canvas {
            DecisionCard(model: model, card: card, isSelected: true, isReplying: false, canDecide: true)
        }
        assertAppearances(of: opened, size: CGSize(width: 860, height: 520), named: "card-full-command")
    }

    /// What changes how a command runs is drawn as chips under the well, not as command text.
    @Test func decisionCardWithNotes() {
        let base = Fixtures.decision(7, session: "s-7f3a", headline: "atelier · Bash: npm test", detail: "npm test  · in background", age: 30)
        let record = DecisionRecord(
            id: base.id, sessionId: base.sessionId, requestId: base.requestId, toolName: base.toolName,
            headline: base.headline, detail: base.detail, status: .pending, decidedBy: nil, reason: nil,
            createdAt: base.createdAt, decidedAt: nil, ruleReason: "asks to run outside the sandbox",
            notes: ["timeout 600 s", "sandbox disabled"]
        )
        let model = Models.typical()
        model.apply(.event(seq: 30, .decisionCreated(record)))
        let card = model.cards.first { $0.id == record.id }!
        let view = Canvas {
            DecisionCard(model: model, card: card, isSelected: true, isReplying: false, canDecide: true)
        }
        assertAppearances(of: view, size: SnapshotSize.card, named: "card-notes")
    }

    @Test func decisionCardCutByTheHost() {
        let base = Fixtures.decision(6, session: "s-7f3a", headline: "atelier · Bash: make", detail: "(detail too large)", age: 30)
        let record = DecisionRecord(
            id: base.id, sessionId: base.sessionId, requestId: base.requestId, toolName: base.toolName,
            headline: base.headline, detail: base.detail, status: .pending, decidedBy: nil, reason: nil,
            createdAt: base.createdAt, decidedAt: nil, ruleReason: "not covered by rules", detailTruncated: true
        )
        let model = Models.typical()
        model.apply(.event(seq: 30, .decisionCreated(record)))
        let card = model.cards.first { $0.id == record.id }!
        let view = Canvas {
            DecisionCard(model: model, card: card, isSelected: true, isReplying: false, canDecide: true)
        }
        assertAppearances(of: view, size: SnapshotSize.card, named: "card-host-cut")
    }

    @Test func menuBar() {
        let model = Models.typical()
        assertAppearances(of: Canvas(alignment: .top) { MenuBarView(model: model, onOpen: {}) }, size: SnapshotSize.menuBar, named: "menubar")
        let empty = Models.empty()
        assertAppearances(of: Canvas(alignment: .top) { MenuBarView(model: empty, onOpen: {}) }, size: SnapshotSize.menuBar, named: "menubar-empty")
    }

    @Test func menuBarHostileAndOffline() {
        let model = Models.hostile()
        model.apply(.reconnecting(attempt: 1))
        assertAppearances(of: Canvas(alignment: .top) { MenuBarView(model: model, onOpen: {}) }, size: SnapshotSize.menuBar, named: "menubar-hostile")
    }

    @Test func decisionCardOffline() {
        let model = Models.typical(connection: .failed("ssh: connect timed out"))
        let view = Canvas {
            DecisionCard(model: model, card: model.cards[0], isSelected: true, isReplying: false, canDecide: model.canDecide)
        }
        assertAppearances(of: view, size: SnapshotSize.card, named: "card-offline")
    }

    @Test func statusChips() {
        let view = Canvas {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    ForEach([SessionStatus.waitingOnMe, .working, .idle, .done, .errored, .unknown], id: \.self) { status in
                        StatusChip(status: status)
                    }
                }
                HStack {
                    ConnectionView(state: .connecting, hostLabel: "studio.local")
                    ConnectionView(state: .failed("timeout"), hostLabel: "studio.local")
                }
            }
        }
        assertAppearances(of: view, size: SnapshotSize.gallery, named: "chips")
    }
}
