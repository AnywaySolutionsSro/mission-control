import MCProtocol
import SwiftUI

/// A plan the Supervisor drafts for a goal (spec §8.3): the goal, then every step with its
/// workflow and what it waits for; for an existing goal, what each step changes and which steps
/// go. A long plan is drawn collapsed and "Save plan" works only once "Show all" was used.
struct PlanCard: View {
    let model: AppModel
    let record: SupervisorProposal?
    let plan: GoalPlanCardModel
    let surface: CardSurface

    private var opened: Bool {
        record.map { model.isOpened($0.id) } ?? false
    }

    var body: some View {
        AssistantCardFrame(model: model, record: record, surface: surface) {
            HStack(spacing: Metrics.xs + 2) {
                Chip(text: plan.isNewGoal ? "Proposed goal" : "Proposed plan", tone: .accent, symbol: "list.number")
                Text(verbatim: Self.countText(plan))
                    .font(Typography.small)
                    .foregroundStyle(Palette.textTertiary)
            }
            Text(verbatim: plan.goalTitle)
                .font(Typography.bodyEmphasis)
                .foregroundStyle(Palette.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: Metrics.xs + 2) {
                ForEach(plan.shownRows(opened: opened)) { row in
                    PlanStepLine(row: row)
                }
                ForEach(Array(plan.removed.enumerated()), id: \.offset) { _, title in
                    PlanRemovedLine(title: title)
                }
            }
            .padding(Metrics.sm + 2)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Palette.well, in: RoundedRectangle(cornerRadius: Metrics.wellRadius, style: .continuous))
            if plan.needsExpanding, !opened {
                Button(action: expand) {
                    Label(plan.showAllTitle, systemImage: "chevron.down")
                        .font(Typography.small.weight(.semibold))
                }
                .buttonStyle(.plain)
                .foregroundStyle(Palette.accent)
                .help("Show every step. The plan must be read before it can be saved.")
            }
            if !plan.knowsCurrent {
                Label(Self.readingText, systemImage: "hourglass")
                    .font(Typography.small)
                    .foregroundStyle(Palette.textTertiary)
                    .help("Save plan waits until the goal's current plan is shown beside it.")
            }
            if !plan.intact {
                Label(FullTextGate.cappedRefusal, systemImage: "exclamationmark.triangle")
                    .font(Typography.small.weight(.semibold))
                    .foregroundStyle(Palette.danger)
            }
            AssistantCardFooter(
                model: model, record: record, surface: surface, title: "Save plan", symbol: "square.and.arrow.down",
                enabled: record.map { model.canAct(.plan(plan), id: $0.id) } ?? false, doneText: "Saved to the board")
        }
        // A new version of a goal is shown beside the goal's current plan: the board is read
        // while the card is drawn.
        .onAppear { if plan.goalId != nil { model.retainBoard() } }
        .onDisappear { if plan.goalId != nil { model.releaseBoard() } }
    }

    static let readingText = "Reading the goal's current plan, so the changes can be shown…"

    static func countText(_ plan: GoalPlanCardModel) -> String {
        let steps = plan.rows.count == 1 ? "1 step" : "\(plan.rows.count) steps"
        return plan.removed.isEmpty ? steps : steps + " · \(plan.removed.count) removed"
    }

    func expand() {
        record.map { model.openPayload($0.id) }
    }
}

/// One step of a drafted plan: its number, title, workflow, what it waits for, and its change.
struct PlanStepLine: View {
    let row: GoalPlanCardModel.Row

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Metrics.sm) {
            Text(verbatim: "\(row.id)")
                .font(Typography.monoSmall)
                .foregroundStyle(Palette.textTertiary)
                .frame(minWidth: 18, alignment: .trailing)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: row.title)
                    .font(Typography.secondary)
                    .foregroundStyle(Palette.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                if let note = row.note {
                    Text(verbatim: note)
                        .font(Typography.small)
                        .foregroundStyle(Palette.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Text(verbatim: Self.facts(row))
                    .font(Typography.small)
                    .foregroundStyle(Palette.textTertiary)
            }
            Spacer(minLength: 0)
            if let change = Self.change(row.change) {
                Chip(text: change.text, tone: change.tone, symbol: nil)
            }
        }
    }

    static func facts(_ row: GoalPlanCardModel.Row) -> String {
        let after = row.dependsOn.isEmpty ? "" : " · after " + row.dependsOn.map(String.init).joined(separator: ", ")
        return row.workflow.rawValue + after
    }

    static func change(_ change: GoalPlanCardModel.Change?) -> (text: String, tone: ChipTone)? {
        switch change {
        case .added: ("New", .success)
        case .changed: ("Changed", .accent)
        case .moved(let from): ("Was \(from)", .neutral)
        case .kept, nil: nil
        }
    }
}

/// A step of the current plan the draft leaves out.
struct PlanRemovedLine: View {
    let title: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Metrics.sm) {
            Image(systemName: "minus")
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(Palette.danger)
                .frame(minWidth: 18, alignment: .trailing)
            Text(verbatim: title)
                .font(Typography.secondary)
                .strikethrough()
                .foregroundStyle(Palette.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Chip(text: "Removed", tone: .danger, symbol: nil)
        }
    }
}
