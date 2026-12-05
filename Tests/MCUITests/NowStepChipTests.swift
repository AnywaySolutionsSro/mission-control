import AppKit
import MCProtocol
import SnapshotTesting
import SwiftUI
import Testing
@testable import MCUI

/// Session rows and plans for the inspector, the header and the rail.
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

/// The plan's step chips, as the inspector's Plan part draws them (SES1: the Now card is gone).
@MainActor
struct NowStepChipTests {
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
}
