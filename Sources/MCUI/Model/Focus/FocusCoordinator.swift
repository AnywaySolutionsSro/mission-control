import Foundation
import MCProtocol

/// Where the keyboard is, and where it goes next (spec §8a.4). A value: every rule returns
/// the coordinator after it, and `AppModel` holds the current one (`AppModel+Focus`).
///
/// It remembers what each open transient took focus from, so closing one, by any route,
/// returns focus there; a target that is gone by then is replaced by the session's composer.
public struct FocusCoordinator: Equatable, Sendable {
    /// How long after the last change of the composer an approval still counts as arriving
    /// while the user types.
    public static let typingGrace: TimeInterval = 1.5
    /// The most transients that can be open over each other; a deeper one replaces the top.
    static let depthLimit = 8

    public private(set) var current: FocusTarget
    /// The session on screen, if any: its composer is where focus falls back to.
    public private(set) var sessionId: String?
    /// The open transients, bottom first, each with the target it took focus from.
    private var opened: [Opened] = []
    /// What the focused approval card took focus from.
    private var cardOrigin: FocusTarget?

    private struct Opened: Equatable, Sendable {
        let transient: FocusTarget.Transient
        let from: FocusTarget
    }

    public init(current: FocusTarget, sessionId: String? = nil) {
        self.current = current
        self.sessionId = sessionId ?? current.sessionId
    }

    /// The composer of the session on screen, or the sidebar when no session is shown.
    public var fallback: FocusTarget {
        sessionId.map { .composer(sessionId: $0) } ?? .sidebar
    }

    /// What is focused under every open transient.
    public var underlying: FocusTarget {
        opened.first?.from ?? current
    }

    /// The transients open now, bottom first.
    public var openTransients: [FocusTarget.Transient] {
        opened.map(\.transient)
    }

    // MARK: Transients

    /// `transient` opens and takes focus; what had it is remembered. Opening one that is
    /// already open changes nothing.
    public func opening(_ transient: FocusTarget.Transient) -> FocusCoordinator {
        guard !opened.contains(where: { $0.transient == transient }) else { return self }
        var next = self
        if next.opened.count == Self.depthLimit {
            // The top one is replaced: what it took focus from is still where focus returns.
            let top = next.opened.removeLast()
            next.opened.append(Opened(transient: transient, from: top.from))
        } else {
            next.opened.append(Opened(transient: transient, from: current))
        }
        next.current = .transient(transient)
        return next
    }

    /// `transient` closes. When it had focus, focus returns to what it took it from, or to
    /// the composer when `exists` says that target is gone. When another is open over it,
    /// that one keeps focus and will return it where this one would have. One that is not
    /// open changes nothing.
    public func closing(_ transient: FocusTarget.Transient, exists: (FocusTarget) -> Bool) -> FocusCoordinator {
        guard let index = opened.firstIndex(where: { $0.transient == transient }) else { return self }
        var next = self
        let origin = opened[index].from
        next.opened.remove(at: index)
        if index < next.opened.count {
            next.opened[index] = Opened(transient: next.opened[index].transient, from: origin)
        } else {
            next.current = exists(origin) ? origin : fallback
        }
        return next
    }

    // MARK: Moves

    /// The user, or a command, put focus on `target` (a click, ⌘L, ⌘↩). Every open
    /// transient is forgotten: nothing returns focus later.
    public func moving(to target: FocusTarget) -> FocusCoordinator {
        if case .transient(let transient) = target { return opening(transient) }
        guard target != current || !opened.isEmpty else { return self }
        var next = self
        next.opened = []
        if case .approval = target {
            next.cardOrigin = current.isTransient ? underlying : current
        } else {
            next.cardOrigin = nil
        }
        next.current = target
        return next
    }

    /// Another session is shown: its composer has focus, or its terminal while the
    /// conversation is handed to one (rules 3 and 6).
    public func switching(to sessionId: String, drive: SessionDrive) -> FocusCoordinator {
        var next = FocusCoordinator(current: .sidebar, sessionId: sessionId)
        next.current = drive == .terminal ? .terminal(sessionId: sessionId) : .composer(sessionId: sessionId)
        return next
    }

    /// No session is shown any more: the lists have focus.
    public func leavingSession() -> FocusCoordinator {
        FocusCoordinator(current: .sidebar)
    }

    // MARK: Approvals

    /// An approval of `sessionId` arrived (rule 4). It takes focus only in the session on
    /// screen, from the composer, the conversation or the lists, and never while the user
    /// types: a composer changed within `typingGrace`, or holding unsent text, keeps focus
    /// and the card shows a hint instead. `hint` is true whenever the card did not take focus
    /// and no other card has it.
    public func approvalArrived(
        _ id: UUID, sessionId: String, lastTyped: Date?, draftIsEmpty: Bool, now: Date
    ) -> (FocusCoordinator, hint: Bool) {
        guard sessionId == self.sessionId else { return (self, hint: true) }
        switch current {
        case .approval:
            return (self, hint: false)
        case .transient, .terminal:
            return (self, hint: true)
        case .composer:
            let typing = lastTyped.map { now.timeIntervalSince($0) < Self.typingGrace } ?? false
            guard !typing, draftIsEmpty else { return (self, hint: true) }
        case .conversation, .sidebar:
            break
        }
        var next = self
        next.cardOrigin = current
        next.current = .approval(id)
        return (next, hint: false)
    }

    /// The approval `id` was decided or went away. A focused card gives focus back to what
    /// it took it from, or to the composer when that is gone (rule 2). With `next`, the card
    /// that waited behind it, focus goes to that card instead, and what the first one took
    /// focus from is kept for the last. A card that has focus under an open transient (its
    /// note field) is replaced the same way, so the transient returns focus there.
    public func approvalResolved(
        _ id: UUID, next following: UUID? = nil, exists: (FocusTarget) -> Bool
    ) -> FocusCoordinator {
        let card = FocusTarget.approval(id)
        guard current == card || opened.contains(where: { $0.from == card }) else { return self }
        var next = self
        let origin = cardOrigin ?? fallback
        let back = origin != card && exists(origin) ? origin : fallback
        let target = following.map(FocusTarget.approval) ?? back
        if following == nil {
            next.cardOrigin = nil
        }
        if current == card {
            next.current = target
        }
        next.opened = opened.map { $0.from == card ? Opened(transient: $0.transient, from: target) : $0 }
        return next
    }

    // MARK: Typing

    /// A key was typed with no shortcut of its own. A printable one typed on the
    /// conversation list moves focus to the composer, which keeps the character (rule 5).
    public func typed(printable: Bool) -> FocusCoordinator {
        guard printable, case .conversation(let sessionId) = current else { return self }
        return moving(to: .composer(sessionId: sessionId))
    }
}
