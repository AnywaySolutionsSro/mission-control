import AppKit
import MCProtocol
import SnapshotTesting
import SwiftUI
import Testing
@testable import MCUI

enum BackgroundFixtures {
    static let watch = BackgroundTaskInfo(
        id: "bixb61na7", kind: .shell,
        summary: "gh run watch 46160570800 --exit-status --interval 60 > /dev/null 2>&1; gh run view 46160570800")
    static let dev = BackgroundTaskInfo(id: "b2", kind: .shell, summary: "npm run dev")
    static let review = BackgroundTaskInfo(id: "a36171", kind: .agent, summary: "Fable review of design")

    static func row(_ status: SessionStatus = .idle, tasks: [BackgroundTaskInfo]?, agent: AgentKind = .claude) -> SessionRowModel {
        SessionRowModel(Fixtures.session("s-7f3a", project: "atelier", status: status, age: 30, task: nil, agent: agent)
            .with(backgroundTasks: tasks))
    }
}

@MainActor
@Suite(.serialized, .snapshots(record: .missing))
struct BackgroundWorkTests {
    typealias F = BackgroundFixtures

    // MARK: Model

    @Test func theRowKeepsSanitizedSummaries() {
        let hostile = BackgroundTaskInfo(id: "b1", kind: .shell, summary: "echo \u{1B}]0;pwned\u{07}hi\nthere")
        let row = F.row(tasks: [hostile, F.review])
        #expect(row.backgroundTasks.map(\.summary) == ["echo hi there", "Fable review of design"])
        #expect(row.backgroundTasks.map(\.kind) == [.shell, .agent])
        #expect(row.showsBackground)
        #expect(F.row(tasks: nil).backgroundTasks.isEmpty)
        #expect(!F.row(tasks: nil).showsBackground)
    }

    @Test func onlyAnIdleSessionShowsItsBackgroundWork() {
        #expect(!F.row(.working, tasks: [F.watch]).showsBackground)
        #expect(!F.row(.waitingOnMe, tasks: [F.watch]).showsBackground)
        #expect(!F.row(.done, tasks: [F.watch]).showsBackground)
    }

    @Test func theChipHasANeutralBackgroundVariant() {
        #expect(StatusChip.style(for: .idle, background: 1) == (label: "1 in background", tone: .neutral, symbol: "ellipsis"))
        #expect(StatusChip.style(for: .idle, background: 3).label == "3 in background")
        #expect(StatusChip.style(for: .idle, background: 0) == StatusChip.style(for: .idle))
        #expect(StatusChip.style(for: .working, background: 2) == StatusChip.style(for: .working))
        #expect(StatusChip(row: F.row(tasks: [F.watch])).background == 1)
        #expect(StatusChip(row: F.row(.working, tasks: [F.watch])).background == 0)
    }

    @Test func theRailTooltipSaysSo() {
        #expect(SessionRailTile.tooltip(for: F.row(tasks: [F.watch])) == "atelier-7f3a · Claude · 1 in background")
    }

    @Test func theNowCardSaysWhatRunsAndThatClaudeContinues() {
        #expect(BackgroundWorkView.title(kinds: [.shell]) == "Idle · 1 background shell running")
        #expect(BackgroundWorkView.title(kinds: [.shell, .shell]) == "Idle · 2 background shells running")
        #expect(BackgroundWorkView.title(kinds: [.agent]) == "Idle · 1 background agent running")
        #expect(BackgroundWorkView.title(kinds: [.agent, .agent]) == "Idle · 2 background agents running")
        #expect(BackgroundWorkView.title(kinds: [.shell, .agent, .unknown]) == "Idle · 3 background tasks running")
        #expect(BackgroundWorkView.note(agent: .claude, count: 1) == "Claude continues when it finishes")
        #expect(BackgroundWorkView.note(agent: .claude, count: 2) == "Claude continues when they finish")
        #expect(BackgroundWorkView.note(agent: .unknown, count: 1) == "Agent continues when it finishes")
        #expect(BackgroundWorkView.toggleLabel(expanded: false) == "Show")
        #expect(BackgroundWorkView.toggleLabel(expanded: true) == "Hide")
        #expect(BackgroundWorkView.symbol(for: .shell) == "terminal")
        #expect(BackgroundWorkView.symbol(for: .agent) == "person.2")
        #expect(BackgroundWorkView.symbol(for: .unknown) == "gearshape")
        let row = F.row(tasks: [F.watch])
        #expect(NowCard.title(now: NowFixtures.noPlan, session: row) == "Idle · 1 background shell running")
        #expect(NowCard.title(now: NowFixtures.noPlan, session: F.row(tasks: nil)) == "Idle")
    }

    @Test func aBackgroundSessionIsNeverInNeedsYou() {
        let signals = AttentionSignals()
        let idle = Fixtures.session("s-1", project: "p", status: .idle, age: 30, task: nil)
        #expect(AttentionDerivation.kind(of: idle, now: Date(), stuckAfter: 60, signals: signals) == .finished)
        let busy = idle.with(backgroundTasks: [F.watch])
        #expect(AttentionDerivation.kind(of: busy, now: Date(), stuckAfter: 60, signals: signals) == nil)
    }

    @Test func theToggleCallsBack() {
        var calls = 0
        let view = BackgroundWorkView(
            tasks: F.row(tasks: [F.watch]).backgroundTasks, agent: .claude, isExpanded: false, onToggle: { calls += 1 })
        view.toggle()
        #expect(calls == 1)
    }

    @Test func theCardTogglesItsList() {
        let card = NowCard(now: NowFixtures.noPlan, session: F.row(tasks: [F.watch]), canInterrupt: false, onInterrupt: {})
        card.toggleBackground()
    }

    @Test func anActiveStepStaysTheTitle() {
        #expect(NowCard.title(now: NowFixtures.midway, session: F.row(tasks: [F.watch])) == "Fix layout shifts on /pricing")
    }

    // MARK: Snapshots

    static let size = CGSize(width: 860, height: 150)
    static let expandedSize = CGSize(width: 860, height: 230)

    func card(_ row: SessionRowModel, expanded: Bool, width: CGFloat) -> some View {
        NowCard(now: NowFixtures.noPlan, session: row, canInterrupt: row.canInterrupt, onInterrupt: {}, backgroundExpanded: expanded)
            .frame(width: width - 2 * Metrics.lg)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Palette.canvas)
    }

    @Test func nowCardIdleWithAShell() {
        let row = F.row(tasks: [F.watch])
        assertAppearances(of: card(row, expanded: false, width: Self.size.width), size: Self.size, named: "oneShell")
    }

    @Test func nowCardExpandedLists() {
        let row = F.row(tasks: [F.watch, F.dev, F.review])
        assertAppearances(
            of: card(row, expanded: true, width: Self.expandedSize.width), size: Self.expandedSize, named: "expanded")
    }

    @Test func chips() {
        let view = HStack(spacing: Metrics.md) {
            StatusChip(row: F.row(tasks: [F.watch]))
            StatusChip(row: F.row(tasks: [F.watch, F.review]))
            StatusChip(row: F.row(tasks: nil))
            StatusChip(row: F.row(.waitingOnMe, tasks: nil))
        }
        .padding(Metrics.lg)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Palette.canvas)
        assertAppearances(of: view, size: CGSize(width: 520, height: 60), named: "chips")
    }
}
