import MCProtocol
import SwiftUI

/// The permission mode chip. With `onCycle` it is a button that moves to the next mode,
/// as ⇧⇥ does.
struct ModeChip: View {
    static let cycleHelp = "⇧⇥ next mode"

    static let nextTurnNote = "next turn"

    let mode: PermissionMode
    let onCycle: (() -> Void)?
    /// The mode was narrowed mid-turn: the running turn keeps the wider one.
    var appliesNextTurn = false

    var body: some View {
        let style = PermissionModeStyle.of(mode)
        let title = appliesNextTurn ? style.title + " · " + Self.nextTurnNote : style.title
        let chip = ComposerChip(text: title, tone: ComposerChips.tone(for: mode), symbol: style.symbol)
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
