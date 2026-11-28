import MCProtocol
import SwiftUI

/// The sessions list folded into a narrow rail while a session is open: one initials tile
/// per session, the open one in the accent, an amber dot on any that waits on you. The
/// button on top unfolds the full sessions list again.
struct SessionRail: View {
    let sessions: [SessionRowModel]
    let selectedID: String?
    let onSelect: (String) -> Void
    let onShowList: () -> Void

    static let width: CGFloat = 76
    static let tileSize: CGFloat = Metrics.sidebarRailItem

    var body: some View {
        VStack(spacing: Metrics.md) {
            Button(action: showList) {
                Image(systemName: "sidebar.left")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(SidebarInk(rest: Palette.textSecondary))
                    .frame(width: Self.tileSize, height: Self.tileSize)
            }
            .buttonStyle(SidebarHoverStyle(target: .area(.sessions), highlight: .row(isSelected: false, isExpanded: false)))
            .help("Show all sessions")
            .accessibilityLabel(Text(verbatim: "Show all sessions"))

            Rectangle()
                .fill(Palette.stroke)
                .frame(width: Metrics.xxl, height: 1)

            ScrollView(.vertical) {
                VStack(spacing: Metrics.sm + 2) {
                    ForEach(sessions) { row in
                        SessionRailTile(row: row, isSelected: row.id == selectedID, onSelect: onSelect)
                    }
                }
                .padding(.vertical, Metrics.xxs)
            }
            .scrollIndicators(.never)
        }
        .padding(.vertical, Metrics.lg + 2)
        .frame(width: Self.width)
        .frame(maxHeight: .infinity, alignment: .top)
        .flatLayer(RoundedRectangle(cornerRadius: Metrics.layerRadius, style: .continuous), fill: Layers.rail)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(verbatim: "Sessions"))
    }

    func showList() {
        onShowList()
    }
}

/// One session in the rail: its initials in the agent's tint (accent when open), with an
/// amber dot while it waits on you. The tooltip names it in full.
struct SessionRailTile: View {
    let row: SessionRowModel
    let isSelected: Bool
    let onSelect: (String) -> Void

    var body: some View {
        Button(action: select) {
            Text(verbatim: Self.initials(of: row.name))
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(Self.ink(agent: row.agent, isSelected: isSelected))
                .frame(width: SessionRail.tileSize, height: SessionRail.tileSize)
                .background(Self.rest(isSelected: isSelected), in: tileShape)
                .overlay(alignment: .topTrailing) {
                    if row.status == .waitingOnMe {
                        Circle()
                            .fill(Palette.signal)
                            .frame(width: 10, height: 10)
                            .overlay(Circle().strokeBorder(Palette.canvas, lineWidth: 2))
                            .offset(x: 2, y: -2)
                    }
                }
        }
        .buttonStyle(SidebarHoverStyle(target: .session(row.id), highlight: .row(isSelected: isSelected, isExpanded: false)))
        .help(Self.tooltip(for: row))
        .accessibilityLabel(Text(verbatim: Self.tooltip(for: row)))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var tileShape: RoundedRectangle {
        RoundedRectangle(cornerRadius: Metrics.rowRadius, style: .continuous)
    }

    func select() {
        onSelect(row.id)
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

    /// The tile's resting fill under the hover highlight: a soft neutral, or nothing when
    /// open (the selection's accent shows through).
    static func rest(isSelected: Bool) -> Color {
        isSelected ? .clear : Palette.neutralSoft
    }

    /// "atelier-7f3a · Claude · waiting on you".
    static func tooltip(for row: SessionRowModel) -> String {
        [row.name, AgentBadge.style(for: row.agent).label, StatusChip.style(for: row.status).label]
            .joined(separator: " · ")
    }
}
