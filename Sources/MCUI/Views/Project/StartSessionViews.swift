import MCProtocol
import SwiftUI

/// The inline permission picker of "Start session": one pill per mode (`1`–`3`), the
/// remembered default filled, "Allow everything" always in the danger colour with its
/// warning under the pills. Picking one starts the session; the pick is the consent.
struct StartSessionPicker: View {
    let model: AppModel
    let target: StartTarget
    /// The prompt the card showed in full; a pick starts only while it is still the prompt.
    let approvedPrompt: String

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.sm) {
            StartNameField(model: model)
            // One row where the column has room for the four pills; two rows where it has not
            // (the supervisor column of a 1280 pt window), so no pill is cut or pushed out.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: Metrics.sm) {
                    pills(PermissionModeStyle.startModes)
                    Spacer(minLength: 0)
                    cancelButton
                }
                VStack(alignment: .leading, spacing: Metrics.sm) {
                    HStack(spacing: Metrics.sm) {
                        pills(Self.rows.first)
                        Spacer(minLength: 0)
                    }
                    HStack(spacing: Metrics.sm) {
                        pills(Self.rows.second)
                        Spacer(minLength: 0)
                        cancelButton
                    }
                }
            }
            if let warning = PermissionModeStyle.of(.bypass).warning {
                Label {
                    Text(verbatim: "Allow everything: " + warning)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill")
                }
                .font(Typography.small.weight(.semibold))
                .foregroundStyle(Palette.danger)
                .lineLimit(1)
            }
        }
        .disabled(!model.canDecide)
    }

    /// The modes split over two rows, for a narrow column.
    static var rows: (first: [PermissionMode], second: [PermissionMode]) {
        let modes = PermissionModeStyle.startModes
        let half = (modes.count + 1) / 2
        return (Array(modes.prefix(half)), Array(modes.dropFirst(half)))
    }

    private func pills(_ modes: [PermissionMode]) -> some View {
        ForEach(modes, id: \.self) { mode in
            StartModePill(model: model, target: target, mode: mode, approvedPrompt: approvedPrompt)
        }
    }

    private var cancelButton: some View {
        Button(action: cancel) {
            KeyCap(label: "esc").fixedSize()
        }
        .buttonStyle(PillStyle(kind: .quiet))
        .help("Cancel: close without starting anything (Escape)")
    }

    func cancel() {
        model.cancelStartPicker()
    }
}

/// The name the picker starts its session with (W4-NAME): prefilled with the idea's title and
/// editable, never asked for, so a pick still starts at once. Escape closes the picker.
struct StartNameField: View {
    @Bindable var model: AppModel
    @FocusState private var focused: Bool

    var text: Binding<String> {
        Binding(get: read, set: write)
    }

    var body: some View {
        HStack(spacing: Metrics.sm) {
            Text(verbatim: "Name")
                .font(Typography.small.weight(.semibold))
                .foregroundStyle(Palette.textTertiary)
            TextField("Optional", text: text)
                .textFieldStyle(.plain)
                .font(Typography.secondary)
                .focused($focused)
                .onChange(of: focused, reportFocus)
                .onExitCommand(perform: cancel)
                .onDisappear(perform: endEditing)
        }
        .padding(.horizontal, Metrics.sm + 2)
        .frame(height: Metrics.pillHeight)
        .background(Palette.well, in: RoundedRectangle(cornerRadius: Metrics.wellRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Metrics.wellRadius, style: .continuous)
                .strokeBorder(Palette.stroke, lineWidth: 1)
        )
        .help("The session's name; empty starts it under its tmux name")
    }

    func read() -> String {
        model.projectPage?.startName ?? ""
    }

    func write(_ value: String) {
        model.projectPage?.startName = String(value.prefix(SessionTitle.maxLength))
    }

    func reportFocus() {
        model.setEditing(.startName, focused)
    }

    func endEditing() {
        model.setEditing(.startName, false)
    }

    func cancel() {
        model.cancelStartPicker()
    }
}

/// One mode of the picker: its title and key, filled when it is the remembered default.
struct StartModePill: View {
    let model: AppModel
    let target: StartTarget
    let mode: PermissionMode
    let approvedPrompt: String

    var body: some View {
        let style = PermissionModeStyle.of(mode)
        Button(action: start) {
            PillLabel(title: style.title, symbol: nil, key: Self.key(mode))
                .lineLimit(1)
                .fixedSize()
        }
        .buttonStyle(PillStyle(kind: Self.kind(mode, remembered: model.newSessionPermissionMode)))
        .help(style.title + ": " + style.explanation)
    }

    /// "Allow everything" is always the danger pill; otherwise the remembered mode is filled.
    static func kind(_ mode: PermissionMode, remembered: PermissionMode) -> PillStyle.Kind {
        if mode == .bypass {
            return .deny
        }
        return mode == remembered ? .primary : .outline
    }

    /// The digit that picks the mode; nil for a mode the pickers do not offer.
    static func key(_ mode: PermissionMode) -> String? {
        PermissionModeStyle.startModes.firstIndex(of: mode).map { String($0 + 1) }
    }

    func start() {
        model.startFromSupervisor(target, mode: mode, approvedPrompt: approvedPrompt)
    }
}

/// "Start session" (`s`); once started, never again: "Session started · Open session"
/// while its session runs, "Session ended" once it is gone (W4-FIX).
struct StartSessionButton: View {
    let model: AppModel
    let target: StartTarget
    let help: String
    /// False while the card has not drawn all of the prompt: Start is disabled, Dismiss is not.
    let canStart: Bool

    var body: some View {
        switch model.startState(target) {
        case .startable:
            HStack(spacing: Metrics.sm) {
                Button(action: open) {
                    PillLabel(title: "Start session", symbol: "play.fill", key: "s")
                }
                .buttonStyle(PillStyle(kind: .primary))
                .help(help)
                .disabled(!canStart)
                if case .message = target {
                    Button(action: dismiss) {
                        PillLabel(title: "Dismiss", symbol: nil, key: nil)
                    }
                    .buttonStyle(PillStyle(kind: .quiet))
                    .help("Never start this proposal")
                }
            }
            .fixedSize()
        case .starting:
            Chip(text: "Session started", tone: .success, symbol: "checkmark")
        case .running:
            HStack(spacing: Metrics.sm) {
                Chip(text: "Session started", tone: .success, symbol: "checkmark")
                Button(action: openSession) {
                    PillLabel(title: "Open session", symbol: "arrow.up.right", key: nil)
                }
                .buttonStyle(PillStyle(kind: .outline))
                .help("Open the session this started")
            }
            .fixedSize()
        case .ended:
            Chip(text: "Session ended", tone: .neutral, symbol: "stop.circle")
                .help("The session this started has ended. It is not started again from here.")
        case .dismissed:
            Chip(text: "Dismissed", tone: .neutral, symbol: "xmark.circle")
                .help("You dismissed this proposal. It is never started from here.")
        }
    }

    func dismiss() {
        guard case .message(let id) = target else { return }
        model.dismissProposal(id)
    }

    func open() {
        guard canStart else { return }
        model.openStartPicker(target)
    }

    func openSession() {
        model.openStartedSession(target)
    }
}

/// Makes a card take the keyboard for its start keys (`s`, then `1`–`3` or Escape), and
/// take it at once when its picker opens, so Escape closes the picker, not the page.
struct StartKeys: ViewModifier {
    let model: AppModel
    let target: StartTarget
    /// The prompt the card showed in full, nil until it has: only Escape is taken then.
    let approvedPrompt: String?
    /// A request for this card to take the keyboard (an idea "Open Idea" showed): taken when
    /// the card appears with it or it comes later, and used up at once (`keyboardRequested`).
    var keyboardToken: Int?
    /// Told that the card acted on `keyboardToken`, so it is never acted on twice.
    var keyboardRequested: (@MainActor (Int) -> Void)?
    /// Told when the card takes or lets go of the keyboard.
    var keyboardChanged: (@MainActor (Bool) -> Void)?
    @FocusState private var focused: Bool

    private var isOpen: Bool {
        model.projectPage?.startPicker == target
    }

    func body(content: Content) -> some View {
        content
            .focusable()
            .focusEffectDisabled()
            .focused($focused)
            .onKeyPress(phases: .down, action: handle)
            .onChange(of: isOpen, focusWhenOpened)
            .onChange(of: keyboardToken, initial: true, takeKeyboard)
            .onChange(of: focused, focusChanged)
    }

    func takeKeyboard() {
        guard let keyboardToken else { return }
        focused = true
        keyboardRequested?(keyboardToken)
    }

    func focusChanged() {
        keyboardChanged?(focused)
    }

    func handle<Event: KeyEventRepresentable>(_ event: Event) -> KeyPress.Result {
        model.handleStartKey(KeyInput(event), target: target, approvedPrompt: approvedPrompt) ? .handled : .ignored
    }

    func focusWhenOpened() {
        if isOpen {
            focused = true
        }
    }
}

/// A session the supervisor proposed in the thread: what it would do, the idea it carries
/// out, and Start session with the same picker as the idea cards. A long prompt must be
/// opened ("Show all") before Start, its picker or its keys do anything.
struct ProposalCard: View {
    let model: AppModel
    let messageId: UUID
    let proposal: SessionProposalModel
    /// The title of the idea it carries out, while that is on the page.
    let ideaTitle: String?
    /// The prompt the user opened with "Show all"; it counts only while it is this prompt.
    @State private var openedText: String?

    private var target: StartTarget { .message(messageId) }

    private var gate: FullTextGate {
        Self.gate(proposal, openedText: openedText)
    }

    /// The gate on the prompt a start sends.
    static func gate(_ proposal: SessionProposalModel, openedText: String?) -> FullTextGate {
        FullTextGate.opened(proposal.prompt, openedText: openedText, intact: proposal.intact)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.sm + 2) {
            HStack(spacing: Metrics.xs + 2) {
                Chip(text: "Proposed session", tone: .accent, symbol: "play.circle")
                if let ideaTitle {
                    Text(verbatim: ideaTitle)
                        .font(Typography.small)
                        .foregroundStyle(Palette.textTertiary)
                        .lineLimit(1)
                }
            }
            // A dismissed proposal collapses to its header and "Dismissed".
            if model.startState(target) != .dismissed {
                ExpandableText(gate: gate, help: "The prompt the session starts with", expand: expand)
            }
            if model.projectPage?.startPicker == target, let approved = gate.approvedText {
                StartSessionPicker(model: model, target: target, approvedPrompt: approved)
            } else {
                StartSessionButton(
                    model: model, target: target, help: "Pick permissions and start this session now", canStart: gate.allowsAction)
                    .disabled(!model.canDecide)
            }
        }
        .padding(Metrics.lg)
        .flatLayer(RoundedRectangle(cornerRadius: Metrics.cardRadius, style: .continuous), stroke: Palette.accent.opacity(0.35))
        .modifier(StartKeys(model: model, target: target, approvedPrompt: gate.approvedText))
    }

    func expand() {
        openedText = proposal.prompt
    }
}
