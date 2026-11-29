import MCProtocol
import SwiftUI

/// A control of one session the supervisor proposes (spec §8.4): the session as the client
/// lists it, what would change, compact's instructions in full, and the supervisor's reason
/// as its opinion. Inert in this build: no button yet.
struct SessionControlCard: View {
    let model: AppModel
    let proposal: SessionControlProposalModel
    /// Compact's instructions as the user opened them with "Show all".
    @State private var openedText: String?

    var body: some View {
        ActionCardFrame {
            Chip(text: Self.title(proposal.control), tone: .accent, symbol: "slider.horizontal.3")
            CardFact(text: Self.session(proposal.sessionId, in: model))
            if let detail = Self.detail(proposal.control) {
                CardFact(text: detail)
            }
            if case .compact(let instructions?) = proposal.control {
                ExpandableText(
                    gate: FullTextGate.opened(instructions, openedText: openedText, intact: proposal.intact),
                    help: "The instructions for the compacted summary", expand: expand)
            }
            SupervisorOpinion(reason: proposal.reason)
            InertCardLine()
        }
    }

    static func title(_ control: SessionControl) -> String {
        switch control {
        case .interrupt: "Proposed: interrupt"
        case .compact: "Proposed: compact"
        case .setModel: "Proposed: change model"
        case .stopTask: "Proposed: stop a task"
        case .resume: "Proposed: resume"
        }
    }

    /// What would change, where the title does not say it all.
    static func detail(_ control: SessionControl) -> String? {
        switch control {
        case .setModel(let model, let effort):
            let parts = [model.map { "model → " + $0 }, effort.map { "effort → " + $0 }].compactMap { $0 }
            let text = parts.joined(separator: " · ")
            return text.prefix(1).uppercased() + text.dropFirst()
        case .stopTask(let id):
            return "Background task " + id
        case .interrupt, .compact, .resume:
            return nil
        }
    }

    /// `Session “name” · status`, or that it has ended.
    static func session(_ id: String, in model: AppModel) -> String {
        guard let row = ActionCardFacts.session(id, in: model) else { return "Session ended" }
        return "Session “" + row.name + "” · " + StatusChip.style(for: row.status).label
    }

    func expand() {
        guard case .compact(let instructions?) = proposal.control else { return }
        openedText = instructions
    }
}
