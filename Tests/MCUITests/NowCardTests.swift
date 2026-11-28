import AppKit
import MCProtocol
import SnapshotTesting
import SwiftUI
import Testing
@testable import MCUI

/// Session rows and plans for the Now card and the rail.
enum NowFixtures {
    static func row(
        _ id: String,
        project: String,
        status: SessionStatus,
        agent: AgentKind = .claude,
        task: String? = nil
    ) -> SessionRowModel {
        SessionRowModel(Fixtures.session(id, project: project, status: status, age: 30, task: task, agent: agent))
    }

    /// Two of four steps done, the third active.
    static let midway = NowModel(plan: TimelineFixtures.planSteps.enumerated().map { index, title in
        PlanStep(title: title, state: index < 2 ? .done : (index == 2 ? .active : .pending))
    })

    static let longTitles = NowModel(plan: [
        PlanStep(title: "Scan every staging route with Unlighthouse on mobile and desktop", state: .done),
        PlanStep(
            title: "Rewrite the hero image loading on the gallery, pricing and blog pages so nothing below the fold loads eagerly",
            state: .active
        ),
        PlanStep(title: "Group the remaining findings by route type and owner", state: .pending),
        PlanStep(title: "Re-scan, compare with last week's numbers and write the report", state: .pending),
        PlanStep(title: "Open a pull request", state: .pending),
    ])

    static let noPlan = NowModel(plan: nil)

    static let shortSteps = NowModel(plan: [
        PlanStep(title: "Build", state: .done),
        PlanStep(title: "Crawl routes · 23 of 40", state: .active),
        PlanStep(title: "Group", state: .pending),
        PlanStep(title: "Report", state: .pending),
    ])
}

@MainActor
@Suite(.serialized, .snapshots(record: .missing))
struct NowCardTests {
    // MARK: Text

    @Test func theTitleIsTheActiveStepElseAStatusSentence() {
        #expect(NowCard.title(now: NowFixtures.midway, status: .working) == "Fix layout shifts on /pricing")
        #expect(NowCard.title(now: NowFixtures.noPlan, status: .working) == "Working…")
        let allDone = NowModel(plan: [PlanStep(title: "Build", state: .done)])
        #expect(NowCard.title(now: allDone, status: .idle) == "Idle")
    }

    @Test func everyStatusHasASentenceAndASymbol() {
        let expected: [(SessionStatus, String, String)] = [
            (.working, "Working…", "waveform"),
            (.waitingOnMe, "Waiting on you", "hand.raised.fill"),
            (.idle, "Idle", "pause.fill"),
            (.done, "Ended", "checkmark"),
            (.errored, "Stopped with an error", "exclamationmark"),
            (.unknown, "Status unknown", "questionmark"),
        ]
        for (status, sentence, symbol) in expected {
            #expect(NowCard.sentence(for: status) == sentence)
            #expect(StatusMedallion.symbol(for: status) == symbol)
        }
    }

    @Test func theCaptionNamesProjectAgentAndWhatIsKnown() {
        #expect(NowCard.caption(project: "atelier", agent: .claude, modelName: nil, contextUsed: nil)
            == "Now · atelier · Claude")
        #expect(NowCard.caption(project: "", agent: .codex, modelName: "gpt-5", contextUsed: 0.424)
            == "Now · Codex · gpt-5 · 42% context")
        #expect(NowCard.caption(project: "p", agent: .unknown, modelName: "", contextUsed: 7)
            == "Now · p · Agent · 100% context")
        #expect(NowCard.caption(project: "p", agent: .claude, modelName: nil, contextUsed: -1)
            == "Now · p · Claude · 0% context")
    }

    @Test func stepChipsMarkTheirStateBesidesColour() {
        #expect(NowStepChip.style(for: .done) == NowStepChip.Style(
            symbol: "checkmark", symbolSize: 9, foreground: Palette.success, background: Palette.successSoft, weight: .medium
        ))
        #expect(NowStepChip.style(for: .active).symbol == "circle.fill")
        #expect(NowStepChip.style(for: .active).background == Palette.accentSoft)
        #expect(NowStepChip.style(for: .pending).symbol == nil)
        #expect(NowStepChip.style(for: .pending).foreground == Palette.textTertiary)
        #expect(NowStepChip.style(for: .pending).background == Palette.neutralSoft)
        #expect(NowStepChip.accessibilityLabel(for: PlanStep(title: "Build", state: .done)) == "Build, done")
        #expect(NowStepChip.accessibilityLabel(for: PlanStep(title: "Crawl", state: .active)) == "Crawl, in progress")
        #expect(NowStepChip.accessibilityLabel(for: PlanStep(title: "Report", state: .pending)) == "Report, pending")
    }

    @Test func theInterruptButtonCallsBack() {
        var calls = 0
        let card = NowCard(
            now: NowFixtures.midway,
            session: NowFixtures.row("s-7f3a", project: "atelier", status: .working),
            canInterrupt: true,
            onInterrupt: { calls += 1 }
        )
        card.interrupt()
        #expect(calls == 1)
    }

    // MARK: Ring

    @Test func theRingFractionIsClamped() {
        #expect(ProgressRing.fraction(done: 2, total: 4) == 0.5)
        #expect(ProgressRing.fraction(done: 0, total: 0) == 0)
        #expect(ProgressRing.fraction(done: 9, total: 4) == 1)
        #expect(ProgressRing.fraction(done: -1, total: 4) == 0)
    }

    @Test func theRingSpeaksItsSteps() {
        #expect(ProgressRing.valueText(done: 2, total: 4) == "2 of 4 steps")
        #expect(ProgressRing.valueText(done: 1, total: 1) == "1 of 1 step")
        #expect(ProgressRing.valueText(done: 5, total: -2) == "0 of 0 steps")
        #expect(ProgressRing.centerText(done: 2, total: 4) == "2/4")
        #expect(ProgressRing.centerText(done: 7, total: 4) == "4/4")
    }

    @Test func theRingSnapsUnderReduceMotion() {
        #expect(ProgressRing.animation(reduceMotion: true) == nil)
        #expect(ProgressRing.animation(reduceMotion: false) == Motion.card)
    }

    // MARK: Flow

    @Test func chipsWrapAndNarrowToTheLine() {
        let sizes = [CGSize(width: 60, height: 20), CGSize(width: 50, height: 24), CGSize(width: 300, height: 20)]
        let frames = ChipFlow.frames(sizes: sizes, width: 120, spacing: 6)
        #expect(frames == [
            CGRect(x: 0, y: 0, width: 60, height: 20),
            CGRect(x: 66, y: 0, width: 50, height: 24),
            CGRect(x: 0, y: 30, width: 120, height: 20),
        ])
        #expect(ChipFlow.bounds(of: frames) == CGSize(width: 120, height: 50))
        #expect(ChipFlow.bounds(of: []) == .zero)
    }

    // MARK: Snapshots

    static let size = CGSize(width: 860, height: 120)
    static let stackedSize = CGSize(width: 640, height: 200)
    static let midwaySize = CGSize(width: 860, height: 160)
    static let wideSize = CGSize(width: 1000, height: 120)

    func card(_ now: NowModel, _ row: SessionRowModel, width: CGFloat) -> some View {
        NowCard(now: now, session: row, canInterrupt: row.canInterrupt, onInterrupt: {})
            .frame(width: width - 2 * Metrics.lg)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Palette.canvas)
    }

    @Test func planMidway() {
        let row = NowFixtures.row("s-7f3a", project: "atelier", status: .working)
        assertAppearances(
            of: card(NowFixtures.midway, row, width: Self.midwaySize.width),
            size: Self.midwaySize,
            named: "midway"
        )
    }

    /// Short step titles fit beside the title on one line.
    @Test func shortStepsOneRow() {
        let row = NowFixtures.row("s-7f3a", project: "atelierhlavina", status: .working)
        assertAppearances(of: card(NowFixtures.shortSteps, row, width: Self.wideSize.width), size: Self.wideSize, named: "oneRow")
    }

    @Test func noPlanClaudeWorking() {
        let row = NowFixtures.row("s-7f3a", project: "atelier", status: .working)
        assertAppearances(of: card(NowFixtures.noPlan, row, width: Self.size.width), size: Self.size, named: "claudeWorking")
    }

    @Test func noPlanCodexWaiting() {
        let row = NowFixtures.row("s-21c9", project: "mission-control", status: .waitingOnMe, agent: .codex)
        assertAppearances(of: card(NowFixtures.noPlan, row, width: Self.size.width), size: Self.size, named: "codexWaiting")
    }

    @Test func noPlanEndedCannotInterrupt() {
        let row = NowFixtures.row("s-9b2e", project: "atelier", status: .done)
        assertAppearances(of: card(NowFixtures.noPlan, row, width: Self.size.width), size: Self.size, named: "ended")
    }

    @Test func longTitlesStack() {
        let row = NowFixtures.row("s-7f3a", project: "atelierhlavina-storefront", status: .working)
        assertAppearances(
            of: card(NowFixtures.longTitles, row, width: Self.stackedSize.width),
            size: Self.stackedSize,
            named: "longTitles"
        )
    }
}
