import MCProtocol
import SwiftUI

/// The panel's composer: a multi-line editor (Return sends, Shift-Return a new line, Escape
/// stops the Supervisor's turn while it answers, else closes the panel and hands the
/// keyboard back) and Send. While it has the keyboard the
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
                    onSubmit: send, onCommand: command, onOptionArrow: cardKey)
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
    /// stays). Otherwise it closes the panel (docked: leaves it); the editor then hands the
    /// keyboard back itself.
    func command(_ command: EditorCommand) -> Bool {
        if command == .cancel, model.stopSupervisorTurn(in: ThreadMessage.globalThread) {
            return true
        }
        if command == .cancel {
            if isDocked {
                model.leaveDockedSupervisor()
            } else {
                model.closeSupervisorPanel()
            }
        }
        return false
    }
}
