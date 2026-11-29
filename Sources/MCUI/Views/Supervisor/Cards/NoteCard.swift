import SwiftUI

/// A note the supervisor proposes for this project: the whole text, which a save would
/// send as drawn (spec §8.3). Inert in this build: no Save button yet.
struct NoteCard: View {
    let proposal: NoteProposalModel
    /// The text the user opened with "Show all"; it counts only while it is this text.
    @State private var openedText: String?

    var body: some View {
        ActionCardFrame {
            Chip(text: "Proposed note", tone: .accent, symbol: "note.text")
            ExpandableText(
                gate: FullTextGate.opened(proposal.text, openedText: openedText, intact: proposal.intact),
                help: "The note, as every later run of this project would read it", expand: expand)
            InertCardLine()
        }
    }

    func expand() {
        openedText = proposal.text
    }
}
