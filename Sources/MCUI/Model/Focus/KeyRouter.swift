import Foundation
import SwiftUI

/// What the router needs to know beyond the key and the focus. Every field defaults to the
/// quiet state: nothing running, nothing open, an empty composer with the caret at its end.
public struct KeyContext: Equatable, Sendable {
    /// The shown session has a turn to interrupt.
    public let turnRunning: Bool
    public let draftIsEmpty: Bool
    public let caretOnFirstLine: Bool
    public let caretOnLastLine: Bool
    public let caretAtEnd: Bool
    /// A completion list is open over the composer.
    public let completionOpen: Bool
    /// The approval the decision keys would act on, if any.
    public let pendingApproval: UUID?
    /// That approval offers "for this session".
    public let offersSessionScope: Bool
    /// Something Escape closes is open in the session (a reply, a confirmation, a menu, the
    /// turn cursor, a search, a question).
    public let canCancel: Bool
    /// Return confirms on the focused card (a plan whose Approve button has the keyboard).
    public let confirmsCard: Bool

    public init(
        turnRunning: Bool = false, draftIsEmpty: Bool = true, caretOnFirstLine: Bool = true,
        caretOnLastLine: Bool = true, caretAtEnd: Bool = true, completionOpen: Bool = false,
        pendingApproval: UUID? = nil, offersSessionScope: Bool = false, canCancel: Bool = false,
        confirmsCard: Bool = false
    ) {
        self.confirmsCard = confirmsCard
        self.turnRunning = turnRunning
        self.draftIsEmpty = draftIsEmpty
        self.caretOnFirstLine = caretOnFirstLine
        self.caretOnLastLine = caretOnLastLine
        self.caretAtEnd = caretAtEnd
        self.completionOpen = completionOpen
        self.pendingApproval = pendingApproval
        self.offersSessionScope = offersSessionScope
        self.canCancel = canCancel
    }
}

/// The one place a key becomes an intent (spec §8a.3). It reads the same rows as the hints
/// (`ShortcutCatalog`), so a hint cannot name a key that does nothing; what a key means
/// depends on where focus is and on `KeyContext`. Nil: the key is not a shortcut here (in a
/// text it is text).
public enum KeyRouter {
    /// Two Escapes within this long are Esc Esc.
    public static let doubleEscape: TimeInterval = 0.5

    public static func intent(
        for input: KeyInput, focus: FocusTarget, context: KeyContext, lastEscapeAt: Date?, now: Date
    ) -> KeyIntent? {
        let key = input.canonical
        if key == .escape {
            return escape(focus: focus, context: context, lastEscapeAt: lastEscapeAt, now: now)
        }
        // A chord means the same wherever focus is.
        if let chord = ShortcutCatalog.intent(for: key, in: [.anywhere, .session]) {
            return chord
        }
        switch focus {
        case .transient(.completion):
            return composer(key, context: context, completionOpen: true)
        case .transient(let transient):
            // Tab on "Allow everything?" goes back to the composer; ⇧⇥ moves past it.
            if transient == .sheet(FocusSheet.bypass), key == .tab { return .focusComposer }
            if transient == .sheet(FocusSheet.bypass), key == .backtab { return .cycleMode }
            if transient == .agents, key == ShortcutCatalog.stopAllPrefix { return .armStopAll }
            guard let intent = ShortcutCatalog.intent(for: key, in: [.transient]),
                  ShortcutCatalog.transientIntents(of: transient).contains(intent),
                  transient == .agents || !ShortcutCatalog.agentsOnlyKeys.contains(key) else { return nil }
            return intent
        case .terminal:
            return nil
        case .composer:
            return composer(key, context: context, completionOpen: context.completionOpen)
        case .approval(let id):
            return approval(key, id: id, context: context) ?? list(key, focus: focus)
        case .conversation, .sidebar:
            return list(key, focus: focus)
        }
    }

    /// Escape closes the topmost thing that closes; with none, in a session whose turn runs,
    /// it interrupts; a second one within `doubleEscape`, idle with an empty composer, opens
    /// Rewind; otherwise it does nothing. On a card or a list outside a session it is always
    /// "leave": never an interrupt.
    private static func escape(
        focus: FocusTarget, context: KeyContext, lastEscapeAt: Date?, now: Date
    ) -> KeyIntent? {
        switch focus {
        case .transient, .approval, .sidebar:
            return .cancel
        case .terminal:
            return nil
        case .composer, .conversation:
            if context.completionOpen || context.canCancel { return .cancel }
            if context.turnRunning { return .interrupt }
            guard context.draftIsEmpty, let last = lastEscapeAt else { return nil }
            let gap = now.timeIntervalSince(last)
            return gap >= 0 && gap <= doubleEscape ? .openRewind : nil
        }
    }

    /// The composer's keys. Each needs its condition: a list to accept from, or the caret on
    /// the edge the key leaves by. Anything else is text.
    private static func composer(_ key: KeyInput, context: KeyContext, completionOpen: Bool) -> KeyIntent? {
        guard let intent = ShortcutCatalog.intent(for: key, in: [.composer]) else { return nil }
        switch intent {
        case .acceptCompletion:
            return completionOpen && (key == .tab || context.caretAtEnd) ? intent : nil
        case .historyPrevious:
            return !completionOpen && context.caretOnFirstLine ? intent : nil
        case .historyNext:
            return !completionOpen && context.caretOnLastLine ? intent : nil
        default:
            return intent
        }
    }

    /// A list's key. Jump to latest is the conversation's alone: on a card or the sidebar
    /// End and ⌘↓ mean nothing.
    private static func list(_ key: KeyInput, focus: FocusTarget) -> KeyIntent? {
        let intent = ShortcutCatalog.intent(for: key, in: [.list])
        return intent == .jumpToLatest && !ShortcutCatalog.isConversation(focus) ? nil : intent
    }

    /// `y`, `n` and `a`, only on the card the decision keys act on. `a` where the session
    /// scope is not offered is nothing: it never becomes a plain allow.
    private static func approval(_ key: KeyInput, id: UUID, context: KeyContext) -> KeyIntent? {
        if key == .return, context.pendingApproval == id, context.confirmsCard { return .confirm }
        guard context.pendingApproval == id,
              let intent = ShortcutCatalog.intent(for: key, in: [.approvalCard]) else { return nil }
        if intent == .approvalAllowForSession, !context.offersSessionScope { return nil }
        return intent
    }
}
