import MCProtocol
import SwiftUI

/// Retiring a saved note, or replacing its text (spec §9): the note as saved beside what would
/// replace it, and the Supervisor's reason as its opinion. A note this client does not hold
/// (another project's, from the panel) is not shown, so it cannot be retired from here.
struct RetireNoteCard: View {
    let model: AppModel
    let record: SupervisorProposal?
    let retire: RetireNoteCardModel
    let surface: CardSurface

    private var gate: FullTextGate? {
        retire.replacement.map { text in
            let id = record?.id ?? UUID()
            return FullTextGate.opened(text, openedText: model.isOpened(id) ? text : nil, intact: retire.intact)
        }
    }

    var body: some View {
        AssistantCardFrame(model: model, record: record, surface: surface) {
            HStack(spacing: Metrics.xs + 2) {
                Chip(
                    text: retire.replacement == nil ? "Retire a note" : "Replace a note", tone: .accent,
                    symbol: "note.text.badge.plus")
                if retire.isGlobal {
                    Chip(text: "Global", tone: .neutral, symbol: "globe")
                }
            }
            SupervisorOpinion(reason: retire.reason)
            HStack(alignment: .top, spacing: Metrics.sm) {
                column(title: "Saved", text: retire.oldText ?? Self.unknownNote, struck: retire.replacement == nil)
                if let gate {
                    VStack(alignment: .leading, spacing: Metrics.xs) {
                        SectionLabel(title: "New")
                        ExpandableText(gate: gate, help: "The note's new text, as later runs would read it", expand: expand)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            AssistantCardFooter(
                model: model, record: record, surface: surface, title: retire.actionTitle, symbol: "arrow.triangle.2.circlepath",
                enabled: record.map { model.canAct(.retire(retire), id: $0.id) } ?? false,
                doneText: retire.replacement == nil ? "Retired" : "Replaced")
        }
    }

    private func column(title: String, text: String, struck: Bool) -> some View {
        VStack(alignment: .leading, spacing: Metrics.xs) {
            SectionLabel(title: title)
            Text(verbatim: text)
                .font(Font(CardTextLayout.font))
                .strikethrough(struck && retire.oldText != nil)
                .foregroundStyle(retire.oldText == nil ? Palette.textTertiary : Palette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(Metrics.sm + 2)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Palette.well, in: RoundedRectangle(cornerRadius: Metrics.wellRadius, style: .continuous))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    static let unknownNote = "This note is not shown here. Open its project to retire it."

    func expand() {
        record.map { model.openPayload($0.id) }
    }
}
