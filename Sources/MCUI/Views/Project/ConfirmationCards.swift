import SwiftUI

/// The confirmation cards of what the supervisor's mutating tools propose, beside
/// `ProposalCard` (a session). Each is only an offer: the user's click is what acts.

/// Images the supervisor proposes as the project's logo: a grid to pick from.
struct LogoProposalCard: View {
    let model: AppModel
    let messageId: UUID
    let proposal: LogoProposalModel

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.sm + 2) {
            Chip(text: "Proposed logo", tone: .accent, symbol: "photo")
            if model.projectPage?.started.contains(.message(messageId)) == true {
                Chip(text: "Logo set", tone: .success, symbol: "checkmark")
            } else {
                Text("Pick one to set it as this project’s logo.")
                    .font(Typography.small)
                    .foregroundStyle(Palette.textTertiary)
                LogoChoiceGrid(model: model, choices: proposal.choices, source: .message(messageId))
                    .disabled(!model.canChangeLogo)
            }
        }
        .padding(Metrics.lg)
        .frame(maxWidth: .infinity, alignment: .leading)
        .flatLayer(RoundedRectangle(cornerRadius: Metrics.cardRadius, style: .continuous), stroke: Palette.accent.opacity(0.35))
    }
}

/// A message the supervisor proposes to send to a session: the session, the exact text,
/// and Send. A long text must be opened ("Show all") before Send is enabled.
struct ReplyProposalCard: View {
    let model: AppModel
    let messageId: UUID
    let proposal: ReplyProposalModel
    /// The text the user opened with "Show all"; Send counts it only while it is this text.
    @State private var openedText: String?

    private var gate: FullTextGate {
        FullTextGate.opened(proposal.text, openedText: openedText, intact: proposal.intact)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.sm + 2) {
            HStack(spacing: Metrics.xs + 2) {
                Chip(text: "Proposed message", tone: .accent, symbol: "arrowshape.turn.up.right")
                Text(verbatim: Self.sessionName(proposal, in: model))
                    .font(Typography.monoSmall)
                    .foregroundStyle(Palette.textTertiary)
                    .lineLimit(1)
            }
            ExpandableText(gate: gate, help: "What is sent to the session, as if you typed it there", expand: expand)
            if model.projectPage?.started.contains(.message(messageId)) == true {
                Chip(text: "Sent", tone: .success, symbol: "checkmark")
            } else {
                Button(action: send) {
                    PillLabel(title: "Send to session", symbol: "paperplane.fill", key: nil)
                }
                .buttonStyle(PillStyle(kind: .primary))
                .disabled(!Self.canSend(proposal, in: model, gate: gate))
                .help("Send this text to the session now")
            }
        }
        .padding(Metrics.lg)
        .frame(maxWidth: .infinity, alignment: .leading)
        .flatLayer(RoundedRectangle(cornerRadius: Metrics.cardRadius, style: .continuous), stroke: Palette.accent.opacity(0.35))
    }

    /// The session's name, or that it is gone.
    static func sessionName(_ proposal: ReplyProposalModel, in model: AppModel) -> String {
        model.projectPageSessions.first { $0.id == proposal.sessionId }?.name ?? "session ended"
    }

    /// Connected, the session still listed, and all of the text drawn.
    static func canSend(_ proposal: ReplyProposalModel, in model: AppModel, gate: FullTextGate) -> Bool {
        gate.text.utf8.elementsEqual(proposal.text.utf8) && gate.allowsAction && proposal.intact
            && model.connection == .connected && model.projectPageSessions.contains { $0.id == proposal.sessionId }
    }

    /// Sends only what this card drew: the page's live proposal must still be this one.
    func send() {
        guard Self.canSend(proposal, in: model, gate: gate), let live = model.projectPage?.replyProposal(messageId),
              live.sessionId == proposal.sessionId, live.text.utf8.elementsEqual(proposal.text.utf8) else { return }
        model.sendProposedReply(messageId: messageId)
    }

    func expand() {
        openedText = proposal.text
    }
}
