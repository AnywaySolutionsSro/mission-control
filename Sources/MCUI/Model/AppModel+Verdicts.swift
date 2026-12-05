import Foundation
import MCProtocol

/// The decided feed and verdicts lost with a connection: merging what a snapshot says was
/// decided, re-sending a plain verdict once, and the toasts that say what happened.
extension AppModel {
    /// The snapshot's latest resolved decisions plus those already seen, newest first,
    /// so "Decided for you" survives a reconnect. The snapshot's copy of a record wins.
    func mergeDecided(_ resolved: [DecisionRecord]) {
        let ids = Set(resolved.map(\.id))
        let merged = (resolved + decided.filter { !ids.contains($0.id) }).enumerated()
            .sorted { a, b in
                let (dateA, dateB) = (a.element.decidedAt ?? a.element.createdAt, b.element.decidedAt ?? b.element.createdAt)
                return dateA != dateB ? dateA > dateB : a.offset < b.offset
            }
        decided = Self.capped(merged.map(\.element))
    }

    /// The host's answer to this client's verdict (`ServerMessage.decisionState`): a refused
    /// verdict's record, still pending, brings the card back; a resolved one settles it as
    /// `decisionResolved` does. It is no numbered event, so it may arrive after a resolution
    /// broadcast later: a pending record this client already saw resolved is older than that
    /// resolution and changes nothing.
    func applyDecisionState(_ record: DecisionRecord) {
        if record.status == .pending, decided.contains(where: { $0.id == record.id }) { return }
        apply(.decisionResolved(record))
    }

    /// At most `decidedLimit` of each kind, in order: what rules decided or expired (the
    /// feed) and what the user decided are capped apart, so neither crowds out the other.
    static func capped(_ records: [DecisionRecord]) -> [DecisionRecord] {
        var counts = (automatic: 0, user: 0)
        return records.filter { record in
            if DecidedRowModel.isAutomatic(record.decidedBy) {
                counts.automatic += 1
                return counts.automatic <= decidedLimit
            }
            counts.user += 1
            return counts.user <= decidedLimit
        }
    }

    /// A snapshot that still lists a decision whose verdict is in flight means the verdict
    /// may have been lost with the old connection. A plain verdict (`resendable`) on a record
    /// the snapshot lists unchanged, which `admitted` still accepts, is re-sent once (deciding
    /// is idempotent on the host). Anything else, or a second loss, is never sent again: the
    /// card comes back (with its form draft) and a toast asks the user to decide again.
    func retryLostVerdicts(_ newPending: [DecisionRecord]) {
        for record in newPending {
            guard let entry = inFlight[record.id] else { continue }
            let unchanged = entry.record == record
            if entry.resent || !entry.resendable || !unchanged
                || Self.admitted(.empty, for: record, verdict: entry.verdict) == nil {
                restoreLost(entry)
                showToast(.error, Self.lostMessage(record))
            } else {
                inFlight[record.id] = entry.resending()
                onSend(.decide(id: record.id, verdict: entry.verdict, message: entry.message))
            }
        }
    }

    /// Brings a lost verdict's card back as the user left it: its form and question drafts were
    /// kept while it was in flight, and a note it carried (Keep planning, a reply) is the reply
    /// draft again, unless the user is replying to something else by now.
    func restoreLost(_ entry: InFlightVerdict) {
        inFlight[entry.record.id] = nil
        guard let note = entry.message, !isReplying else { return }
        selection.decisionId = entry.record.id
        selection.reviewReplyId = nil
        replyDraft = note
        isReplying = true
    }

    static func newDeviceMessage(_ device: ClientDevice) -> String {
        "A new device connected from \(device.address). Review it in Settings › Security on the Studio."
    }

    static func lostMessage(_ record: DecisionRecord) -> String {
        "“" + CardText.plain(record.headline, maxLength: Limits.headline) + "”: couldn’t send — try again."
    }

    static func matches(_ status: DecisionStatus, _ verdict: Verdict) -> Bool {
        (status == .allowed && verdict == .allow) || (status == .denied && verdict == .deny)
    }

    static func conflictMessage(_ record: DecisionRecord) -> String {
        let headline = "“" + CardText.plain(record.headline, maxLength: Limits.headline) + "”"
        return record.status == .expired
            ? headline + " had already expired."
            : headline + " was already \(record.status.rawValue) elsewhere."
    }
}
