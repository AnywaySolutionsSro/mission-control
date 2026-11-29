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
    /// The model menu's rows: the session catalog's models, or the agent's.
    var models: [AgentModelOption]
    /// The rows are the session's own (a structured session): a change applies at once.
    var fromCatalog = false

    init(
        lifecycle: SessionLifecycleModel, open: ComposerMenu?, actions: ComposerMenuActions,
        models: [AgentModelOption]? = nil, fromCatalog: Bool = false
    ) {
        self.lifecycle = lifecycle
        self.open = open
        self.actions = actions
        self.models = models ?? lifecycle.models
        self.fromCatalog = fromCatalog
    }
}

/// "Allow everything?" asked in the composer before the mode switch is sent.
struct BypassConfirmation {
    let confirm: () -> Void
    let cancel: () -> Void
}

/// The permission mode chip. With `onCycle` it is a button that moves to the next mode,
/// as ⇧⇥ does.
struct ModeChip: View {
    static let cycleHelp = "⇧⇥ next mode"

    let mode: PermissionMode
    let onCycle: (() -> Void)?

    var body: some View {
        let style = PermissionModeStyle.of(mode)
        let chip = ComposerChip(text: style.title, tone: ComposerChips.tone(for: mode), symbol: style.symbol)
        if let onCycle {
            Button(action: onCycle) { chip.contentShape(Capsule()) }
                .buttonStyle(.plain)
                .help(style.title + ": " + style.explanation + " " + Self.cycleHelp)
                .accessibilityLabel("Permission mode: " + style.title)
                .accessibilityHint(Self.cycleHelp)
        } else {
            chip.help(style.title + ": " + style.explanation)
        }
    }
}

/// Above the chips while "Allow everything" waits for a yes: what it means, and the two
/// answers. ⇧⇥ again moves past it.
struct BypassConfirmBar: View {
    static let title = "Switch to Allow everything?"
    static let switchTitle = "Allow everything"
    static let keepTitle = "Keep current mode"

    let confirmation: BypassConfirmation

    var body: some View {
        let style = PermissionModeStyle.of(.bypass)
        HStack(spacing: Metrics.sm) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Palette.danger)
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: Self.title).font(Typography.bodyEmphasis).foregroundStyle(Palette.textPrimary)
                Text(verbatim: style.explanation)
                    .font(Typography.small)
                    .foregroundStyle(Palette.textSecondary)
            }
            Spacer(minLength: Metrics.sm)
            Button(action: confirmation.cancel) { PillLabel(title: Self.keepTitle, symbol: nil, key: nil) }
                .buttonStyle(PillStyle(kind: .quiet))
            Button(action: confirmation.confirm) {
                PillLabel(title: Self.switchTitle, symbol: style.symbol, key: nil)
            }
            .buttonStyle(PillStyle(kind: .deny))
        }
        .padding(Metrics.sm)
        .background(Palette.dangerSoft, in: RoundedRectangle(cornerRadius: Metrics.rowRadius, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Self.title)
    }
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
    /// The model rows (`ComposerMenus.models`).
    let models: [AgentModelOption]
    /// The rows are the session's own: a change applies without a restart.
    var fromCatalog = false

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
                Text(verbatim: Self.note(menu, lifecycle, fromCatalog: fromCatalog))
            } icon: {
                Image(systemName: lifecycle.isSettled ? "info.circle" : "hourglass")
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
        let enabled = lifecycle.isSettled && !lifecycle.isSwitching && !lifecycle.isBusy
        switch menu {
        case .model:
            ForEach(models, id: \.id) { option in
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
                    symbol: "arrow.clockwise", isChecked: false, isEnabled: enabled, action: actions.restart)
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
    static func note(_ menu: ComposerMenu, _ lifecycle: SessionLifecycleModel, fromCatalog: Bool = false) -> String {
        if !lifecycle.isSettled {
            return "Available when the session is idle."
        }
        switch (menu, lifecycle.agent) {
        case (.model, _) where fromCatalog, (.effort, _) where fromCatalog:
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
