import MCProtocol
import SwiftUI

/// A session in the sidebar's rail: its initials on a small tile in the agent's tint (the
/// accent when open), with an amber dot while it waits on you. The rail is the one quick
/// switcher, whether a session is open or not; the tooltip names the session in full.
struct SessionRailTile: View {
    static let size: CGFloat = 28

    let row: SessionRowModel
    let isSelected: Bool

    var body: some View {
        let tile = RoundedRectangle(cornerRadius: Metrics.rowRadius - 1, style: .continuous)
        Text(verbatim: Self.initials(of: row.name))
            .font(.system(size: 11, weight: .bold))
            .foregroundStyle(SidebarInk(rest: Self.ink(agent: row.agent, isSelected: isSelected), hovered: Self.hoverInk(isSelected: isSelected)))
            .frame(width: Self.size, height: Self.size)
            .background(Self.rest(isSelected: isSelected), in: tile)
            .overlay(tile.strokeBorder(Self.hairline(isSelected: isSelected), lineWidth: 1))
            .overlay(alignment: .topTrailing) {
                Circle()
                    .fill(Palette.signal)
                    .frame(width: Metrics.dotSize + 2, height: Metrics.dotSize + 2)
                    .overlay(Circle().strokeBorder(Palette.canvas, lineWidth: 1.5))
                    .offset(x: 3, y: -3)
                    .opacity(row.status == .waitingOnMe ? 1 : 0)
            }
    }

    /// Up to two letters: the first of the name's first two words (`atelier-7f3a` → `A7`),
    /// or the first two of a single word; `?` for a name with no letters or digits.
    static func initials(of name: String) -> String {
        let words = name.split { !$0.isLetter && !$0.isNumber }
        let letters: [Character] = switch words.count {
        case 0: ["?"]
        case 1: Array(words[0].prefix(2))
        default: [words[0].first, words[1].first].compactMap { $0 }
        }
        return String(letters).uppercased()
    }

    /// The initials' colour: the accent when open, else the agent's identity tint.
    static func ink(agent: AgentKind, isSelected: Bool) -> Color {
        isSelected ? Palette.accent : AgentBadge.style(for: agent).tone.foreground
    }

    /// The initials under the pointer: brighter, the open one keeps its accent.
    static func hoverInk(isSelected: Bool) -> Color {
        isSelected ? Palette.accent : Palette.textPrimary
    }

    /// The tile's resting fill under the row's highlight: a soft neutral, or nothing when
    /// open (the selection's accent shows through).
    static func rest(isSelected: Bool) -> Color {
        isSelected ? .clear : Palette.neutralSoft
    }

    /// The tile's hairline: none when open, where the selection's tint frames it.
    static func hairline(isSelected: Bool) -> Color {
        isSelected ? .clear : Palette.stroke
    }

    /// "atelier-7f3a · Claude · waiting on you".
    static func tooltip(for row: SessionRowModel) -> String {
        [row.name, AgentBadge.style(for: row.agent).label, StatusChip.style(for: row.status).label]
            .joined(separator: " · ")
    }
}
