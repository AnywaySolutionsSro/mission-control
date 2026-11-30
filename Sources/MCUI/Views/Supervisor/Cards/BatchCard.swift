import MCProtocol
import SwiftUI

/// Two to four sessions for steps of one plan that do not depend on each other (spec §6.2):
/// one row per brief, each with its tick and its own "Show all". "Start selected (n)" starts
/// the ticked rows, each as its own start.
struct BatchCard: View {
    let model: AppModel
    let record: SupervisorProposal?
    let briefs: [BriefCardModel]
    let surface: CardSurface

    private var ticked: [Int] {
        record.map { model.assistantCards.ticked($0.id, count: briefs.count) } ?? []
    }

    var body: some View {
        AssistantCardFrame(model: model, record: record, surface: surface) {
            Chip(text: "Proposed sessions · \(briefs.count)", tone: .accent, symbol: "square.stack")
            ForEach(Array(briefs.enumerated()), id: \.offset) { row, brief in
                BatchRow(model: model, record: record, row: row, brief: brief, isTicked: ticked.contains(row))
            }
            AssistantCardFooter(
                model: model, record: record, surface: surface, title: Self.startTitle(ticked.count), symbol: "play.fill",
                enabled: record.map { model.canAct(.batch(briefs), id: $0.id) } ?? false, doneText: "Started")
        }
    }

    static func startTitle(_ count: Int) -> String {
        "Start selected (\(count))"
    }
}

/// One brief of a batch: its tick, its facts and its prompt.
struct BatchRow: View {
    let model: AppModel
    let record: SupervisorProposal?
    let row: Int
    let brief: BriefCardModel
    let isTicked: Bool

    private var gate: FullTextGate {
        record.map { model.briefGate(brief, id: $0.id, row: row) } ?? FullTextGate(brief.prompt, intact: brief.intact)
    }

    var body: some View {
        HStack(alignment: .top, spacing: Metrics.sm) {
            Button(action: toggle) {
                Image(systemName: isTicked ? "checkmark.square.fill" : "square")
                    .font(.system(size: 14))
                    .foregroundStyle(isTicked ? Palette.accent : Palette.textTertiary)
            }
            .buttonStyle(.plain)
            .disabled(model.availability(of: record) != .ready)
            .accessibilityLabel(isTicked ? "Ticked: will start" : "Not ticked")
            VStack(alignment: .leading, spacing: Metrics.xs + 2) {
                BriefFacts(brief: brief, chip: nil)
                ExpandableText(gate: gate, help: "The prompt this session starts with, as it is sent", expand: expand)
            }
        }
        .padding(.vertical, Metrics.xs)
    }

    func toggle() {
        record.map { model.toggleBatchRow(row, of: $0.id) }
    }

    func expand() {
        record.map { model.openPayload($0.id, row: row) }
    }
}
