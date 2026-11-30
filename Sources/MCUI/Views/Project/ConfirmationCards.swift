import MCProtocol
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
            if model.isReplySent(messageId) {
                let byGrant = model.doneUnderGrant(model.proposalRecord(messageId: messageId))
                Chip(text: byGrant ? AssistantCardFooter.grantDoneText : "Sent", tone: .success, symbol: "checkmark")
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

/// One of the assistant's proposals (a plan, a session brief, a batch, a note to retire, a
/// grant) as this build can show it: what it is and a few facts, sanitized. This build has no
/// button for them, so nothing here is ever sent.
struct InertActionModel: Equatable, Sendable {
    /// Facts one card lists at most.
    static let maxFacts = BoardLimits.batch + 1

    let title: String
    let symbol: String
    /// One line each, sanitized and cut; empty ones are left out.
    let facts: [String]

    /// Nil for an action that has a card of its own, or none.
    init?(_ action: ThreadAction) {
        let raw: [String]
        switch action {
        case .savePlan(let draft):
            (title, symbol) = ("Proposed plan", "list.bullet.rectangle")
            raw = [draft.goalTitle, Self.count(draft.steps.count, "step")]
        case .startBrief(let brief):
            (title, symbol) = ("Proposed session", "play.rectangle")
            raw = [brief.title, Self.conditions(of: brief)]
        case .startBriefs(let briefs):
            (title, symbol) = ("Proposed sessions", "rectangle.stack")
            raw = [Self.count(briefs.count, "session")] + briefs.prefix(BoardLimits.batch).map(\.title)
        case .retireNote(_, let reason, let replacement):
            (title, symbol) = (replacement == nil ? "Proposed: retire a note" : "Proposed: replace a note", "note.text")
            raw = [reason]
        case .giveGrant(let grant):
            (title, symbol) = ("Proposed grant", "key")
            raw = [Self.scope(grant.scope), URL(fileURLWithPath: grant.projectPath).lastPathComponent, Self.duration(grant.durationSeconds)]
        default:
            return nil
        }
        facts = raw.map(Self.fact).filter { !$0.isEmpty }.prefix(Self.maxFacts).map { $0 }
    }

    /// One line, sanitized and cut to a title's length. A long input is not scanned in full.
    static func fact(_ raw: String) -> String {
        let bounded = String(raw.unicodeScalars.prefix(BoardLimits.titleBytes * 4))
        return ActionCardText.cut(TextSanitizer.plain(bounded, maxLength: BoardLimits.titleBytes), maxBytes: BoardLimits.titleBytes)
    }

    static func count(_ count: Int, _ noun: String) -> String {
        count == 1 ? "1 \(noun)" : "\(count) \(noun)s"
    }

    /// The workflow, the mode and where the session would work.
    static func conditions(of brief: SessionBrief) -> String {
        let place = brief.isolation == .worktree ? "own worktree" : "project checkout"
        return "\(brief.workflow.rawValue) · \(brief.mode.rawValue) mode · \(place)"
    }

    static func scope(_ scope: SupervisorGrant.Scope) -> String {
        switch scope {
        case .startSessions(let max, let modes, let worktreeOnly):
            let named = modes.map(\.rawValue).sorted().joined(separator: " or ")
            return "Start up to \(count(max, "session")) in \(named) mode" + (worktreeOnly ? ", in worktrees only" : "")
        case .messageOwnSessions(let maxPerHour):
            return "Message the sessions it started, up to \(maxPerHour) an hour"
        case .controlOwnSessions:
            return "Interrupt or compact the sessions it started"
        }
    }

    /// Whole hours as hours, anything else in minutes, rounded up.
    static func duration(_ seconds: Int) -> String {
        let minutes = (seconds + 59) / 60
        return minutes % 60 == 0 ? "For \(minutes / 60) h" : "For \(minutes) min"
    }
}

/// The card of an assistant proposal this build cannot act on: what it is, its facts, and
/// where the button will be. It has no control and takes no focus.
struct InertActionCard: View {
    let proposal: InertActionModel

    var body: some View {
        ActionCardFrame {
            Chip(text: proposal.title, tone: .accent, symbol: proposal.symbol)
            ForEach(Array(proposal.facts.enumerated()), id: \.offset) { fact in
                CardFact(text: fact.element)
            }
            InertCardLine()
        }
    }
}
