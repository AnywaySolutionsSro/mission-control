import Foundation

/// Why a session needs the user. Shared by the client's "Needs you" queue and the host's
/// phone push, so both use the same names and toggles.
public enum AttentionKind: String, Codable, Sendable, CaseIterable, Hashable {
    /// A pending permission decision.
    case approval
    /// The session waits on you without a decision (an input prompt, a question).
    case question
    /// The turn failed (StopFailure) or the session crashed.
    case errored
    /// The agent's login expired.
    case loginRequired
    /// A usage limit or rate limit stopped the session.
    case limitReached
    /// The session sits on a screen the host does not recognise.
    case needsTerminal
    /// The turn ended and the result has not been looked at.
    case finished
    /// Working, but nothing has changed for a while.
    case stuck

    /// Lower comes first: approvals and questions, then errors, login, limits and unknown
    /// screens, then finished turns, then stuck sessions.
    public var priority: Int {
        switch self {
        case .approval: 0
        case .question: 1
        case .errored, .loginRequired, .limitReached, .needsTerminal: 2
        case .finished: 3
        case .stuck: 4
        }
    }

    /// A short title, for notifications and settings.
    public var title: String {
        switch self {
        case .approval: "Approval needed"
        case .question: "Waiting on you"
        case .errored: "Session errored"
        case .loginRequired: "Login required"
        case .limitReached: "Usage limit reached"
        case .needsTerminal: "Needs the terminal"
        case .finished: "Turn finished"
        case .stuck: "Session seems stuck"
        }
    }

    /// The macOS notification default: every kind.
    public var notifiesByDefault: Bool { true }

    /// The ntfy default: only what blocks a session and cannot wait.
    public var pushesByDefault: Bool {
        switch self {
        case .approval, .question, .errored, .loginRequired: true
        case .limitReached, .needsTerminal, .finished, .stuck: false
        }
    }

    /// The kinds named in `names`, ignoring names this version does not know.
    public static func kinds(named names: [String]) -> Set<AttentionKind> {
        Set(names.compactMap(AttentionKind.init(rawValue:)))
    }
}

/// Lets at most one alert through per session and kind in `window` (two minutes), so a
/// burst (a reconnect, a laptop waking) cannot flood the user.
///
/// `finished` and `question` count as one kind here: Claude reports an idle prompt about a
/// minute after a turn ends, and that is the same news twice.
public struct AttentionCoalescer: Sendable {
    public static let defaultWindow: TimeInterval = 120
    /// Entries older than the window are dropped once the table grows past this.
    static let pruneThreshold = 256

    public let window: TimeInterval
    private var last: [Key: Date] = [:]

    struct Key: Hashable {
        let sessionId: String
        let family: String
    }

    public init(window: TimeInterval = AttentionCoalescer.defaultWindow) {
        self.window = window
    }

    /// True (and remembered) when no alert for this session and kind went out in the window.
    public mutating func admit(sessionId: String, kind: AttentionKind, at now: Date) -> Bool {
        let key = Key(sessionId: sessionId, family: Self.family(kind))
        if let previous = last[key], now.timeIntervalSince(previous) < window, now >= previous {
            return false
        }
        last[key] = now
        if last.count > Self.pruneThreshold {
            last = last.filter { now.timeIntervalSince($0.value) < window }
        }
        return true
    }

    static func family(_ kind: AttentionKind) -> String {
        kind == .question ? AttentionKind.finished.rawValue : kind.rawValue
    }
}
