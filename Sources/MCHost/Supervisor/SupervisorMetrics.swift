import Foundation
import MCProtocol

/// Whether the Supervisor helps (assistant spec §11, layer 3): counts over the last seven days,
/// read from what the host already stores. Proposals from `supervisor_proposals`, the feed
/// from `supervisor_suggestions`, steps from the board, reviews from the sessions and when
/// their reviews were opened, turns and dollars from the ledger. No event is recorded for it,
/// it holds no prompt, message or note text, and nothing leaves the Mac.
///
/// Two rules use it: a card kind accepted under `underusedShare` over two weeks is offered
/// less (the chat's system prompt is told, `underusedGuidance`), and the weekly briefing
/// ends with `sentence`.
struct SupervisorMetrics: Equatable, Sendable {
    /// What happened to the cards of one kind.
    struct Counts: Equatable, Sendable {
        var shown = 0
        var accepted = 0
        var dismissed = 0
        var left = 0
    }

    /// One stored proposal: its kind, its state and when it was shown.
    struct Proposal: Equatable, Sendable {
        let kind: CardKind
        let state: SupervisorProposal.State
        let at: Date
    }

    /// A session that finished, and when its review was opened (nil: not yet).
    struct Finished: Equatable, Sendable {
        let at: Date
        let reviewed: Date?
    }

    static let week: TimeInterval = 7 * 86_400
    /// Acceptance under this, over `fortnight`, offers a kind less.
    static let underusedShare = 0.3
    static let fortnight: TimeInterval = 14 * 86_400
    /// Cards a kind needs over `fortnight` before its acceptance counts: one dismissal is no trend.
    static let minimumShown = 4
    /// Rows of each table one count reads at most.
    static let maxRows = 4_096

    let now: Date
    /// Per kind, the cards shown in the last week.
    let cards: [CardKind: Counts]
    /// Per kind, the cards shown in the last two weeks.
    let twoWeeks: [CardKind: Counts]
    let feedShown: Int
    let feedPutAway: Int
    let stepsDone: Int
    /// Seconds from a session finishing to its review, for each one reviewed.
    let reviewDelays: [TimeInterval]
    let turns: Int
    let dollars: Double

    init(
        now: Date, proposals: [Proposal], feed: [(firstSeen: Date, putAway: Bool)], steps: [Date], finished: [Finished],
        runs: [(at: Date, usd: Double)]
    ) {
        self.now = now
        let since = now.addingTimeInterval(-Self.week)
        cards = Self.counts(proposals.filter { $0.at >= since })
        twoWeeks = Self.counts(proposals.filter { $0.at >= now.addingTimeInterval(-Self.fortnight) })
        let recentFeed = feed.filter { $0.firstSeen >= since }
        feedShown = recentFeed.count
        feedPutAway = recentFeed.filter(\.putAway).count
        stepsDone = steps.filter { $0 >= since }.count
        reviewDelays = finished.filter { $0.at >= since }.compactMap { item in
            item.reviewed.flatMap { $0 >= item.at ? $0.timeIntervalSince(item.at) : nil }
        }
        let recentRuns = runs.filter { $0.at >= since }
        turns = recentRuns.count
        dollars = recentRuns.reduce(0) { $0 + ($1.usd.isFinite ? max($1.usd, 0) : 0) }
    }

    private static func counts(_ proposals: [Proposal]) -> [CardKind: Counts] {
        var counts: [CardKind: Counts] = [:]
        for proposal in proposals where proposal.kind != .unknown {
            var entry = counts[proposal.kind] ?? Counts()
            entry.shown += 1
            switch proposal.state {
            case .done: entry.accepted += 1
            case .dismissed: entry.dismissed += 1
            case .open, .stale: entry.left += 1
            }
            counts[proposal.kind] = entry
        }
        return counts
    }

    /// Accepted over shown in the last week; nil when no card of the kind was shown.
    func acceptance(_ kind: CardKind) -> Double? {
        Self.share(cards[kind])
    }

    private static func share(_ counts: Counts?) -> Double? {
        guard let counts, counts.shown > 0 else { return nil }
        return Double(counts.accepted) / Double(counts.shown)
    }

    /// The kinds shown at least `minimumShown` times in two weeks and accepted under
    /// `underusedShare` of them, in `CardKind` order.
    var underused: [CardKind] {
        CardKind.allCases.filter { kind in
            guard let counts = twoWeeks[kind], counts.shown >= Self.minimumShown, let share = Self.share(counts) else { return false }
            return share < Self.underusedShare
        }
    }

    /// The median of the review delays; nil when no finished session was reviewed.
    var reviewLatency: TimeInterval? {
        let sorted = reviewDelays.sorted()
        guard !sorted.isEmpty else { return nil }
        let middle = sorted.count / 2
        return sorted.count % 2 == 1 ? sorted[middle] : (sorted[middle - 1] + sorted[middle]) / 2
    }

    var report: HelpingReport {
        HelpingReport(
            since: now.addingTimeInterval(-Self.week), until: now,
            cards: CardKind.allCases.compactMap { kind in
                cards[kind].map {
                    HelpingReport.Cards(kind: kind, shown: $0.shown, accepted: $0.accepted, dismissed: $0.dismissed, left: $0.left)
                }
            },
            feedShown: feedShown, feedPutAway: feedPutAway, stepsDone: stepsDone, reviewLatency: reviewLatency,
            reviewsCounted: reviewDelays.count, turns: turns, dollars: dollars, underused: underused)
    }
}

extension SupervisorMetrics {
    /// The tool that proposes each kind, as the model knows it.
    static func tool(of kind: CardKind) -> String? {
        switch kind {
        case .savePlan: PlanTools.proposePlan
        case .startBrief: DelegationTools.proposeSession
        case .startBriefs: DelegationTools.proposeSessions
        case .saveNote: MemoryTools.proposeNote
        case .retireNote: MemoryTools.proposeRetire
        case .giveGrant: DelegationTools.proposeGrant
        case .replyToSession: ProposalTools.proposeReply
        case .sessionControl: SessionControlTools.proposeSessionControl
        case .unknown: nil
        }
    }

    /// The paragraph a chat's system prompt gets while some kinds are underused; nil while none is.
    var underusedGuidance: String? {
        let tools = underused.compactMap(Self.tool(of:))
        guard !tools.isEmpty else { return nil }
        return "The user accepted few of your recent \(tools.joined(separator: ", ")) cards (under 30% in two weeks). "
            + "Propose them less: only when the user asks for one, or the case is clear."
    }

    /// The weekly briefing's figures, in the host's own words and the user's names of the kinds
    /// (`CardKind.label`); the tools' names are only for the model (`underusedGuidance`).
    var sentence: String {
        let shown = cards.values.reduce(0) { $0 + $1.shown }
        let accepted = cards.values.reduce(0) { $0 + $1.accepted }
        var parts = ["Last 7 days: \(accepted) of \(shown) cards accepted", "\(stepsDone) board steps done"]
        if let latency = reviewLatency { parts.append("reviews opened a median \(Self.duration(latency)) after a session finished") }
        parts.append("\(turns) Supervisor turns, $" + String(format: "%.2f", dollars))
        let underused = underused.map { $0.label.lowercased() }
        let tail = underused.isEmpty ? "" : " Offered less: \(underused.joined(separator: ", "))."
        return parts.joined(separator: "; ") + "." + tail
    }

    /// Whole minutes under two hours, else hours with one decimal.
    static func duration(_ seconds: TimeInterval) -> String {
        seconds < 7_200 ? "\(Int((seconds / 60).rounded())) min" : String(format: "%.1f h", seconds / 3_600)
    }
}
