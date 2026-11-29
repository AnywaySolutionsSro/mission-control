import SwiftUI

/// A note the supervisor proposes for this project: the whole text, which Save sends as drawn
/// (spec §8.3). A long text must be opened ("Show all") before Save is enabled. Once the
/// project holds the same note, or its twenty, the card says so instead. A global note is
/// shown but not saved by this build.
struct NoteCard: View {
    let model: AppModel
    let messageId: UUID
    let proposal: NoteProposalModel
    /// The text the user opened with "Show all"; it counts only while it is this text.
    @State private var openedText: String?

    private var gate: FullTextGate {
        FullTextGate.opened(proposal.text, openedText: openedText, intact: proposal.intact)
    }

    var body: some View {
        ActionCardFrame {
            HStack(spacing: Metrics.xs + 2) {
                Chip(text: "Proposed note", tone: .accent, symbol: "note.text")
                if proposal.isGlobal {
                    Chip(text: "Global", tone: .neutral, symbol: "globe")
                }
            }
            ExpandableText(
                gate: gate, help: "The note, as every later run of this project would read it", expand: expand)
            action
        }
    }

    @ViewBuilder private var action: some View {
        if proposal.isGlobal {
            InertCardLine()
        } else if let block = model.projectPage?.noteBlock(proposal.text) {
            Chip(text: block.label, tone: block == .saved ? .success : .neutral, symbol: block == .saved ? "checkmark" : nil)
        } else {
            Button(action: save) {
                PillLabel(title: "Save note", symbol: "square.and.arrow.down", key: nil)
            }
            .buttonStyle(PillStyle(kind: .primary))
            .disabled(!Self.canSave(proposal, in: model, gate: gate))
            .help("Save this note for the project; every later run reads it")
        }
    }

    /// All of the text drawn, and the page would save it now (`AppModel.canSaveNote`).
    static func canSave(_ proposal: NoteProposalModel, in model: AppModel, gate: FullTextGate) -> Bool {
        guard let page = model.projectPage else { return false }
        return gate.text.utf8.elementsEqual(proposal.text.utf8) && gate.allowsAction && model.canSaveNote(proposal, on: page)
    }

    /// Saves only what this card drew: the page's live proposal must still be this text.
    func save() {
        guard Self.canSave(proposal, in: model, gate: gate),
              model.projectPage?.noteProposal(messageId)?.text.utf8.elementsEqual(proposal.text.utf8) == true else { return }
        model.saveProposedNote(messageId: messageId)
    }

    func expand() {
        openedText = proposal.text
    }
}
