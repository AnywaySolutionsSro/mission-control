import MCProtocol
import SwiftUI

/// One session the Supervisor proposes, in full (spec §6.1): the workflow, how the prompt opens
/// (a command of the agent's catalog, or a plain prompt), the agent, model, effort, mode and
/// where it works, and the whole prompt. "Start session" works once the prompt was shown in
/// full; it starts exactly this brief, with a proof of presence for it from a laptop.
struct BriefCard: View {
    let model: AppModel
    let record: SupervisorProposal?
    let brief: BriefCardModel
    let surface: CardSurface

    private var gate: FullTextGate {
        record.map { model.briefGate(brief, id: $0.id) } ?? FullTextGate(brief.prompt, intact: brief.intact)
    }

    var body: some View {
        AssistantCardFrame(model: model, record: record, surface: surface) {
            BriefFacts(brief: brief, chip: "Proposed session")
            ExpandableText(gate: gate, help: "The prompt the session starts with, as it is sent", expand: expand)
            AssistantCardFooter(
                model: model, record: record, surface: surface, title: "Start session", symbol: "play.fill",
                enabled: record.map { model.canAct(.brief(brief), id: $0.id) } ?? false, doneText: "Started")
            GrantSessionEnd(model: model, record: record)
            if let record, Self.offersEdit(record, in: model) {
                Button(action: edit) {
                    Label("Edit before starting…", systemImage: "pencil")
                        .font(Typography.small.weight(.semibold))
                }
                .buttonStyle(.plain)
                .foregroundStyle(Palette.accent)
                .disabled(!model.canAct(.brief(brief), id: record.id))
                .help("Change the title, prompt, mode or place, then start that")
            }
        }
        .sheet(item: sheet, content: sheetView)
    }

    func sheetView(_ draft: BriefSheetDraft) -> BriefSheet {
        BriefSheet(model: model, draft: draft)
    }

    /// The sheet of this card's record, while it is open.
    var sheet: Binding<BriefSheetDraft?> {
        Binding(
            get: { model.assistantCards.briefSheet.flatMap { $0.proposalId == record?.id ? $0 : nil } },
            set: { if $0 == nil { model.closeBriefSheet() } })
    }

    /// "Edit…" while the card can act, with a host that stores edited briefs.
    static func offersEdit(_ record: SupervisorProposal?, in model: AppModel) -> Bool {
        model.hostServesAssistantEdits && model.availability(of: record) == .ready
    }

    func edit() {
        record.map { model.openBriefSheet($0.id) }
    }

    func expand() {
        record.map { model.openPayload($0.id) }
    }
}

/// A brief's header: its chips (workflow, opening) and title, then the host-checked facts.
struct BriefFacts: View {
    let brief: BriefCardModel
    let chip: String?

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.xs + 2) {
            HStack(spacing: Metrics.xs + 2) {
                if let chip {
                    Chip(text: chip, tone: .accent, symbol: "play.circle")
                }
                Chip(text: brief.brief.workflow.rawValue, tone: .violet, symbol: nil)
                Chip(text: brief.opening, tone: .neutral, symbol: brief.opening == BriefCardModel.plainPrompt ? "text.alignleft" : "command")
            }
            Text(verbatim: brief.title)
                .font(Typography.bodyEmphasis)
                .foregroundStyle(Palette.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
            Text(verbatim: brief.facts.joined(separator: " · "))
                .font(Typography.monoSmall)
                .foregroundStyle(Palette.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
                .help("What the Studio checked: the agent, model and effort from its catalog, the mode and where it works")
        }
    }
}
