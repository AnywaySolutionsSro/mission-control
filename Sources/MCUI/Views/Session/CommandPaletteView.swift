import AppKit
import MCProtocol
import SwiftUI

/// The command palette (⌘K) over the open session: a field, then the session's commands in
/// sections (Octopod, Commands, Skills, Agents). ↑/↓ move, Return chooses, Escape, a click
/// outside or the field losing the keyboard closes it; Tab stays in it. No row is highlighted
/// until the user types or moves. Each row says what
/// it does; a row that changes the user's settings says so, and one that needs a terminal
/// is marked. When more rows match than are shown, the list says how many.
struct CommandPaletteView: View {
    let state: PaletteState
    let actions: PaletteActions

    static let width: CGFloat = 560
    static let listHeight: CGFloat = 340

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: Metrics.sm) {
                Image(systemName: "command").foregroundStyle(Palette.textTertiary)
                PaletteField(
                    text: state.query, placeholder: Self.placeholder(state),
                    actions: PaletteFieldActions(
                        onChange: actions.setQuery, onSubmit: actions.chooseHighlighted, onCancel: actions.close,
                        onMove: actions.move, onEnd: actions.close, onAsk: actions.ask))
                    .frame(height: 22)
            }
            .padding(Metrics.md)
            Divider()
            list
            if state.hidden > 0 {
                Text(verbatim: Self.moreText(state.hidden))
                    .font(Typography.small)
                    .foregroundStyle(Palette.textTertiary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, Metrics.md)
                    .padding(.bottom, Metrics.sm)
            }
        }
        .frame(width: Self.width)
        .flatLayer(
            RoundedRectangle(cornerRadius: Metrics.cardRadius, style: .continuous),
            fill: Palette.surface, stroke: Palette.strokeStrong, floating: true)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Command palette")
    }

    @ViewBuilder private var list: some View {
        if state.rows.isEmpty {
            Text(verbatim: "No command matches.")
                .font(Typography.secondary)
                .foregroundStyle(Palette.textSecondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(Metrics.md)
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: Metrics.xxs) {
                        ForEach(Array(state.rows.enumerated()), id: \.element.id) { index, row in
                            if Self.startsSection(at: index, in: state.rows) {
                                PaletteSectionHeader(title: row.section)
                            }
                            PaletteRowView(
                                row: row, index: index, isHighlighted: state.showsHighlight && index == state.selection,
                                onChoose: actions.choose)
                                .id(row.id)
                        }
                    }
                    .padding(Metrics.xs + 2)
                }
                .frame(maxHeight: Self.listHeight)
                .onChange(of: state.selection) { _, selection in
                    proxy.scrollTo(Self.scrollTarget(state.rows, selection: selection))
                }
            }
        }
    }

    /// The row's section differs from the row above it.
    static func startsSection(at index: Int, in rows: [PaletteRow]) -> Bool {
        index == 0 || rows[index - 1].section != rows[index].section
    }

    static func moreText(_ hidden: Int) -> String {
        "\(hidden) more. Keep typing to narrow the list."
    }

    /// Over a session: its commands; anywhere else: a place, or a question.
    static func placeholder(_ state: PaletteState) -> String {
        state.sessionId == nil ? "Go somewhere, or ask the Supervisor" : "Run a command, or find one"
    }
}

/// What the palette's keys and clicks do (the model's palette intents).
struct PaletteActions {
    var setQuery: (String) -> Void
    var move: (Int) -> Void
    var choose: (Int) -> Void
    var chooseHighlighted: () -> Void
    var close: () -> Void
    /// ⌥↩: the typed text goes to the Supervisor.
    var ask: () -> Void

    @MainActor
    init(model: AppModel) {
        setQuery = model.setPaletteQuery
        move = model.movePaletteSelection
        choose = { model.choosePaletteRow(at: $0) }
        chooseHighlighted = { model.choosePaletteRow() }
        ask = { model.askSupervisorFromPalette() }
        // Closing by the field (Escape, or losing the keyboard) closes this opening only.
        let opening = model.palette?.opening
        close = { model.closePalette(opening: opening) }
    }
}

struct PaletteSectionHeader: View {
    let title: String

    var body: some View {
        Text(verbatim: title.uppercased())
            .font(Typography.section)
            .foregroundStyle(Palette.textTertiary)
            .padding(.horizontal, Metrics.sm + 2)
            .padding(.top, Metrics.sm)
            .padding(.bottom, Metrics.xxs)
            .accessibilityAddTraits(.isHeader)
    }
}

struct PaletteRowView: View {
    let row: PaletteRow
    let index: Int
    let isHighlighted: Bool
    let onChoose: (Int) -> Void

    var body: some View {
        Button(action: choose) {
            HStack(spacing: Metrics.md) {
                Text(verbatim: row.title)
                    .font(Typography.mono.weight(.semibold))
                    .foregroundStyle(isHighlighted ? Palette.accent : Palette.textPrimary)
                    .lineLimit(1)
                    .fixedSize()
                Text(verbatim: row.summary)
                    .font(Typography.secondary)
                    .foregroundStyle(Palette.textSecondary)
                    .lineLimit(1)
                Spacer(minLength: 0)
                if let badge = Self.badge(for: row) {
                    // The badge keeps its whole text; the summary gives way.
                    Text(verbatim: badge.text)
                        .font(Typography.small)
                        .foregroundStyle(badge.isCaution ? Palette.warning : Palette.textTertiary)
                        .lineLimit(1)
                        .fixedSize()
                }
            }
            .padding(.horizontal, Metrics.sm + 2)
            .padding(.vertical, 6)
            .background(
                isHighlighted ? Palette.accentSoft : .clear,
                in: RoundedRectangle(cornerRadius: Metrics.rowRadius, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(Self.reason(for: row) ?? "")
        .accessibilityLabel(Self.accessibilityText(for: row))
        .accessibilityAddTraits(isHighlighted ? .isSelected : [])
    }

    func choose() {
        onChoose(index)
    }

    /// The caution first; then the row's key ("⌘⇧A"), "Terminal" for a row that opens one,
    /// "Asks…" for one that needs an argument.
    static func badge(for row: PaletteRow) -> (text: String, isCaution: Bool)? {
        if let caution = row.caution { return (caution, true) }
        if let hint = row.keyHint { return (hint, false) }
        switch row.action {
        case .openTerminal: return ("Opens a terminal", false)
        case .needsArgument: return ("Asks for details", false)
        default: return nil
        }
    }

    static func accessibilityText(for row: PaletteRow) -> String {
        [row.title, row.summary, badge(for: row)?.text, reason(for: row)].compactMap { $0 }.joined(separator: ", ")
    }

    /// Why a terminal row needs the terminal (the catalog's reason).
    static func reason(for row: PaletteRow) -> String? {
        guard case .openTerminal(let reason) = row.action else { return nil }
        return reason
    }
}

extension CommandPaletteView {
    /// The row the list scrolls to for `selection`: the highlighted one, or the last.
    static func scrollTarget(_ rows: [PaletteRow], selection: Int) -> PaletteRow.ID {
        rows[min(selection, rows.count - 1)].id
    }
}

/// Behind the palette or the argument sheet, over the whole session: a click on it closes
/// them. It stays (clear) through their exit, swallowing the rest of a double-click.
struct CommandBackdropView: View {
    let backdrop: CommandBackdrop
    let onTap: () -> Void

    /// Dimmed while the palette or sheet shows; clear (yet still hit) while it lingers.
    static func opacity(_ backdrop: CommandBackdrop) -> Double {
        backdrop.lingering ? 0.001 : 0.12
    }

    var body: some View {
        Rectangle()
            .fill(Color.black.opacity(Self.opacity(backdrop)))
            .contentShape(Rectangle())
            .onTapGesture(perform: tap)
            .accessibilityHidden(true)
    }

    /// A click while lingering lands nowhere.
    func tap() {
        guard !backdrop.lingering else { return }
        onTap()
    }
}

/// The palette's and the sheet's motion (spec §8a.5): `Motion.Token.paletteOpen`, a short
/// spring with a slight scale, or under Reduce Motion a fade of 0.1 s. The field takes the
/// keyboard as it is inserted, so keys typed while it opens are kept.
enum CommandMotion {
    static func animation(reduceMotion: Bool) -> Animation? {
        Motion.animation(.paletteOpen, reduceMotion: reduceMotion)
    }

    @MainActor
    static func transition(reduceMotion: Bool) -> AnyTransition {
        Motion.transition(.paletteOpen, reduceMotion: reduceMotion)
    }
}

/// The palette (⌘K) opened outside a session: over whatever area shows, on the same backdrop
/// and with the same motion as over a session.
struct AnywherePalette: View {
    let model: AppModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack(alignment: .top) {
            if let backdrop = model.commandBackdrop, backdrop.sessionId == nil {
                CommandBackdropView(backdrop: backdrop, onTap: model.tapBackdrop)
            }
            if let palette = model.palette, palette.sessionId == nil {
                CommandPaletteView(state: palette, actions: PaletteActions(model: model))
                    .padding(.top, 72)
                    .transition(CommandMotion.transition(reduceMotion: reduceMotion))
            }
        }
        .animation(CommandMotion.animation(reduceMotion: reduceMotion), value: model.commandBackdrop)
        .task(id: model.commandBackdrop, model.lingerBackdrop)
    }
}
