import Foundation

/// One request for an idea card to take the keyboard. `token` tells two requests for the
/// same idea apart, so a repeated "Open Idea" asks again.
public struct KeyboardRequest: Equatable, Sendable {
    public let ideaId: UUID
    public let token: Int
}

/// "Open Idea" from the suggestions feed (BUG1): the page shows that idea, scrolled into
/// view with its rationale whole, and gives its card the keyboard. An idea asked for before
/// the page's ideas arrived waits for them, at most `revealWait`, and then gets the keyboard
/// only if nothing else took it meanwhile (`keyboardIsTaken`). One the page does not list
/// once they are in (dismissed, or no longer kept) is said to be gone; with the supervisor
/// not set up there are no ideas to show. Each note is told once, through `onRevealFailed`.
extension ProjectPageStore {
    /// How long an asked-for idea waits for the page's ideas, in seconds.
    static let revealWait: TimeInterval = 20
    static let ideaGoneMessage = "That idea is no longer on the project page."
    static let ideasDidNotLoadMessage = "The project’s ideas did not load, so the idea could not be shown."
    static let notConfiguredMessage = "The supervisor isn’t set up, so its ideas can’t be shown."

    /// Shows the idea now when the page lists it, waits for the ideas while they load, and
    /// says why not otherwise.
    func reveal(_ id: UUID, now: Date) {
        pendingReveal = (id, now.addingTimeInterval(Self.revealWait))
        settleReveal(atClick: true)
    }

    /// The idea waited for is shown once listed; once the ideas are in without it, it is gone.
    /// Shown after the click, it takes the keyboard only when nothing else has it.
    func settleReveal(atClick: Bool = false) {
        guard let pending = pendingReveal else { return }
        if isNotConfigured {
            fail(Self.notConfiguredMessage)
        } else if idea(pending.id) != nil {
            pendingReveal = nil
            show(pending.id, takesKeyboard: atClick || keyboardIsTaken?() != true)
        } else if hasLoaded {
            fail(Self.ideaGoneMessage)
        }
    }

    /// The clock's tick: a wait past its deadline ends with a note, and nothing shows later.
    func expireReveal(now: Date) {
        guard let pending = pendingReveal, now >= pending.deadline else { return }
        fail(Self.ideasDidNotLoadMessage)
    }

    /// The shown idea's card lies wholly inside the column's visible area, or fills it.
    var revealedCardIsInView: Bool {
        guard let frame = revealedCardFrame, ideasViewportHeight > 0 else { return false }
        return frame.minY >= -1 && (frame.maxY <= ideasViewportHeight + 1 || frame.minY <= 1)
    }

    /// How many times a shown card measured outside the column is scrolled to again.
    static let maxScrollRetries = 3

    /// The shown card's view measured it: scrolled to again while it lies outside the column,
    /// at most `maxScrollRetries` times for one showing.
    func revealedCardMeasured(_ frame: CGRect) {
        revealedCardFrame = frame
        guard !revealedCardIsInView, scrollRetries < Self.maxScrollRetries else { return }
        scrollRetries += 1
        scrollToken &+= 1
    }

    /// The card acts on the request: it is used up, whether or not the focus held.
    func consumeKeyboardRequest(_ request: KeyboardRequest) {
        if keyboardRequest == request {
            keyboardRequest = nil
        }
    }

    /// A card's view took (`has`) or let go of the keyboard. Another card taking it after the
    /// shown idea's card had it ends that outline, so two cards never look selected; a card
    /// the window focused by itself before the shown one took the keyboard ends nothing.
    func ideaKeyboardChanged(_ id: UUID, has: Bool) {
        if has {
            ideaWithKeyboard = id
            if revealedIdeaId == id {
                revealedCardHadKeyboard = true
            } else if revealedCardHadKeyboard {
                revealedIdeaId = nil
            }
        } else if ideaWithKeyboard == id {
            ideaWithKeyboard = nil
        }
    }

    private func fail(_ note: String) {
        pendingReveal = nil
        onRevealFailed?(note)
    }

    private func show(_ id: UUID, takesKeyboard: Bool) {
        revealedIdeaId = id
        revealedCardHadKeyboard = false
        revealToken &+= 1
        scrollToken &+= 1
        scrollRetries = 0
        keyboardRequest = takesKeyboard ? KeyboardRequest(ideaId: id, token: revealToken) : nil
    }
}
