import Foundation
import MCProtocol

/// Settings › Supervisor › "Is it helping?" and the two rules that use its counts
/// (`SupervisorMetrics`): read from the store on demand, never recorded as events.
extension SupervisorService {
    /// Sessions whose review time is looked up, at most (the most recent first).
    static let maxReviewLookups = 512
    /// Bytes of a stored action read to tell its kind: its first key (`{"startBrief":…`).
    static let actionKindBytes = 64

    /// The answer to `supervisorHelping`; a store failure is refused.
    func helpingReply() async -> [ServerMessage] {
        guard let metrics = await metrics() else { return [.error(HostErrorText.storeFailure)] }
        return [.supervisorHelping(metrics.report)]
    }

    /// The last two weeks' counts; nil (logged) when the store cannot be read.
    func metrics() async -> SupervisorMetrics? {
        let now = clock()
        let since = now.addingTimeInterval(-SupervisorMetrics.fortnight)
        do {
            let proposals = try metricProposals(since: since)
            let (feed, runs) = try (metricFeed(since: since), metricRuns(since: since))
            // The sessions that ended in the window, the most recent first, at most `maxRows`.
            let ended = try sessions.sessions().filter { [.done, .errored].contains($0.status) && $0.lastActivity >= since }
                .sorted { $0.lastActivity > $1.lastActivity }.prefix(SupervisorMetrics.maxRows)
            let linked = Set(try boardStore.board().flatMap(\.steps).compactMap(\.sessionId))
            let steps = ended.filter { $0.status == .done && linked.contains($0.id) }.map(\.lastActivity)
            var finished: [SupervisorMetrics.Finished] = []
            for session in ended.prefix(Self.maxReviewLookups) {
                finished.append(SupervisorMetrics.Finished(at: session.lastActivity, reviewed: await app.reviewOpenedAt(session.id)))
            }
            return SupervisorMetrics(now: now, proposals: proposals, feed: feed, steps: steps, finished: finished, runs: runs)
        } catch {
            log("supervisor: cannot count what the Supervisor did: \(error)")
            return nil
        }
    }

    /// The proposals shown since `since`: kind, state and time, never the action's text.
    private func metricProposals(since: Date) throws -> [SupervisorMetrics.Proposal] {
        try sessions.withDatabase { db in
            try db.query(
                "SELECT substr(action, 1, ?), state, created_at FROM supervisor_proposals WHERE created_at >= ? "
                    + "ORDER BY created_at DESC LIMIT ?",
                [.int(Int64(Self.actionKindBytes)), .real(since.timeIntervalSince1970), .int(Int64(SupervisorMetrics.maxRows))]
            ) { row in
                SupervisorMetrics.Proposal(
                    kind: Self.cardKind(ofStoredAction: try row.text(0)),
                    state: SupervisorProposal.State(rawValue: try row.text(1)) ?? .stale,
                    at: Date(timeIntervalSince1970: row.real(2)))
            }
        }
    }

    /// The kind named by a stored action's first key; `.unknown` for anything else.
    static func cardKind(ofStoredAction prefix: String) -> CardKind {
        guard prefix.hasPrefix("{\""), let name = prefix.dropFirst(2).split(separator: "\"", maxSplits: 1).first else { return .unknown }
        return CardKind(rawValue: String(name)) ?? .unknown
    }

    /// Feed items first shown since `since`, and whether the user dismissed or snoozed each.
    private func metricFeed(since: Date) throws -> [(firstSeen: Date, putAway: Bool)] {
        try sessions.withDatabase { db in
            try db.query(
                "SELECT first_seen, dismissed_facts IS NOT NULL OR snoozed_until IS NOT NULL FROM supervisor_suggestions "
                    + "WHERE first_seen >= ? ORDER BY first_seen DESC LIMIT ?",
                [.real(since.timeIntervalSince1970), .int(Int64(SupervisorMetrics.maxRows))]
            ) { (firstSeen: Date(timeIntervalSince1970: $0.real(0)), putAway: $0.int(1) != 0) }
        }
    }

    /// The ledger's runs since `since`, with what each cost or holds in flight.
    private func metricRuns(since: Date) throws -> [(at: Date, usd: Double)] {
        try sessions.withDatabase { db in
            try db.query(
                "SELECT started_at, charged_usd + reserved_usd FROM supervisor_runs WHERE started_at >= ? "
                    + "ORDER BY started_at DESC LIMIT ?",
                [.real(since.timeIntervalSince1970), .int(Int64(SupervisorMetrics.maxRows))]
            ) { (at: Date(timeIntervalSince1970: $0.real(0)), usd: $0.real(1)) }
        }
    }

    /// A chat's guidance, with the underused-cards paragraph while some kind is underused. Reads
    /// only the proposals; a store failure (logged) adds nothing.
    func guidance(_ guidance: [String]) -> [String] {
        let now = clock()
        do {
            let proposals = try metricProposals(since: now.addingTimeInterval(-SupervisorMetrics.fortnight))
            let metrics = SupervisorMetrics(now: now, proposals: proposals, feed: [], steps: [], finished: [], runs: [])
            return guidance + (metrics.underusedGuidance.map { [$0] } ?? [])
        } catch {
            log("supervisor: cannot count the cards the user accepted: \(error)")
            return guidance
        }
    }
}
