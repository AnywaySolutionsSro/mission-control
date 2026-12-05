import SwiftUI

// MARK: - Keycap

/// A small key hint, such as `A` or `⌘N`.
struct KeyCap: View {
    let label: String

    var body: some View {
        Text(verbatim: label)
            .font(Typography.keycap)
            .foregroundStyle(.secondary)
            .frame(minWidth: Metrics.keycapSize, minHeight: Metrics.keycapSize)
            .padding(.horizontal, Metrics.xxs)
            .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(.tertiary, lineWidth: 1))
    }
}

// MARK: - Pill buttons

/// Large pill buttons: `primary` is filled blue, `approve` filled green, `deny` a red tint,
/// `outline` is stroked, `quiet` is bare text.
struct PillStyle: ButtonStyle {
    enum Kind: CaseIterable {
        case primary, approve, deny, outline, quiet
    }

    let kind: Kind

    func makeBody(configuration: Configuration) -> some View {
        PillBody(kind: kind, isPressed: configuration.isPressed) { configuration.label }
    }

    static func pressedOpacity(_ pressed: Bool) -> Double {
        pressed ? 0.75 : 1
    }

    /// Disabled pills fade so an unavailable action never looks clickable.
    static func enabledOpacity(_ enabled: Bool) -> Double {
        enabled ? 1 : 0.35
    }

    static func foreground(_ kind: Kind) -> Color {
        switch kind {
        case .primary, .approve: Palette.primaryText
        case .deny: Palette.danger
        case .outline: Palette.textPrimary
        case .quiet: Palette.textSecondary
        }
    }

    static func fill(_ kind: Kind) -> Color {
        switch kind {
        case .primary: Palette.primaryFill
        case .approve: Palette.approveFill
        case .deny: Palette.dangerSoft
        case .outline, .quiet: .clear
        }
    }

    static func border(_ kind: Kind) -> Color {
        switch kind {
        case .deny: Palette.danger.opacity(0.35)
        case .outline: Palette.strokeStrong
        case .primary, .approve, .quiet: .clear
        }
    }
}

/// The pill itself; a view so it can read whether the button is enabled.
private struct PillBody<Label: View>: View {
    @Environment(\.isEnabled) private var isEnabled
    let kind: PillStyle.Kind
    let isPressed: Bool
    @ViewBuilder let label: Label

    var body: some View {
        label
            .font(Typography.button)
            .foregroundStyle(PillStyle.foreground(kind))
            .padding(.horizontal, kind == .quiet ? Metrics.sm : Metrics.md + 2)
            .frame(height: Metrics.pillHeight)
            .background(PillStyle.fill(kind), in: Capsule())
            .overlay(Capsule().strokeBorder(PillStyle.border(kind), lineWidth: 1))
            .opacity(PillStyle.pressedOpacity(isPressed) * PillStyle.enabledOpacity(isEnabled))
            .scaleEffect(Interaction.pressedScale(isPressed))
            .contentShape(Capsule())
    }
}

/// A pill label: icon, title and an optional key hint.
struct PillLabel: View {
    let title: String
    let symbol: String?
    let key: String?

    var body: some View {
        HStack(spacing: Metrics.sm) {
            if let symbol {
                Image(systemName: symbol).font(.system(size: 12, weight: .bold))
            }
            Text(verbatim: title)
            if let key {
                KeyCap(label: key)
            }
        }
    }
}

// MARK: - Labels

/// An uppercase, tracked section label such as PROJECTS.
struct SectionLabel: View {
    let title: String

    var body: some View {
        Text(verbatim: title.uppercased())
            .font(Typography.section)
            .tracking(Typography.sectionTracking)
            .foregroundStyle(Palette.textTertiary)
    }
}

/// The key legend: `j k move · y approve · a for the session · n deny · r reply`. The keys are the shortcut
/// catalog's, so the legend names what the router does.
struct KeyLegend: View {
    static let actions: [(intents: [KeyIntent], label: String)] = [
        ([.moveNext, .movePrevious], "move"), ([.approvalAllow], "approve"),
        ([.approvalAllowForSession], "for the session"), ([.approvalDeny], "deny"), ([.reply], "reply"),
    ]

    static let entries: [(keys: String, label: String)] = actions.map { action in
        (action.intents.compactMap(ShortcutCatalog.hint(for:)).joined(separator: " ").lowercased(), action.label)
    }

    var body: some View {
        HStack(spacing: Metrics.md) {
            ForEach(Self.entries, id: \.keys) { entry in
                HStack(spacing: Metrics.xs) {
                    Text(verbatim: entry.keys)
                        .font(Typography.monoSmall.weight(.semibold))
                        .foregroundStyle(Palette.textSecondary)
                    Text(verbatim: entry.label)
                        .font(Typography.small)
                        .foregroundStyle(Palette.textTertiary)
                }
            }
        }
    }
}

// MARK: - Header

/// The header of each area: a large title, a subtitle line, search and New session.
struct AreaHeader<Subtitle: View>: View {
    @Bindable var model: AppModel
    let title: String
    /// One slim line (the Sessions page, SES1): the title and subtitle side by side.
    var isCompact = false
    @ViewBuilder let subtitle: Subtitle

    var body: some View {
        if isCompact {
            compact
        } else {
            tall
        }
    }

    private var compact: some View {
        HStack(alignment: .center, spacing: Metrics.md) {
            Text(verbatim: title)
                .font(Typography.title.weight(.semibold))
                .foregroundStyle(Palette.textPrimary)
                .fixedSize()
            subtitle
                .font(Typography.secondary)
                .lineLimit(1)
            Spacer(minLength: Metrics.md)
            SearchField(model: model)
            NewSessionButton(model: model)
                .fixedSize()
        }
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isHeader)
    }

    private var tall: some View {
        HStack(alignment: .top, spacing: Metrics.lg) {
            VStack(alignment: .leading, spacing: Metrics.xs) {
                Text(verbatim: title)
                    .font(Typography.display)
                    .foregroundStyle(Palette.textPrimary)
                subtitle
                    .font(Typography.bodyEmphasis)
            }
            Spacer(minLength: Metrics.lg)
            HStack(spacing: Metrics.md) {
                SearchField(model: model)
                NewSessionButton(model: model)
                    // Home's column is narrower: the label never wraps.
                    .fixedSize()
            }
        }
    }
}

/// The search pill. `/` or `⌘F` focuses it; Escape clears it.
struct SearchField: View {
    @Bindable var model: AppModel
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: Metrics.sm) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(Palette.textTertiary)
            TextField("Search sessions, commands", text: $model.query)
                .textFieldStyle(.plain)
                .font(Typography.body)
                .foregroundStyle(Palette.textPrimary)
                .focused($focused)
                .onChange(of: focused, reportFocus)
                .onDisappear(perform: endEditing)
            KeyCap(label: "/")
        }
        .padding(.horizontal, Metrics.md)
        .frame(width: Metrics.searchWidth, height: Metrics.pillHeight + 4)
        .flatLayer(Capsule())
        .overlay(Capsule().strokeBorder(Interaction.focusRing(isFocused: focused, rest: .clear), lineWidth: 1.5))
        .onChange(of: model.searchFocusToken, focus)
    }

    func focus() {
        focused = true
    }

    func reportFocus() {
        model.setEditing(.search, focused)
    }

    func endEditing() {
        model.setEditing(.search, false)
    }
}

/// "New session ⌘N". The shortcut itself lives in `KeyMap`, so it obeys the same
/// guards as every other key (not while replying or typing).
struct NewSessionButton: View {
    let model: AppModel

    var body: some View {
        Button(action: model.beginNewSession) {
            HStack(spacing: Metrics.sm) {
                Image(systemName: "plus").font(.system(size: 12, weight: .bold))
                Text("New session")
                KeyCap(label: "⌘N")
            }
            .font(Typography.button)
            .foregroundStyle(Palette.textPrimary)
            .padding(.horizontal, Metrics.md + 2)
            .frame(height: Metrics.pillHeight + 4)
            .flatLayer(Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }
}

/// Relative age that re-renders on its own as the model's clock ticks.
struct AgeText: View {
    let model: AppModel
    let since: Date
    var prefix = ""

    var body: some View {
        Text(verbatim: prefix + Age.format(from: since, to: model.now))
    }
}
