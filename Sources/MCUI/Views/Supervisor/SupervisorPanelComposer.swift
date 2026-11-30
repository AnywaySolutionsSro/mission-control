import MCProtocol
import SwiftUI

/// The panel's composer: a multi-line editor (Return sends, Shift-Return a new line, Escape
/// stops the Supervisor's turn while it answers, else, on the Supervisor page, puts away a
/// column shown over the thread, else closes the panel and hands the keyboard back) and Send. While it has the keyboard the
/// window's root steps aside (`AppModel.rootTakesKeyboard`); a click anywhere on the card
/// asks for the keyboard, since SwiftUI does not always hand clicks to the AppKit text view.
struct SupervisorPanelComposer: View {
    @Bindable var model: AppModel
    @Bindable var panel: SupervisorPanelStore
    /// Docked on Home: Escape only hands the keyboard back; the panel stays.
    var isDocked = false

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.sm) {
            ZStack(alignment: .topLeading) {
                if panel.draft.isEmpty {
                    Text(verbatim: Self.placeholder(model))
                        .font(Typography.body)
                        .foregroundStyle(Palette.textTertiary)
                        .allowsHitTesting(false)
                }
                ComposerEditor(
                    text: $panel.draft, isFocused: $panel.isFocused, isEnabled: model.connection == .connected,
                    onSubmit: send, onCommand: command, onOptionArrow: cardKey, onClick: clicked)
            }
            HStack {
                Spacer(minLength: 0)
                Button(action: send) {
                    PillLabel(title: "Send", symbol: nil, key: "↩")
                }
                .buttonStyle(PillStyle(kind: .primary))
                .disabled(!model.canSendSupervisorMessage)
            }
        }
        .padding(.horizontal, Metrics.md)
        .padding(.vertical, Metrics.md)
        .contentShape(RoundedRectangle(cornerRadius: Metrics.cardRadius, style: .continuous))
        .simultaneousGesture(TapGesture().onEnded(focusEditor))
        .flatLayer(RoundedRectangle(cornerRadius: Metrics.cardRadius, style: .continuous), stroke: Palette.strokeStrong)
    }

    static func placeholder(_ model: AppModel) -> String {
        if model.supervisorPanelBudget?.allowsWork == false {
            return "The supervisor is stopped for this month."
        }
        if model.supervisorPanel.isDoctor {
            return "Ask the doctor about your agents' setup…"
        }
        return model.panelTarget == nil ? "Ask the supervisor…" : "Ask about what you're looking at…"
    }

    /// A click in the text: on the Supervisor page, what is over the thread goes.
    func clicked() {
        if isDocked { model.closeSupervisorOverlays() }
    }

    func focusEditor() {
        guard model.connection == .connected else { return }
        panel.isFocused = true
    }

    func send() {
        model.sendSupervisorMessage()
    }

    /// ⌥↑ / ⌥↓: the keyboard moves to the thread's proposal cards.
    func cardKey(_ key: KeyInput) -> Bool {
        model.threadKey(key, on: .panel)
    }

    /// Escape while the Supervisor answers stops its turn and nothing else (the keyboard
    /// stays). Otherwise it closes the panel (docked: leaves it), and the keyboard goes back
    /// to where a question asked from the palette took it from; else the editor hands it back.
    func command(_ command: EditorCommand) -> Bool {
        if command == .cancel, model.stopSupervisorTurn(in: ThreadMessage.globalThread) {
            return true
        }
        // On the Supervisor page a column shown over the thread goes first; the composer
        // keeps the keyboard.
        if command == .cancel, isDocked, model.closeLastSupervisorOverlay() {
            return true
        }
        if command == .cancel {
            model.cancelSupervisorComposer(isDocked: isDocked)
        }
        return false
    }
}
