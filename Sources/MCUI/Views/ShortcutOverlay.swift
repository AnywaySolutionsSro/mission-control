import MCProtocol
import SwiftUI

/// One group of the shortcut overlay: a scope's title and its rows.
struct ShortcutGroup: Equatable, Identifiable {
    let title: String
    let rows: [Row]

    var id: String { title }

    struct Row: Equatable, Identifiable {
        let id: String
        let keys: String
        let title: String
    }

    static func title(for scope: Shortcut.Scope) -> String {
        switch scope {
        case .anywhere: "Anywhere"
        case .session: "Session"
        case .composer: "Composer"
        case .list: "Lists"
        case .approvalCard: "Approval card"
        case .transient: "What is open"
        case .thread: "Supervisor thread"
        case .proposalCard: "Proposal card"
        case .board: "Goals board"
        case .briefSheet: "Brief sheet"
        case .palette: "Command palette"
        case .memory: "Memory"
        case .noteEditor: "Editing a note"
        case .suggestions: "Suggestions"
        case .mcpServers: "MCP servers"
        case .tableViewer: "Table view"
        }
    }

    static let sessionKeysTitle = "Session 1 to \(KeyIntent.sessionKeys)"

    /// One row per action: keys that do the same thing (`j` and ↓, ⌃⇥ and ⌘]) share the
    /// first one's row, and the nth-session keys (⌥⌘1…9) share one row.
    static func rows(of shortcuts: [Shortcut]) -> [Row] {
        var rows: [Row] = []
        var rowOfIntent: [KeyIntent: Int] = [:]
        var listedSessionKeys = false
        for shortcut in shortcuts {
            if case .session = shortcut.intent {
                guard !listedSessionKeys else { continue }
                listedSessionKeys = true
                rows.append(Row(id: shortcut.id, keys: shortcut.hint + "…\(KeyIntent.sessionKeys)", title: sessionKeysTitle))
            } else if let index = rowOfIntent[shortcut.intent], rows[index].title == shortcut.title {
                rows[index] = Row(id: rows[index].id, keys: rows[index].keys + " / " + shortcut.hint, title: shortcut.title)
            } else {
                rowOfIntent[shortcut.intent] = rows.count
                rows.append(Row(id: shortcut.id, keys: shortcut.hint, title: shortcut.title))
            }
        }
        return rows
    }

    /// The order of the groups: what works anywhere, then what is nearest the keyboard.
    static let order: [Shortcut.Scope] = [
        .anywhere, .approvalCard, .transient, .composer, .session, .list, .suggestions, .thread, .proposalCard, .board, .briefSheet,
        .palette, .memory, .noteEditor, .mcpServers, .tableViewer,
    ]

    /// `shortcuts` grouped by scope, in the catalog's order of scopes and rows. With the
    /// composer's keys come the things typing does (`ShortcutCatalog.typing`).
    static func groups(of shortcuts: [Shortcut]) -> [ShortcutGroup] {
        order.compactMap { scope in
            var rows = rows(of: shortcuts.filter { $0.scope == scope })
            guard !rows.isEmpty else { return nil }
            if scope == .composer {
                rows = ShortcutCatalog.typing.map { Row(id: "typing-" + $0.keys, keys: $0.keys, title: $0.title) } + rows
            }
            return ShortcutGroup(title: title(for: scope), rows: rows)
        }
    }
}

/// The shortcut overlay (`?` on a list, ⌘/ anywhere): every shortcut that works where focus
/// was when it opened, grouped by where it works. ↑ / ↓ and the Page keys scroll it; Escape,
/// ⌘/ or a click outside closes it.
struct ShortcutOverlay: View {
    let groups: [ShortcutGroup]
    /// How many rows the list is scrolled down (↑ / ↓ and the Page keys).
    let scrolledRows: Int
    let onClose: () -> Void

    /// The height of one row with its spacing: what one ↓ scrolls.
    static let rowStep: CGFloat = 28

    static let width: CGFloat = 720

    /// Two columns: the keys that work anywhere, then every other group.
    nonisolated static func columns(_ groups: [ShortcutGroup]) -> [[ShortcutGroup]] {
        [Array(groups.prefix(1)), Array(groups.dropFirst())].filter { !$0.isEmpty }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.lg) {
            HStack {
                Text(verbatim: "Keyboard shortcuts")
                    .font(Typography.title)
                    .foregroundStyle(Palette.textPrimary)
                Spacer(minLength: Metrics.sm)
                Button(action: onClose) { PillLabel(title: "Close", symbol: nil, key: ShortcutCatalog.hint(for: .cancel)) }
                    .buttonStyle(PillStyle(kind: .quiet))
            }
            ScrollView {
                HStack(alignment: .top, spacing: Metrics.xl) {
                    ForEach(Array(Self.columns(groups).enumerated()), id: \.offset) { _, column in
                        VStack(alignment: .leading, spacing: Metrics.lg) {
                            ForEach(column) { group in
                                ShortcutGroupView(group: group)
                            }
                        }
                    }
                }
            }
            .scrollPosition(.constant(ScrollPosition(y: CGFloat(scrolledRows) * Self.rowStep)))
        }
        .padding(Metrics.xl)
        .frame(width: Self.width)
        .frame(maxHeight: 560)
        .flatLayer(
            RoundedRectangle(cornerRadius: Metrics.cardRadius, style: .continuous),
            fill: Palette.surface, stroke: Palette.strokeStrong, floating: true)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Keyboard shortcuts")
    }
}

struct ShortcutGroupView: View {
    let group: ShortcutGroup

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.sm) {
            SectionLabel(title: group.title)
            ForEach(group.rows) { row in
                HStack(spacing: Metrics.sm) {
                    Text(verbatim: row.title)
                        .font(Typography.secondary)
                        .foregroundStyle(Palette.textPrimary)
                        .lineLimit(1)
                    Spacer(minLength: Metrics.sm)
                    KeyCap(label: row.keys)
                }
                .accessibilityElement(children: .combine)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The overlay over the window while it is open, on a backdrop that closes it on a click.
struct ShortcutOverlayHost: View {
    let model: AppModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            if model.isShowingShortcuts {
                Color.black.opacity(0.28)
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture(perform: model.closeShortcuts)
                    .accessibilityHidden(true)
                ShortcutOverlay(
                    groups: ShortcutGroup.groups(of: model.activeShortcuts),
                    scrolledRows: model.focusState.shortcutsScroll, onClose: model.closeShortcuts)
                    .transition(CommandMotion.transition(reduceMotion: reduceMotion))
            }
        }
        .animation(CommandMotion.animation(reduceMotion: reduceMotion), value: model.isShowingShortcuts)
    }
}
