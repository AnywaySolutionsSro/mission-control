import MCProtocol
import SwiftUI

/// A control of one session the supervisor proposes (spec §8.4): the session as the client
/// lists it, what would change by the client's own state (the current model, the task's kind
/// and summary as the host reports them), compact's instructions in full, and the
/// supervisor's reason as its opinion. Its button sends the app's own request for the control
/// once (`AppModel.runProposedControl`); while the session's state does not allow it, the card
/// says why instead. Long instructions must be opened ("Show all") before the button is enabled.
struct SessionControlCard: View {
    let model: AppModel
    let messageId: UUID
    let proposal: SessionControlProposalModel
    /// Compact's instructions as the user opened them with "Show all".
    @State private var openedText: String?

    /// The gate on compact's instructions; nil for every other control (nothing to read).
    private var gate: FullTextGate? {
        guard case .compact(let instructions?) = proposal.control else { return nil }
        return FullTextGate.opened(instructions, openedText: openedText, intact: proposal.intact)
    }

    var body: some View {
        ActionCardFrame {
            Chip(text: Self.title(proposal.control), tone: .accent, symbol: "slider.horizontal.3")
            CardFact(text: Self.session(proposal.sessionId, in: model))
            if let detail = Self.detail(proposal, in: model) {
                CardFact(text: detail)
            }
            if let gate {
                ExpandableText(gate: gate, help: "The instructions for the compacted summary", expand: expand)
            }
            SupervisorOpinion(reason: proposal.reason)
            action
        }
    }

    @ViewBuilder private var action: some View {
        switch Self.state(proposal, messageId: messageId, in: model) {
        case .done(let text):
            Chip(text: text, tone: .success, symbol: "checkmark")
        case .unavailable(let text):
            Chip(text: text, tone: .neutral, symbol: "minus.circle")
        case .ready:
            Button(action: run) {
                PillLabel(title: Self.buttonTitle(proposal.control), symbol: Self.symbol(proposal.control), key: nil)
            }
            .buttonStyle(PillStyle(kind: .primary))
            .fixedSize()
            .disabled(!Self.canRun(proposal, messageId: messageId, in: model, gate: gate))
            .help("Sends this to the session once, as the session's own control would")
        }
    }

    /// "Sent" once this card was clicked here or the host recorded it sent; else the session's availability for the control.
    static func state(_ proposal: SessionControlProposalModel, messageId: UUID, in model: AppModel) -> ControlAvailability {
        guard model.isControlSent(proposal, messageId: messageId) else { return model.controlAvailability(proposal) }
        return .done(model.doneUnderGrant(model.proposalRecord(messageId: messageId)) ? AssistantCardFooter.grantDoneText : sent)
    }

    static let sent = "Sent"

    /// Ready, and for compact, its instructions all drawn and sendable (`FullTextGate`).
    static func canRun(_ proposal: SessionControlProposalModel, messageId: UUID, in model: AppModel, gate: FullTextGate?) -> Bool {
        state(proposal, messageId: messageId, in: model) == .ready && proposal.intact && (gate?.allowsAction ?? true)
    }

    /// Sends only what this card drew: the live proposal of the message must still be this one.
    func run() {
        guard Self.canRun(proposal, messageId: messageId, in: model, gate: gate),
              model.controlProposal(messageId) == proposal else { return }
        model.runProposedControl(messageId: messageId)
    }

    func expand() {
        guard case .compact(let instructions?) = proposal.control else { return }
        openedText = instructions
    }

    // MARK: Text

    static func title(_ control: SessionControl) -> String {
        switch control {
        case .interrupt: "Proposed: interrupt"
        case .compact: "Proposed: compact"
        case .setModel: "Proposed: change model"
        case .stopTask: "Proposed: stop a task"
        case .resume: "Proposed: resume"
        }
    }

    static func buttonTitle(_ control: SessionControl) -> String {
        switch control {
        case .interrupt: "Interrupt session"
        case .compact: "Compact"
        case .setModel: "Change model"
        case .stopTask: "Stop task"
        case .resume: "Resume session"
        }
    }

    static func symbol(_ control: SessionControl) -> String {
        switch control {
        case .interrupt: "stop.circle"
        case .compact: "arrow.down.right.and.arrow.up.left"
        case .setModel: "cpu"
        case .stopTask: "xmark.circle"
        case .resume: "play.circle"
        }
    }

    /// What would change, by the client's own state, where the title does not say it all.
    static func detail(_ proposal: SessionControlProposalModel, in model: AppModel) -> String? {
        let session = model.sessions.first { $0.id == proposal.sessionId }
        switch proposal.control {
        case .setModel(let target, let effort):
            return modelChange(target, effort, of: session, in: model)
        case .stopTask(let id):
            return task(id, of: session)
        case .compact:
            return session?.contextUsedPercent.map { String(format: "Context %.0f%% used", min(max($0, 0), 100)) }
        case .resume:
            return session.map { "Last active " + DashboardFormat.duration(model.now.timeIntervalSince($0.lastActivity)) + " ago" }
        case .interrupt:
            return nil
        }
    }

    /// "Model Opus 5.5 → Sonnet 5.5 · effort high → low": the session's current model and
    /// effort as the client knows them ("default" while unknown), then the proposed ones. For
    /// a session the client no longer lists, only the proposed ones ("Model → sonnet").
    static func modelChange(_ target: String?, _ effort: String?, of session: SessionInfo?, in model: AppModel) -> String {
        let current = session.map { model.menuChoices(for: SessionRowModel($0)).lifecycle }
        let from = { (value: String?) in current == nil ? "" : CardText.plain(value ?? "default", maxLength: AppModel.Limits.name) + " " }
        let agent = session?.agent ?? .unknown
        let label = { (id: String) in model.agents.modelLabel(id, agent: agent) ?? id }
        let currentModel = current?.modelLabel ?? session?.model.map(label)
        let parts = [
            target.map { "model " + from(currentModel) + "→ " + label($0) },
            effort.map { "effort " + from(current?.effort) + "→ " + $0 },
        ].compactMap { $0 }
        let text = parts.joined(separator: " · ")
        return text.prefix(1).uppercased() + text.dropFirst()
    }

    /// "Background shell task · npm run dev": the task's kind and summary as the host reports
    /// them, never the supervisor's words; just its id once the host no longer lists it.
    static func task(_ id: String, of session: SessionInfo?) -> String {
        guard let task = session?.backgroundTasks?.first(where: { $0.id == id }) else { return "Background task " + id }
        let kind = switch task.kind {
        case .shell: "shell "
        case .agent: "agent "
        case .unknown: ""
        }
        let summary = CardText.plain(task.summary, maxLength: AppModel.Limits.summary)
        return "Background " + kind + "task" + (summary.isEmpty ? "" : " · " + summary)
    }

    /// `Session “name” · status`, or that it has ended.
    static func session(_ id: String, in model: AppModel) -> String {
        guard let row = ActionCardFacts.session(id, in: model) else { return "Session ended" }
        return "Session “" + row.name + "” · " + StatusChip.style(for: row.status).label
    }
}
