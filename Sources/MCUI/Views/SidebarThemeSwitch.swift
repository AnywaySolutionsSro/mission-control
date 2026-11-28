import SwiftUI

/// The theme, right in the sidebar: System, Dark or Light. It is the same choice as
/// Settings → General (`AppSettings.appearance`), so it is saved and applies to every
/// window at once.
///
/// Expanded it is a labelled row of three icons with the current one in the accent; in the
/// rail it is the current theme's icon, and a click moves on to the next one.
struct SidebarThemeSwitch: View {
    static let height: CGFloat = 30

    @Bindable var settings: AppSettings
    let isExpanded: Bool

    var body: some View {
        ZStack(alignment: .leading) {
            HStack(spacing: Metrics.sm) {
                Text(verbatim: "Theme")
                    .font(Typography.small)
                    .foregroundStyle(SidebarInk(rest: Palette.textTertiary, hovered: Palette.textSecondary))
                    .lineLimit(1)
                    .fixedSize()
                Spacer(minLength: Metrics.sm)
                HStack(spacing: 2) {
                    ForEach(AppearanceChoice.allCases) { choice in
                        ThemeSegment(choice: choice, isSelected: choice == settings.appearance, onSelect: select)
                    }
                }
                .padding(2)
                .background(Palette.neutralSoft, in: Capsule())
                .overlay(Capsule().strokeBorder(Palette.stroke, lineWidth: 1))
            }
            .padding(.horizontal, Metrics.md)
            .opacity(isExpanded ? 1 : 0)
            .allowsHitTesting(isExpanded)
            Button(action: cycle) {
                Image(systemName: settings.appearance.symbol)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Palette.accent)
                    .frame(width: Metrics.sidebarRailItem, height: Self.height)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .opacity(isExpanded ? 0 : 1)
            .allowsHitTesting(!isExpanded)
        }
        .frame(maxWidth: .infinity, minHeight: Self.height, maxHeight: Self.height, alignment: .leading)
        .sidebarHover(.theme, highlight: .row(isSelected: false, isExpanded: isExpanded))
        .help(Self.help(settings.appearance))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(verbatim: "Theme"))
        .accessibilityValue(Text(verbatim: settings.appearance.title))
    }

    func select(_ choice: AppearanceChoice) {
        settings.appearance = choice
    }

    /// The rail's one button: System → Dark → Light → System.
    func cycle() {
        settings.appearance = Self.next(after: settings.appearance)
    }

    static func next(after choice: AppearanceChoice) -> AppearanceChoice {
        let all = AppearanceChoice.allCases
        let index = all.firstIndex(of: choice) ?? 0
        return all[(index + 1) % all.count]
    }

    static func help(_ choice: AppearanceChoice) -> String {
        "Theme: \(choice.title)"
    }
}

/// One theme in the switch: its icon, in the accent on an accent tile while it is the choice.
struct ThemeSegment: View {
    let choice: AppearanceChoice
    let isSelected: Bool
    let onSelect: (AppearanceChoice) -> Void

    var body: some View {
        Button(action: select) {
            Image(systemName: choice.symbol)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(isSelected ? AnyShapeStyle(Palette.accent) : AnyShapeStyle(SidebarInk(rest: Palette.textTertiary)))
                .frame(width: 28, height: 20)
                .background(isSelected ? Palette.accentSoft : .clear, in: Capsule())
                .overlay(Capsule().strokeBorder(isSelected ? Palette.accent.opacity(0.45) : .clear, lineWidth: 1))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(choice.title)
        .accessibilityLabel(Text(verbatim: choice.title))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    func select() {
        onSelect(choice)
    }
}
