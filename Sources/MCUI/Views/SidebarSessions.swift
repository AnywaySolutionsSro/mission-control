import MCProtocol
import SwiftUI

/// How a session reads in the sidebar, as plain values: its status dot, and a short note
/// only when it says more than the dot (waiting on you, work in the background).
enum SidebarSessionLook {
    /// Amber waits on you, blue works, red failed, green is done, idle stays quiet.
    static func dot(for row: SessionRowModel) -> Color {
        switch row.status {
        case .waitingOnMe, .interrupted: Palette.signal
        case .errored: Palette.danger
        case .working: Palette.accent
        case .done: Palette.success
        case .idle where row.showsBackground: Palette.textSecondary
        case .idle, .unknown: Palette.textTertiary.opacity(0.5)
        }
    }

    /// "needs you" in amber, or the background work's count; nil when the dot says it all.
    static func note(for row: SessionRowModel) -> (text: String, tone: ChipTone, symbol: String?)? {
        if row.status == .waitingOnMe { return ("needs you", .signal, nil) }
        if row.showsBackground { return ("\(row.backgroundTasks.count)", .neutral, "ellipsis") }
        return nil
    }

    /// "atelier-7f3a · Claude · waiting on you".
    static func tooltip(for row: SessionRowModel) -> String {
        let status = StatusChip.style(for: row.status, background: row.showsBackground ? row.backgroundTasks.count : 0)
        return [row.name, AgentBadge.style(for: row.agent).label, status.label].joined(separator: " · ")
    }
}

/// The current project's sessions under its row: indented, one line each. In the rail each
/// is a small tile under the project's badge, so the rail stays the quick switcher.
struct SidebarProjectSessions: View {
    let model: AppModel
    let rows: [SessionRowModel]
    let isExpanded: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.xxs) {
            ForEach(rows) { row in
                SidebarSessionRow(
                    model: model, row: row,
                    isSelected: model.isShowingSession && model.selection.sessionId == row.id,
                    isExpanded: isExpanded
                )
            }
        }
    }
}

/// One session under its project: status dot, short name and a note. Opens it.
struct SidebarSessionRow: View {
    static let height: CGFloat = 30

    let model: AppModel
    let row: SessionRowModel
    let isSelected: Bool
    let isExpanded: Bool

    var body: some View {
        Button(action: open) {
            ZStack(alignment: .leading) {
                line.opacity(isExpanded ? 1 : 0)
                SessionRailTile(row: row, isSelected: isSelected)
                    .frame(width: Metrics.sidebarRailItem)
                    .opacity(isExpanded ? 0 : 1)
            }
            .frame(height: Self.height)
        }
        .buttonStyle(SidebarHoverStyle(
            target: .session(row.id),
            highlight: .row(isSelected: isSelected, isExpanded: isExpanded)
        ))
        .help(SidebarSessionLook.tooltip(for: row))
        .accessibilityLabel(Text(verbatim: SidebarSessionLook.tooltip(for: row)))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .contextMenu(menuItems: menu)
    }

    func menu() -> SessionContextMenu {
        SessionContextMenu(model: model, sessionId: row.id)
    }

    /// Indented under the project's name, its dot where the name starts.
    private var line: some View {
        HStack(spacing: Metrics.sm) {
            Circle()
                .fill(SidebarSessionLook.dot(for: row))
                .frame(width: Metrics.dotSize, height: Metrics.dotSize)
            Text(verbatim: row.shortName)
                .font(SessionNameStyle.font(row, mono: Typography.monoSmall, text: Typography.small))
                .foregroundStyle(SidebarInk(rest: isSelected ? Palette.textPrimary : Palette.textSecondary))
                .lineLimit(1)
                .truncationMode(SessionNameStyle.truncation(row))
            Spacer(minLength: Metrics.xs)
            SidebarSessionNote(row: row)
        }
        .padding(.leading, Self.indent)
        .padding(.trailing, Metrics.md)
    }

    /// The project's name starts after its badge: the sessions' dots line up under it.
    static let indent: CGFloat = (Metrics.sidebarRailItem - ProjectRow.badgeSize) / 2 + ProjectRow.badgeSize
        + Metrics.sm + 2 + 1

    func open() {
        model.switchToSession(row.id)
    }
}

/// The note beside a session: "needs you" in amber, or its background work.
struct SidebarSessionNote: View {
    let row: SessionRowModel

    var body: some View {
        if let note = SidebarSessionLook.note(for: row) {
            HStack(spacing: 3) {
                if let symbol = note.symbol {
                    Image(systemName: symbol).font(.system(size: 8, weight: .bold))
                }
                Text(verbatim: note.text).font(Typography.small.weight(.semibold))
            }
            .foregroundStyle(note.tone.foreground)
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .background(note.tone.background, in: Capsule())
            .fixedSize()
        }
    }
}

/// A session in the rail: its initials on a small round tile in the agent's tint (the accent when
/// open), an amber dot while it waits on you. The tooltip names it in full.
struct SessionRailTile: View {
    static let size: CGFloat = 22

    let row: SessionRowModel
    let isSelected: Bool

    var body: some View {
        // Round, so a session never reads as one of the square project badges above it.
        let tile = Circle()
        Text(verbatim: Self.initials(of: row.shortName))
            .font(.system(size: 9, weight: .bold))
            .foregroundStyle(SidebarInk(rest: Self.ink(agent: row.agent, isSelected: isSelected), hovered: Self.hoverInk(isSelected: isSelected)))
            .frame(width: Self.size, height: Self.size)
            .background(Self.rest(isSelected: isSelected), in: tile)
            .overlay(tile.strokeBorder(Self.hairline(isSelected: isSelected), lineWidth: 1))
            .overlay(alignment: .topTrailing) {
                Circle()
                    .fill(SidebarSessionLook.dot(for: row))
                    .frame(width: Metrics.dotSize + 1, height: Metrics.dotSize + 1)
                    .overlay(Circle().strokeBorder(Palette.canvas, lineWidth: 1.5))
                    .offset(x: 3, y: -3)
                    .opacity(Self.showsDot(row) ? 1 : 0)
            }
    }

    /// The corner dot only when the session wants a look: waiting, working or failed.
    static func showsDot(_ row: SessionRowModel) -> Bool {
        [.waitingOnMe, .interrupted, .working, .errored].contains(row.status)
    }

    /// Up to two letters: the first of the name's first two words (`fix-ci` → `FC`), or the
    /// first two of a single word (`7f3a` → `7F`); `?` for a name with no letters or digits.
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

    /// The initials under the pointer: brighter; the open one keeps its accent.
    static func hoverInk(isSelected: Bool) -> Color {
        isSelected ? Palette.accent : Palette.textPrimary
    }

    /// A soft neutral, or nothing when open (the selection's accent shows through).
    static func rest(isSelected: Bool) -> Color {
        isSelected ? .clear : Palette.neutralSoft
    }

    /// No hairline when open, where the selection's tint frames it.
    static func hairline(isSelected: Bool) -> Color {
        isSelected ? .clear : Palette.stroke
    }
}
