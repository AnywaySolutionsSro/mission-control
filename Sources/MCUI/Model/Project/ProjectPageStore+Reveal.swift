import Foundation

/// "Open Idea" from the suggestions feed (BUG1): the page shows that idea, scrolled into
/// view with its rationale whole, and gives its card the keyboard. An idea asked for before
/// the page's ideas arrived waits for them, at most `revealWait`; one the page does not list
/// once they are in (dismissed, or no longer kept) is said to be gone. Either note is told
/// once, through `onRevealFailed`.
extension ProjectPageStore {
    /// How long an asked-for idea waits for the page's ideas, in seconds.
    static let revealWait: TimeInterval = 20
    static let ideaGoneMessage = "That idea is no longer on the project page."
    static let ideasDidNotLoadMessage = "The project’s ideas did not load, so the idea could not be shown."

    /// Shows the idea now when the page lists it, waits for the ideas while they load, and
    /// says it is gone otherwise.
    func reveal(_ id: UUID, now: Date) {
        pendingReveal = (id, now.addingTimeInterval(Self.revealWait))
        settleReveal()
    }

    /// The idea waited for is shown once listed; once the ideas are in without it, it is gone.
    func settleReveal() {
        guard let pending = pendingReveal else { return }
        if idea(pending.id) != nil {
            pendingReveal = nil
            show(pending.id)
        } else if hasLoaded {
            pendingReveal = nil
            onRevealFailed(Self.ideaGoneMessage)
        }
    }

    /// The clock's tick: a wait past its deadline ends with a note, and nothing shows later.
    func expireReveal(now: Date) {
        guard let pending = pendingReveal, now >= pending.deadline else { return }
        pendingReveal = nil
        onRevealFailed(Self.ideasDidNotLoadMessage)
    }

    /// A card's view took (`has`) or let go of the keyboard. Letting go also ends the card's
    /// request for it, so the next "Open Idea" asks again.
    func ideaKeyboardChanged(_ id: UUID, has: Bool) {
        if has {
            ideaWithKeyboard = id
            return
        }
        if ideaWithKeyboard == id {
            ideaWithKeyboard = nil
        }
        if keyboardIdeaId == id {
            keyboardIdeaId = nil
        }
    }

    private func show(_ id: UUID) {
        revealedIdeaId = id
        keyboardIdeaId = id
        revealToken &+= 1
    }
}
