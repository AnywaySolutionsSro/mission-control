import MCProtocol
import SwiftUI

/// The assistant's card of one supervisor message (spec §4.3): a plan, a brief, a batch, a
/// retirement, or a note with a record. Every action is on the host's record, by its id. The
/// card is drawn in a project's thread and in the panel; it never takes the keyboard itself.
struct AssistantCard: View {
    let model: AppModel
    let messageId: UUID
    let kind: AssistantCardKind
    let surface: CardSurface

    var body: some View {
        let record = model.proposalRecord(messageId: messageId)
        switch kind {
        case .plan(let plan): PlanCard(model: model, record: record, plan: plan, surface: surface)
        case .brief(let brief): BriefCard(model: model, record: record, brief: brief, surface: surface)
        case .batch(let briefs): BatchCard(model: model, record: record, briefs: briefs, surface: surface)
        case .retire(let retire): RetireNoteCard(model: model, record: record, retire: retire, surface: surface)
        case .note(let note): RecordNoteCard(model: model, record: record, note: note, surface: surface)
        }
    }
}

/// The frame of an assistant card: the accent stroke, stronger while the keyboard is on it.
/// The keyboard reaches it only through the model (⌥↑ / ⌥↓, or a click), and its keys go to
/// `AppModel.cardKey`.
struct AssistantCardFrame<Content: View>: View {
    let model: AppModel
    let record: SupervisorProposal?
    let surface: CardSurface
    @ViewBuilder let content: Content
    @FocusState private var focused: Bool

    private var isFocused: Bool {
        record.map { model.assistantCards.focused == $0.id && model.assistantCards.focusedSurface == surface } ?? false
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.sm + 2) {
            content
        }
        .padding(Metrics.lg)
        .frame(maxWidth: .infinity, alignment: .leading)
        .flatLayer(
            RoundedRectangle(cornerRadius: Metrics.cardRadius, style: .continuous),
            stroke: isFocused ? Palette.accent : Palette.accent.opacity(0.35))
        .focusable(record != nil)
        .focusEffectDisabled()
        .focused($focused)
        .onKeyPress(phases: .down, action: handle)
        .onChange(of: isFocused, initial: true) { _, wanted in
            if focused != wanted { focused = wanted }
        }
        .onChange(of: focused, focusMoved)
    }

    func handle<Event: KeyEventRepresentable>(_ event: Event) -> KeyPress.Result {
        model.cardKey(KeyInput(event)) ? .handled : .ignored
    }

    /// A click on the card gives it the keyboard; a click elsewhere takes it away, and its key
    /// hints with it.
    func focusMoved(_ old: Bool, _ has: Bool) {
        guard let record else { return }
        if has, !isFocused { model.focusCard(record.id, on: surface) }
        if !has, isFocused { model.cardLostFocus(record.id) }
    }
}

/// A card's buttons: its main action and Dismiss, with their keys from the catalog while the
/// card has the keyboard; or what became of the record; or why nothing can be done now.
struct AssistantCardFooter: View {
    let model: AppModel
    let record: SupervisorProposal?
    let surface: CardSurface
    let title: String
    let symbol: String
    let enabled: Bool
    let doneText: String

    var body: some View {
        switch model.availability(of: record) {
        case .inert:
            InertCardLine()
        case .past(let state):
            let (text, tone, icon) = Self.past(state, done: model.doneUnderGrant(record) ? Self.grantDoneText : doneText)
            Chip(text: text, tone: tone, symbol: icon)
        case .waiting:
            Label(Self.waitingText, systemImage: "wifi.slash")
                .font(Typography.small)
                .foregroundStyle(Palette.textTertiary)
        case .ready, .sending:
            // Ready or sending only with a record.
            if let record {
                buttons(keysShown: model.assistantCards.focused == record.id && model.assistantCards.focusedSurface == surface)
            }
        }
    }

    /// The main action and Dismiss, with their keys while the card has the keyboard.
    private func buttons(keysShown: Bool) -> some View {
        HStack(spacing: Metrics.sm) {
            Button(action: act) {
                PillLabel(title: title, symbol: symbol, key: keysShown ? AssistantKeys.hint(for: .cardPrimary, in: .proposalCard) : nil)
            }
            .buttonStyle(PillStyle(kind: .primary))
            .disabled(!enabled || model.availability(of: record) != .ready)
            Spacer(minLength: Metrics.sm)
            Button(action: dismiss) {
                PillLabel(title: "Dismiss", symbol: nil, key: keysShown ? AssistantKeys.hint(for: .dismissCard, in: .proposalCard) : nil)
            }
            .buttonStyle(PillStyle(kind: .quiet))
            .disabled(model.availability(of: record) != .ready)
        }
    }

    static let waitingText = "Waiting for the Studio"
    static let grantDoneText = "Done under your grant"

    static func past(_ state: SupervisorProposal.State, done: String) -> (String, ChipTone, String?) {
        switch state {
        case .done: (done, .success, "checkmark")
        case .dismissed: ("Dismissed", .neutral, nil)
        case .stale, .open: ("Out of date: ask the Supervisor again", .neutral, "clock.arrow.circlepath")
        }
    }

    func act() {
        record.map { model.actOnCard($0.id) }
    }

    func dismiss() {
        record.map { model.dismissCard($0.id) }
    }
}

/// A note the Supervisor proposes, with its record: Save keeps its kind, reason and scope.
struct RecordNoteCard: View {
    let model: AppModel
    let record: SupervisorProposal?
    let note: NoteProposalModel
    let surface: CardSurface

    private var gate: FullTextGate {
        let id = record?.id ?? UUID()
        return FullTextGate.opened(note.text, openedText: model.isOpened(id) ? note.text : nil, intact: note.intact)
    }

    var body: some View {
        AssistantCardFrame(model: model, record: record, surface: surface) {
            HStack(spacing: Metrics.xs + 2) {
                Chip(text: "Proposed note", tone: .accent, symbol: "note.text")
                Chip(text: note.isGlobal ? "Global" : "This project", tone: .neutral, symbol: note.isGlobal ? "globe" : "folder")
            }
            ExpandableText(gate: gate, help: "The note, as every later run would read it", expand: expand)
            AssistantCardFooter(
                model: model, record: record, surface: surface, title: "Save note", symbol: "square.and.arrow.down",
                enabled: gate.allowsAction, doneText: "Saved")
        }
    }

    func expand() {
        record.map { model.openPayload($0.id) }
    }
}
