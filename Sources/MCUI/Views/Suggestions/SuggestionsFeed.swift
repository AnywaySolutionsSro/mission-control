import MCProtocol
import SwiftUI

/// The supervisor's quiet suggestions (spec §17.3): one row each, urgent first, "N more"
/// under them. Nothing here takes the keyboard by itself. A click on a row puts it in the
/// list; then `j`/`k` (or ↓/↑) move, Return acts, `d` dismisses, `s` snoozes for a day and
/// `S` for a week, and Escape gives the keyboard back. The keys are this view's own.
struct SuggestionsFeed: View {
    let model: AppModel
    let store: SuggestionsStore
    /// Home shows the card, once the feed arrived, even when empty (one quiet line); a project
    /// page shows nothing then.
    var showsWhenEmpty = true
    @FocusState private var focused: Bool

    var body: some View {
        if !store.rows.isEmpty || (showsWhenEmpty && store.hasLoaded) {
            DashboardCard(title: "Suggestions", note: Self.note(store)) {
                if store.rows.isEmpty {
                    Text(verbatim: Self.emptyText)
                        .font(Typography.secondary)
                        .foregroundStyle(Palette.textTertiary)
                } else {
                    list
                }
                if store.more > 0 {
                    Text(verbatim: Self.moreText(store.more))
                        .font(Typography.small)
                        .foregroundStyle(Palette.textTertiary)
                }
            }
        }
    }

    private var list: some View {
        VStack(alignment: .leading, spacing: Metrics.xxs) {
            ForEach(store.rows) { row in
                SuggestionRow(
                    model: model, store: store, row: row,
                    isSelected: Self.isSelected(row.id, selection: store.selection, focused: focused),
                    onTap: take)
            }
        }
        .focusable()
        .focusEffectDisabled()
        .focused($focused)
        .onKeyPress(phases: .down, action: handle)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Suggestions")
    }

    /// A click: the row takes the keyboard (and the list with it).
    func take(_ id: String) {
        store.select(id)
        focused = true
    }

    func handle<Event: KeyEventRepresentable>(_ event: Event) -> KeyPress.Result {
        let input = KeyInput(event)
        if input == .escape {
            let leaves = store.armed == nil
            model.leaveSuggestions(store)
            if leaves { focused = false }
            return .handled
        }
        guard let key = SuggestionKey(input) else { return .ignored }
        model.handleSuggestionKey(key, in: store)
        return .handled
    }

    /// The row the keyboard is on is drawn so only while the list has the keyboard.
    static func isSelected(_ id: String, selection: String?, focused: Bool) -> Bool {
        focused && id == selection
    }

    static func note(_ store: SuggestionsStore) -> String? {
        let count = store.badgeCount
        return count > 0 ? "\(count)" : nil
    }

    static let emptyText = "Nothing to suggest right now."

    static func moreText(_ more: Int) -> String {
        "\(more) more, shown as you clear these"
    }
}
