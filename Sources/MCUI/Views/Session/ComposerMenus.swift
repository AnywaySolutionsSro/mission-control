import MCProtocol
import SwiftUI

/// What the composer's chip menus do; the model supplies them (`AppModel+Agents`).
struct ComposerMenuActions {
    let toggle: (ComposerMenu) -> Void
    let chooseModel: (String) -> Void
    let chooseEffort: (String) -> Void
    let restart: () -> Void
    let signIn: () -> Void
}

/// A live session's chip menus: its lifecycle, the open menu and what choosing does.
struct ComposerMenus {
    let lifecycle: SessionLifecycleModel
    let open: ComposerMenu?
    let actions: ComposerMenuActions
    /// The model rows are the session catalog's (`AppModel.menuChoices`): a change applies at once.
    var modelsFromCatalog = false
    /// The effort rows are the current catalog model's.
    var effortsFromCatalog = false
}

/// The chips of a live session with lifecycle state: agent, model and effort are buttons
/// that open their menu; the model chip reads "Switching…" until the host confirms.
struct LifecycleChips: View {
    let lifecycle: SessionLifecycleModel
    let openMenu: ComposerMenu?
    let actions: ComposerMenuActions

    static let switching = "Switching…"

    var body: some View {
        let style = AgentBadge.style(for: lifecycle.agent)
        HStack(spacing: Metrics.sm) {
            ChipButton(menu: .agent, isOpen: openMenu == .agent, actions: actions) {
                ComposerChip(text: style.label, tone: style.tone, symbol: style.symbol, showsMenu: true)
            }
            ChipButton(menu: .model, isOpen: openMenu == .model, actions: actions) {
                ComposerChip(text: Self.modelText(lifecycle), tone: style.tone, symbol: nil, showsMenu: !lifecycle.isSwitching)
            }
            .accessibilityLabel("Model: " + Self.modelText(lifecycle))
            if !lifecycle.efforts.isEmpty || lifecycle.effort != nil {
                ChipButton(menu: .effort, isOpen: openMenu == .effort, actions: actions) {
                    ComposerChip(text: Self.effortText(lifecycle), tone: .neutral, symbol: nil, showsMenu: true)
                }
                .accessibilityLabel("Effort: " + Self.effortText(lifecycle))
            }
        }
    }

    static func modelText(_ lifecycle: SessionLifecycleModel) -> String {
        lifecycle.isSwitching ? switching : (lifecycle.modelLabel ?? "Default model")
    }

    static func effortText(_ lifecycle: SessionLifecycleModel) -> String {
        lifecycle.effort.map { $0.capitalized + " effort" } ?? "Default effort"
    }
}

/// A chip that toggles its menu.
struct ChipButton<Label: View>: View {
    let menu: ComposerMenu
    let isOpen: Bool
    let actions: ComposerMenuActions
    @ViewBuilder let label: Label

    var body: some View {
        Button(action: toggle) {
            label
                .overlay(Capsule().strokeBorder(isOpen ? Palette.accent.opacity(0.6) : .clear, lineWidth: 1))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isOpen ? .isSelected : [])
    }

    func toggle() {
        actions.toggle(menu)
    }
}

/// The open chip menu, above the composer: the agent's models or efforts (the current one
/// checked), or the agent's actions. Says what a change does before it is made.
struct ComposerMenuPanel: View {
    static let appliesAtOnce = "Applies at once. The conversation is kept."

    let menu: ComposerMenu
    let lifecycle: SessionLifecycleModel
    let actions: ComposerMenuActions
    /// The rows are the session's own (`ComposerMenus`): a change applies without a restart.
    let modelsFromCatalog: Bool
    let effortsFromCatalog: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.xxs) {
            Text(verbatim: Self.title(menu))
                .font(Typography.section)
                .tracking(Typography.sectionTracking)
                .foregroundStyle(Palette.textTertiary)
                .padding(.horizontal, Metrics.sm + 2)
                .padding(.top, Metrics.xs)
                .padding(.bottom, Metrics.xxs)
            items
            Divider().overlay(Palette.stroke).padding(.vertical, Metrics.xs)
            Label {
                Text(verbatim: Self.note(
                    menu, lifecycle, modelsFromCatalog: modelsFromCatalog, effortsFromCatalog: effortsFromCatalog))
            } icon: {
                Image(systemName: lifecycle.isSettled || lifecycle.takesChangesMidTurn ? "info.circle" : "hourglass")
            }
            .font(Typography.small)
            .foregroundStyle(Palette.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, Metrics.sm + 2)
            .padding(.bottom, Metrics.xs)
        }
        .padding(Metrics.xs + 2)
        .frame(width: 320, alignment: .leading)
        .flatLayer(
            RoundedRectangle(cornerRadius: Metrics.cardRadius, style: .continuous),
            fill: Palette.surface, stroke: Palette.strokeStrong, floating: true)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Self.title(menu))
    }

    @ViewBuilder private var items: some View {
        let enabled = lifecycle.canChooseModel
        let restartable = lifecycle.isSettled && !lifecycle.isSwitching && !lifecycle.isBusy
        switch menu {
        case .model:
            ForEach(lifecycle.models, id: \.id) { option in
                MenuChoiceRow(
                    title: CardText.plain(option.label, maxLength: AgentStore.Limits.label), value: option.id,
                    isChecked: option.id == lifecycle.model, isEnabled: enabled, onChoose: actions.chooseModel)
            }
        case .effort:
            ForEach(lifecycle.efforts, id: \.self) { effort in
                MenuChoiceRow(
                    title: effort.capitalized, value: effort, isChecked: effort == lifecycle.effort, isEnabled: enabled,
                    onChoose: actions.chooseEffort)
            }
        case .agent:
            if lifecycle.restartAvailable {
                MenuRow(
                    title: "Restart session", detail: "Runs the newer build; keeps the conversation",
                    symbol: "arrow.clockwise", isChecked: false, isEnabled: restartable, action: actions.restart)
            }
            MenuRow(
                title: "Sign in again…", detail: "If the agent says its sign-in ended", symbol: "person.badge.key",
                isChecked: false, isEnabled: true, action: actions.signIn)
        }
    }

    static func title(_ menu: ComposerMenu) -> String {
        switch menu {
        case .model: "MODEL"
        case .effort: "EFFORT"
        case .agent: "AGENT"
        }
    }

    /// What choosing does, or why nothing can be chosen yet.
    static func note(
        _ menu: ComposerMenu, _ lifecycle: SessionLifecycleModel, modelsFromCatalog: Bool = false,
        effortsFromCatalog: Bool = false
    ) -> String {
        if !lifecycle.isSettled, !lifecycle.takesChangesMidTurn {
            return "Available when the session is idle."
        }
        switch (menu, lifecycle.agent) {
        case (.model, _) where modelsFromCatalog, (.effort, _) where effortsFromCatalog:
            return appliesAtOnce
        case (.model, .claude):
            return "Switching the model restarts Claude. The conversation is kept."
        case (.effort, .claude):
            return "Changes in place, or with a quick restart that keeps the conversation."
        case (.model, _), (.effort, _):
            return "Applies to this session only."
        case (.agent, _):
            return "A restart or sign-in never loses the conversation."
        }
    }
}

/// A model or an effort in its menu.
struct MenuChoiceRow: View {
    let title: String
    let value: String
    let isChecked: Bool
    let isEnabled: Bool
    let onChoose: (String) -> Void

    var body: some View {
        MenuRow(title: title, detail: nil, symbol: nil, isChecked: isChecked, isEnabled: isEnabled, action: choose)
    }

    func choose() {
        onChoose(value)
    }
}

/// One row of a chip menu: a check for the current choice, a title and an optional detail.

struct MenuRow: View {
    let title: String
    let detail: String?
    let symbol: String?
    let isChecked: Bool
    let isEnabled: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: Metrics.sm) {
                Image(systemName: isChecked ? "checkmark" : (symbol ?? "checkmark"))
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(isChecked ? Palette.accent : Palette.textSecondary)
                    .opacity(isChecked || symbol != nil ? 1 : 0)
                    .frame(width: 14)
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: title)
                        .font(isChecked ? Typography.bodyEmphasis : Typography.body)
                        .foregroundStyle(Palette.textPrimary)
                    if let detail {
                        Text(verbatim: detail)
                            .font(Typography.small)
                            .foregroundStyle(Palette.textTertiary)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, Metrics.sm + 2)
            .padding(.vertical, 6)
            .background(
                isChecked ? Palette.accentSoft : .clear,
                in: RoundedRectangle(cornerRadius: Metrics.rowRadius, style: .continuous)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .opacity(isEnabled ? 1 : 0.5)
        .accessibilityAddTraits(isChecked ? .isSelected : [])
    }
}
