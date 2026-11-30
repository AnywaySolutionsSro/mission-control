import AppKit
import MCProtocol
import SwiftUI

extension SuggestionKey {
    /// Nil for any other key, and for any key held with ⌘, ⌥ or ⌃: those stay the window's.
    public init?(_ input: KeyInput) {
        let modifiers = input.modifiers
        if (input.key == "S" && modifiers.isEmpty) || (input.key.lowercased() == "s" && modifiers == .shift) {
            self = .snoozeWeek
            return
        }
        guard modifiers.isEmpty else { return nil }
        switch input.key {
        case "j", KeyEquivalent.downArrow.character: self = .down
        case "k", KeyEquivalent.upArrow.character: self = .up
        case KeyEquivalent.return.character: self = .act
        case "d", KeyEquivalent.delete.character: self = .dismiss
        case "s": self = .snoozeDay
        default: return nil
        }
    }
}

extension SuggestionKey {
    /// The catalog's action for this key (`ShortcutCatalog.suggestions`).
    var intent: KeyIntent {
        switch self {
        case .down: .moveNext
        case .up: .movePrevious
        case .act: .actOnSuggestion
        case .dismiss: .dismissSuggestion
        case .snoozeDay: .snoozeSuggestionDay
        case .snoozeWeek: .snoozeSuggestionWeek
        }
    }

    /// Every key the catalog lists for `intent` in the feed: "d or ⌫".
    static func hints(for intent: KeyIntent) -> String {
        ShortcutCatalog.suggestions.filter { $0.intent == intent }.map(\.hint).joined(separator: " or ")
    }
}

/// Where a cask's command is copied: the general pasteboard in the app, a named one in tests.
struct SuggestionPasteboard {
    let pasteboard: NSPasteboard

    @MainActor
    func write(_ text: String) {
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }
}

/// The supervisor's quiet suggestions (spec §17.3): one row each, urgent first, "N more"
/// under them. Nothing here takes the keyboard by itself. A click on a row puts it in the
/// list; then `j`/`k` (or ↓/↑) move, Return acts, `d` (or ⌫) dismisses, `s` snoozes for a day
/// and `S` for a week, and Escape gives the keyboard back. The keys are this view's own, listed
/// in `ShortcutCatalog.suggestions`. Each row also takes two-finger swipes (`SuggestionRow`).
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
        // The store and the list agree on the keyboard: a click or Escape here tells the
        // store, and the store's word (its last row left, a notification's row) moves it here.
        .onChange(of: focused) { _, has in store.keyboardChanged(has) }
        .onChange(of: store.hasKeyboard, initial: true) { _, has in
            if focused != has { focused = has }
        }
        // The window took the keyboard back: the list lets go too, never half-focused. The store
        // is told at once: a blur that comes before the list's focus took hold would otherwise
        // leave it saying it has the keyboard.
        .onChange(of: model.blurToken) {
            focused = false
            store.keyboardChanged(false)
        }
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
