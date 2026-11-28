import SwiftUI

/// How glass surfaces render. Liquid Glass renders blank offscreen, so snapshot
/// tests switch to `.material`, a translucent material with the same shape.
public enum GlassRendering: Sendable {
    case liquid, material
}

extension EnvironmentValues {
    @Entry public var glassRendering: GlassRendering = .liquid
}

/// A Liquid Glass surface in `shape`, or its material stand-in.
struct GlassSurface<S: InsettableShape>: ViewModifier {
    @Environment(\.glassRendering) private var rendering
    let shape: S
    let interactive: Bool

    func body(content: Content) -> some View {
        switch rendering {
        case .liquid:
            content.glassEffect(interactive ? .regular.interactive() : .regular, in: shape)
        case .material:
            content
                .background(.ultraThinMaterial, in: shape)
                .overlay(shape.strokeBorder(Palette.stroke, lineWidth: 1))
        }
    }
}

extension View {
    func mcGlass(in shape: some InsettableShape, interactive: Bool = false) -> some View {
        modifier(GlassSurface(shape: shape, interactive: interactive))
    }
}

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

/// The key legend: `j k move · a approve · d deny · r reply`.
struct KeyLegend: View {
    static let entries: [(keys: String, label: String)] = [
        ("j k", "move"), ("a", "approve"), ("d", "deny"), ("r", "reply"),
    ]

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
    @ViewBuilder let subtitle: Subtitle

    var body: some View {
        HStack(alignment: .top, spacing: Metrics.lg) {
            VStack(alignment: .leading, spacing: Metrics.xs) {
                Text(verbatim: title)
                    .font(Typography.display)
                    .foregroundStyle(Palette.textPrimary)
                subtitle
                    .font(Typography.bodyEmphasis)
            }
            Spacer(minLength: Metrics.lg)
            GlassEffectContainer(spacing: Metrics.md) {
                HStack(spacing: Metrics.md) {
                    SearchField(model: model)
                    NewSessionButton(model: model)
                }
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
        .mcGlass(in: Capsule())
        .overlay(Capsule().strokeBorder(Self.focusRing(focused), lineWidth: 1.5))
        .onChange(of: model.searchFocusToken, focus)
    }

    /// A blue ring while the field has the keyboard.
    static func focusRing(_ focused: Bool) -> Color {
        focused ? Palette.accent.opacity(0.7) : .clear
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
            .mcGlass(in: Capsule(), interactive: true)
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
