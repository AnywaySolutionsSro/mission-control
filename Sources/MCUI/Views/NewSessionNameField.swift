import MCProtocol
import SwiftUI

/// New session's optional Name step (W4-NAME): one line, never required. Tab and Shift-Tab
/// move between steps, Return moves on to the prompt, Escape closes the panel. Empty starts
/// the session under its tmux name.
struct NewSessionNameField: View {
    @Bindable var model: AppModel

    static let placeholder = "Name this session (optional)"

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.sm) {
            NameField(
                text: model.newSessionName, placeholder: Self.placeholder,
                isActive: model.newSessionStep == .name, actions: actions)
                .frame(height: 20)
                .padding(.horizontal, Metrics.md)
                .padding(.vertical, Metrics.sm)
                .background(Palette.well, in: RoundedRectangle(cornerRadius: Metrics.wellRadius, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: Metrics.wellRadius, style: .continuous)
                        .strokeBorder(model.newSessionNameError == nil ? Palette.stroke : Palette.danger, lineWidth: 1)
                )
            if let error = model.newSessionNameError {
                Label {
                    Text(verbatim: error)
                } icon: {
                    Image(systemName: "exclamationmark.circle.fill")
                }
                .font(Typography.secondary.weight(.semibold))
                .foregroundStyle(Palette.danger)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    var actions: NameFieldActions {
        NameFieldActions(
            onChange: change, onSubmit: model.confirmNewSessionStep, onCancel: cancel, onStep: step,
            onFocus: model.nameFocusChanged)
    }

    func change(_ text: String) {
        model.newSessionName = text
    }

    func cancel() {
        _ = model.perform(.cancel)
    }

    func step(_ offset: Int) {
        model.moveNewSessionStep(by: offset)
    }
}
