import SwiftUI

/// The session view's motion as named tokens (spec §8a.5). Each token is one short spring,
/// 0.16–0.3 s; a spring that is running when its value changes again carries on toward the
/// new target from where it is, so a second change redirects the first and never queues.
/// Nothing waits for a token: a view that arrives takes input from its first frame.
///
/// Under Reduce Motion a token is a fade of at most 0.1 s, or nothing, and never scales or
/// moves anything.
extension Motion {
    public enum Token: CaseIterable, Sendable {
        /// A row of the conversation arriving at its tail.
        case bubbleArrive
        /// An approval, plan or form card arriving.
        case cardArrive
        /// A card leaving once it is answered.
        case cardResolve
        /// The command palette (⌘K) or the argument sheet opening and closing.
        case paletteOpen
        /// The inline `/` or `@` completion list opening and closing.
        case completionOpen
        /// One session's view giving way to the next: a cross-fade, no slide.
        case sessionSwitch
        /// A banner above the conversation, or the terminal's hand-off bar.
        case banner
        /// The "Jump to latest" pill.
        case jumpPill
    }

    /// What a transition does to a view, so the rules are checked without drawing.
    public enum TransitionKind: Hashable, Sendable {
        /// No change: the view simply appears or goes.
        case identity
        case opacity
        case scale
        case offset
    }

    /// The fade every token becomes under Reduce Motion.
    static let reducedFade: TimeInterval = 0.1

    /// The token's spring: it keeps its velocity when its target moves, so a new target
    /// redirects it.
    public static func spring(_ token: Token) -> Spring {
        let spec = Spec.of(token)
        return Spring(duration: spec.duration, bounce: spec.bounce)
    }

    /// The token's spring, a short fade under Reduce Motion, or nil when it has none.
    public static func animation(_ token: Token, reduceMotion: Bool) -> Animation? {
        if reduceMotion {
            return Spec.of(token).fadesWhenReduced ? .easeOut(duration: reducedFade) : nil
        }
        return .spring(spring(token))
    }

    /// How long the token's animation runs, in seconds: 0 when it has none.
    public static func duration(_ token: Token, reduceMotion: Bool) -> TimeInterval {
        let spec = Spec.of(token)
        if reduceMotion {
            return spec.fadesWhenReduced ? reducedFade : 0
        }
        return spec.duration
    }

    /// What the token's transition does to a view that arrives.
    public static func transitionKind(_ token: Token, reduceMotion: Bool) -> Set<TransitionKind> {
        let spec = Spec.of(token)
        if reduceMotion {
            return spec.fadesWhenReduced ? [.opacity] : [.identity]
        }
        return spec.kinds
    }

    /// What the token's transition does to a view that leaves: the same as on arrival.
    public static func removalKind(_ token: Token, reduceMotion: Bool) -> Set<TransitionKind> {
        transitionKind(token, reduceMotion: reduceMotion)
    }

    /// Whether the token's transition carries its own animation. Rows and sessions don't:
    /// their container animates them only for the changes that are arrivals (a row at the
    /// tail, another session), so a reset, rows loaded above or the session list shown again
    /// never move.
    public static func carriesAnimation(_ token: Token) -> Bool {
        token != .bubbleArrive && token != .sessionSwitch
    }

    /// The token's transition. One that `carriesAnimation` moves with its token whatever
    /// update inserts or removes it; the others move only in an update that animates.
    @MainActor public static func transition(_ token: Token, reduceMotion: Bool) -> AnyTransition {
        let spec = Spec.of(token)
        let insertion = build(transitionKind(token, reduceMotion: reduceMotion), spec: spec)
        let removal = build(removalKind(token, reduceMotion: reduceMotion), spec: spec)
        let transition = AnyTransition.asymmetric(insertion: insertion, removal: removal)
        guard carriesAnimation(token) else { return transition }
        return transition.animation(animation(token, reduceMotion: reduceMotion))
    }

    @MainActor private static func build(_ kinds: Set<TransitionKind>, spec: Spec) -> AnyTransition {
        var result = AnyTransition.identity
        if kinds.contains(.opacity) {
            result = result.combined(with: .opacity)
        }
        if kinds.contains(.scale) {
            result = result.combined(with: .scale(scale: spec.scale, anchor: spec.anchor))
        }
        if kinds.contains(.offset) {
            result = result.combined(with: .offset(y: spec.offsetY))
        }
        return result
    }

    /// One token's values.
    struct Spec {
        var duration: TimeInterval
        var bounce: Double = 0
        var kinds: Set<TransitionKind>
        var scale: CGFloat = 1
        var anchor: UnitPoint = .center
        var offsetY: CGFloat = 0
        /// Under Reduce Motion: a 0.1 s fade, or nothing at all.
        var fadesWhenReduced = true

        static func of(_ token: Token) -> Spec {
            switch token {
            case .bubbleArrive:
                // Rows come often while an agent works: under Reduce Motion they just appear.
                Spec(duration: 0.25, bounce: 0.12, kinds: [.opacity, .offset], offsetY: Metrics.sm, fadesWhenReduced: false)
            case .cardArrive:
                Spec(duration: 0.25, bounce: 0.12, kinds: [.opacity, .offset], offsetY: Metrics.sm)
            case .cardResolve:
                Spec(duration: 0.2, kinds: [.opacity, .scale], scale: 0.97)
            case .paletteOpen:
                Spec(duration: 0.16, kinds: [.opacity, .scale], scale: 0.98, anchor: .top)
            case .completionOpen:
                Spec(duration: 0.16, kinds: [.opacity, .scale], scale: 0.98, anchor: .bottom)
            case .sessionSwitch:
                Spec(duration: 0.16, kinds: [.opacity])
            case .banner:
                Spec(duration: 0.25, kinds: [.opacity, .offset], offsetY: -Metrics.sm)
            case .jumpPill:
                Spec(duration: 0.2, bounce: 0.1, kinds: [.opacity, .scale], scale: 0.9, anchor: .bottom)
            }
        }
    }
}

/// What may move, and how (spec §8a.5): the tokens for what arrives and leaves, and
/// nothing for what the user is reading or typing.
public enum MotionPolicy {
    public enum Change: Equatable, Sendable {
        /// Text streaming into a reply (`MarkdownBlocksView.still` takes it out).
        case streamedText
        /// Anything that would move the line the user is reading.
        case readingLine
        /// The composer's caret and text.
        case caret
        /// Rows loading above the viewport: the offset moves with them, without motion.
        case contentAboveViewport
        /// Rows loaded above the window ("Show earlier").
        case rowsLoadedAbove
        /// The rows replaced: a reset, a resync, a session's first rows.
        case rowsReplaced
        /// A view arriving or leaving with its token.
        case token(Motion.Token)
    }

    /// The animation for `change`: nil for everything the user reads or types.
    public static func animation(for change: Change, reduceMotion: Bool) -> Animation? {
        switch change {
        case .streamedText, .readingLine, .caret, .contentAboveViewport, .rowsLoadedAbove, .rowsReplaced: nil
        case .token(let token): Motion.animation(token, reduceMotion: reduceMotion)
        }
    }
}

/// When a session switch fades (spec §8a.5): a switch while the last one's fade still runs
/// (⌃⇥ held down) switches at once, so fades never stack and the view never flickers; at most
/// one is ever in flight. Times come from the model's clock.
public struct SessionSwitchFade: Equatable, Sendable {
    public private(set) var lastSwitch: Date?

    public init(lastSwitch: Date? = nil) {
        self.lastSwitch = lastSwitch
    }

    /// The animation for a switch at `now`: the token's, or nil while the last fade runs. A
    /// clock that went backwards counts as within the fade.
    public func animation(at now: Date, reduceMotion: Bool) -> Animation? {
        guard let lastSwitch else { return Motion.animation(.sessionSwitch, reduceMotion: reduceMotion) }
        let gap = now.timeIntervalSince(lastSwitch)
        guard gap >= Motion.duration(.sessionSwitch, reduceMotion: false) else { return nil }
        return Motion.animation(.sessionSwitch, reduceMotion: reduceMotion)
    }

    /// After a switch at `now`.
    public func switched(at now: Date) -> SessionSwitchFade {
        SessionSwitchFade(lastSwitch: now)
    }
}
