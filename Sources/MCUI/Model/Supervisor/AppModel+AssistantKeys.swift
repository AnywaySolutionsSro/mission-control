import Foundation
import MCProtocol

/// The keys of the Supervisor's threads and their proposal cards (spec §8.4, §8.5), read from
/// `ShortcutCatalog` (`AssistantKeys`). A card is never focused by itself: only ⌥↑ / ⌥↓ in a
/// thread's composer, or a click on a card, put the keyboard on one. Accepting the newest
/// proposal takes two chords (⌥↑, Return), dismissing it two (⌥↑, `x`).
extension AppModel {
    /// The open records with a card in the thread on `surface`, oldest first: what ⌥↑ / ⌥↓ walk.
    func cardIds(on surface: CardSurface) -> [UUID] {
        let messages: [(id: UUID, action: ThreadAction?)] = switch surface {
        case .panel: supervisorPanel.thread.map { ($0.id, $0.action) }
        case .project: projectPage?.thread.map { ($0.id, $0.action) } ?? []
        }
        return messages.compactMap { message in
            guard let record = assistantCards.records[message.id], record.state == .open,
                  assistantCard(messageId: message.id, action: message.action) != nil else { return nil }
            return record.id
        }
    }

    /// A key in the composer of the thread on `surface`: ⌥↑ / ⌥↓. True when it moved the keyboard.
    public func threadKey(_ input: KeyInput, on surface: CardSurface) -> Bool {
        switch AssistantKeys.intent(for: input, in: .thread) {
        case .previousCard: return moveCardFocus(by: -1, on: surface)
        case .nextCard: return moveCardFocus(by: 1, on: surface)
        default: return false
        }
    }

    /// The keyboard moves one card up or down. From the composer ⌥↑ takes the newest card and
    /// ⌥↓ does nothing; ⌥↓ on the newest goes back to the composer.
    func moveCardFocus(by step: Int, on surface: CardSurface) -> Bool {
        let ids = cardIds(on: surface)
        if let current = assistantCards.focused, assistantCards.focusedSurface == surface, let index = ids.firstIndex(of: current) {
            let next = index + step
            guard next < ids.count else {
                leaveCard()
                return true
            }
            focusCard(ids[max(next, 0)], on: surface)
            return true
        }
        guard step < 0, let newest = ids.last else { return false }
        focusCard(newest, on: surface)
        return true
    }

    /// Puts the keyboard on the card of record `id` (a key, or a click on the card).
    public func focusCard(_ id: UUID, on surface: CardSurface) {
        assistantCards.focused = id
        assistantCards.focusedSurface = surface
        if surface == .panel { supervisorPanel.isFocused = false }
    }

    /// Escape on a card: the keyboard goes back to its thread's composer.
    public func leaveCard() {
        let surface = assistantCards.focusedSurface
        assistantCards.focused = nil
        assistantCards.focusedSurface = nil
        switch surface {
        case .panel: supervisorPanel.isFocused = true
        case .project: projectPage?.focusComposer()
        case nil: break
        }
    }

    /// A key on the focused card: Return acts, `x` dismisses, Escape leaves. True when the
    /// key was the card's.
    public func cardKey(_ input: KeyInput) -> Bool {
        guard let id = assistantCards.focused else { return false }
        switch AssistantKeys.intent(for: input, in: .proposalCard) {
        case .cardPrimary: actOnCard(id)
        case .dismissCard: dismissCard(id)
        case .cancel: leaveCard()
        default: return false
        }
        return true
    }
}
