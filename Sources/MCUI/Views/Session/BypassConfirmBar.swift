import MCProtocol
import SwiftUI

/// "Allow everything?" asked in the composer before the mode switch is sent.
struct BypassConfirmation {
    let confirm: () -> Void
    let cancel: () -> Void
    /// Tab moved the keyboard to the bar: Return confirms, Escape keeps the mode.
    var isFocused = false
}

/// Above the chips while "Allow everything" waits for a yes: what it means, and the two
/// answers. ⇧⇥ again moves past it. Tab moves the keyboard from the composer to the bar;
/// there Return confirms and Escape keeps the mode, and the bar shows both keys.
struct BypassConfirmBar: View {
    static let title = "Switch to Allow everything?"
    static let switchTitle = "Allow everything"
    static let keepTitle = "Keep current mode"

    /// The key that moves the keyboard to the bar.
    static let reachKey = KeyInput.tab.display

    let confirmation: BypassConfirmation

    /// The catalog's key for an answer, while the bar has the keyboard.
    static func key(_ intent: KeyIntent, focused: Bool) -> String? {
        focused ? ShortcutCatalog.hint(for: intent) : nil
    }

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
            if !confirmation.isFocused {
                KeyCap(label: Self.reachKey).help("Tab moves the keyboard here")
            }
            Button(action: confirmation.cancel) {
                PillLabel(title: Self.keepTitle, symbol: nil, key: Self.key(.cancel, focused: confirmation.isFocused))
            }
            .buttonStyle(PillStyle(kind: .quiet))
            Button(action: confirmation.confirm) {
                PillLabel(
                    title: Self.switchTitle, symbol: style.symbol, key: Self.key(.confirm, focused: confirmation.isFocused))
            }
            .buttonStyle(PillStyle(kind: .deny))
        }
        .padding(Metrics.sm)
        .background(Palette.dangerSoft, in: RoundedRectangle(cornerRadius: Metrics.rowRadius, style: .continuous))
        .focusRing(confirmation.isFocused, shape: RoundedRectangle(cornerRadius: Metrics.rowRadius, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Self.title)
    }
}
