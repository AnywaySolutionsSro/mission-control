import MCProtocol
import SwiftUI

/// How each permission mode reads in the UI. "Allow everything" is the only one in the
/// danger colour: it is the one that takes the user out of the loop.
struct PermissionModeStyle: Equatable {
    let title: String
    let symbol: String
    let explanation: String
    let tone: ChipTone
    /// The short badge shown next to sessions; nil for the rules engine (the default).
    let badge: String?
    /// Shown under the picker when the mode is chosen.
    let warning: String?

    /// The modes a new session can be started in, in the pickers' order (keys 1 to 4): the
    /// order Shift-Tab cycles them in the agents' own TUIs, with "Allow everything" last.
    static let startModes: [PermissionMode] = [.rules, .acceptEdits, .plan, .bypass]

    static func of(_ mode: PermissionMode) -> PermissionModeStyle {
        switch mode {
        case .rules:
            PermissionModeStyle(
                title: "Rules engine", symbol: "checklist",
                explanation: "Safe actions run; risky ones come to your inbox.",
                tone: .accent, badge: nil, warning: nil)
        case .acceptEdits:
            PermissionModeStyle(
                title: "Accept edits", symbol: "pencil",
                explanation: "File edits go through; commands still follow the rules.",
                tone: .accent, badge: "edits", warning: nil)
        case .plan:
            PermissionModeStyle(
                title: "Plan", symbol: "list.bullet.clipboard",
                explanation: "The agent plans first and asks before it changes anything.",
                tone: .accent, badge: "plan", warning: nil)
        case .bypass:
            PermissionModeStyle(
                title: "Allow everything", symbol: "exclamationmark.shield",
                explanation: "Nothing comes to your inbox for this session.",
                tone: .danger, badge: "bypass",
                warning: "No approvals: the agent can run any command, push, delete.")
        }
    }
}

/// The New session panel's permission mode: one segment per start mode and a line about the chosen one.
struct PermissionModePicker: View {
    @Bindable var model: AppModel

    var body: some View {
        let selected = PermissionModeStyle.of(model.newSessionPermissionMode)
        VStack(alignment: .leading, spacing: Metrics.sm) {
            HStack(spacing: Metrics.xs) {
                ForEach(PermissionModeStyle.startModes, id: \.self) { mode in
                    PermissionModeSegment(model: model, mode: mode, isSelected: mode == model.newSessionPermissionMode)
                }
            }
            .padding(3)
            .background(Palette.well, in: RoundedRectangle(cornerRadius: Metrics.wellRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: Metrics.wellRadius, style: .continuous)
                    .strokeBorder(Palette.stroke, lineWidth: 1)
            )
            Text(verbatim: selected.explanation)
                .font(Typography.secondary)
                .foregroundStyle(Palette.textSecondary)
                .lineLimit(1)
            if let warning = selected.warning {
                Label {
                    Text(verbatim: warning)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill")
                }
                .font(Typography.secondary.weight(.semibold))
                .foregroundStyle(Palette.danger)
                .lineLimit(1)
            }
        }
    }
}

/// One segment of the permission mode picker.
struct PermissionModeSegment: View {
    let model: AppModel
    let mode: PermissionMode
    let isSelected: Bool

    var body: some View {
        let style = PermissionModeStyle.of(mode)
        Button(action: choose) {
            HStack(spacing: Metrics.xs + 1) {
                Image(systemName: style.symbol)
                    .font(.system(size: 10, weight: .semibold))
                Text(verbatim: style.title)
                    .font(Typography.secondary.weight(isSelected ? .semibold : .regular))
                    .lineLimit(1)
                    // Four modes share the row: a long title shrinks a little before it is cut.
                    .minimumScaleFactor(0.8)
                    .allowsTightening(true)
            }
            .foregroundStyle(isSelected ? style.tone.foreground : Palette.textSecondary)
            .frame(maxWidth: .infinity)
            .frame(height: 28)
            .background(
                isSelected ? style.tone.background : .clear,
                in: RoundedRectangle(cornerRadius: Metrics.rowRadius - 2, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: Metrics.rowRadius - 2, style: .continuous)
                    .strokeBorder(isSelected ? style.tone.foreground.opacity(0.45) : .clear, lineWidth: 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(style.explanation)
    }

    func choose() {
        model.choosePermissionMode(mode)
    }
}

/// A small badge on sessions that do not ask through the rules engine: "edits" in the
/// accent blue, "bypass" in the danger red. Nothing for the rules engine.
struct PermissionBadge: View {
    let mode: PermissionMode

    var body: some View {
        let style = PermissionModeStyle.of(mode)
        if let badge = style.badge {
            HStack(spacing: 3) {
                Image(systemName: style.symbol)
                    .font(.system(size: 8.5, weight: .bold))
                Text(verbatim: badge)
                    .font(Typography.small.weight(.semibold))
            }
            .foregroundStyle(style.tone.foreground)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(style.tone.background, in: Capsule())
            .fixedSize()
            .help(style.title + ": " + style.explanation)
        }
    }
}
