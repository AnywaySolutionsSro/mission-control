import Foundation

/// The kinds of Supervisor card that are stored as records (`SupervisorProposal`), named after
/// their `ThreadAction` case. A kind this version does not know reads as `.unknown`.
public enum CardKind: String, LenientEnum {
    case savePlan, startBrief, startBriefs, saveNote, retireNote, giveGrant, replyToSession, sessionControl, unknown

    public static let fallback = CardKind.unknown

    /// The kind of a recorded action; `.unknown` for an action that is never a record.
    public init(_ action: ThreadAction) {
        switch action {
        case .savePlan: self = .savePlan
        case .startBrief: self = .startBrief
        case .startBriefs: self = .startBriefs
        case .saveNote: self = .saveNote
        case .retireNote: self = .retireNote
        case .giveGrant: self = .giveGrant
        case .replyToSession: self = .replyToSession
        case .sessionControl: self = .sessionControl
        default: self = .unknown
        }
    }
}

/// Settings › Supervisor › "Is it helping?" (assistant spec §11, layer 3): what the Supervisor
/// did for the user in the last seven days, counted by the host from what it already stores.
/// Only counts, kinds, durations and dollars: no prompt, message or note text, and nothing
/// leaves the Mac. The answer to `ClientMessage.supervisorHelping`.
public struct HelpingReport: Codable, Sendable, Hashable {
    /// One kind of card: how many were shown, and what became of them.
    public struct Cards: Codable, Sendable, Hashable {
        public let kind: CardKind
        public let shown: Int
        /// Carried out: by the user's click, or under a grant the user gave.
        public let accepted: Int
        public let dismissed: Int
        /// Still open, or turned stale before anyone acted.
        public let left: Int

        public init(kind: CardKind, shown: Int, accepted: Int, dismissed: Int, left: Int) {
            self.kind = kind
            self.shown = shown
            self.accepted = accepted
            self.dismissed = dismissed
            self.left = left
        }

        /// Accepted over shown; nil when none was shown.
        public var acceptance: Double? {
            shown > 0 ? Double(accepted) / Double(shown) : nil
        }
    }

    /// The week counted: from `since` to `until`.
    public let since: Date
    public let until: Date
    /// Per kind of card shown in the week, in `CardKind` order.
    public let cards: [Cards]
    /// Feed items first shown in the week, and how many of those the user dismissed or snoozed.
    public let feedShown: Int
    public let feedPutAway: Int
    /// Board steps whose session ended in the week.
    public let stepsDone: Int
    /// The median time from a session finishing to its review being opened, in seconds, over
    /// the sessions that finished in the week and were reviewed; nil when none was.
    public let reviewLatency: Double?
    public let reviewsCounted: Int
    /// The Supervisor's runs in the week and what they cost, margin included.
    public let turns: Int
    public let dollars: Double
    /// Kinds accepted under 30% over the last two weeks: the Supervisor proposes them less.
    public let underused: [CardKind]

    public init(
        since: Date, until: Date, cards: [Cards], feedShown: Int, feedPutAway: Int, stepsDone: Int, reviewLatency: Double?,
        reviewsCounted: Int, turns: Int, dollars: Double, underused: [CardKind]
    ) {
        self.since = since
        self.until = until
        self.cards = cards
        self.feedShown = feedShown
        self.feedPutAway = feedPutAway
        self.stepsDone = stepsDone
        self.reviewLatency = reviewLatency
        self.reviewsCounted = reviewsCounted
        self.turns = turns
        self.dollars = dollars
        self.underused = underused
    }
}
