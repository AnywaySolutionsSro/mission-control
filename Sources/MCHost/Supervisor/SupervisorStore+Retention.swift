import Foundation
import MCProtocol

/// How long the Supervisor's history is kept (task ZF2, audit M7 and M8). The sweep runs when
/// the service starts and then once a day from the initiative tick (`pruneHistoryIfDue`).
///
/// - A thread keeps its newest `SupervisorStore.threadLimit` messages; older ones go once they
///   are `maxHistoryAge` old, with their actions and contexts. A card whose message is gone
///   can no longer be acted on (`openRecord` turns its record stale).
/// - A project keeps its newest `keptSummaries` summaries.
/// - A dismissed idea goes once it is `maxHistoryAge` old.
/// - An open proposal record turns `stale` once it is `maxOpenAge` old. A settled record goes
///   once it is `maxHistoryAge` old; its brief starts stay.
///
/// Never pruned, by design: the run ledger (`supervisor_runs`, an audit trail its trigger
/// guards), the single-use rows (brief claims and starts, proposal starts, grant uses), and the
/// grants and their audit, which are append-only and read with a bound.
extension SupervisorStore {
    static let maxHistoryAge: TimeInterval = 180 * 24 * 3_600
    static let maxOpenAge: TimeInterval = 30 * 24 * 3_600
    static let keptSummaries = 16

    /// Deletes what is past its keep (see above) as of `now`. Tables not made yet are made
    /// first, so an older database is swept the same way.
    func pruneHistory(now: Date) throws {
        let old = SQLValue.real(now.timeIntervalSince1970 - Self.maxHistoryAge)
        try store.withDatabase { db in
            try ProposalStore.makeSchema(db)
            try db.transaction {
                try db.execute(
                    """
                    DELETE FROM supervisor_messages WHERE at < ? AND rowid NOT IN (
                        SELECT rowid FROM (SELECT rowid, ROW_NUMBER() OVER (
                            PARTITION BY project_path ORDER BY at DESC, rowid DESC) AS n FROM supervisor_messages)
                        WHERE n <= ?)
                    """, [old, .int(Int64(Self.threadLimit))])
                try db.execute("DELETE FROM supervisor_message_actions WHERE message_id NOT IN (SELECT id FROM supervisor_messages)")
                try db.execute("DELETE FROM supervisor_message_contexts WHERE message_id NOT IN (SELECT id FROM supervisor_messages)")
                try db.execute(
                    """
                    DELETE FROM supervisor_summaries WHERE rowid NOT IN (
                        SELECT rowid FROM (SELECT rowid, ROW_NUMBER() OVER (
                            PARTITION BY project_path ORDER BY generated_at DESC, rowid DESC) AS n FROM supervisor_summaries)
                        WHERE n <= ?)
                    """, [.int(Int64(Self.keptSummaries))])
                try db.execute("DELETE FROM supervisor_ideas WHERE status = 'dismissed' AND updated_at < ?", [old])
                try db.execute(
                    "UPDATE supervisor_proposals SET state = 'stale', updated_at = ? WHERE state = 'open' AND created_at < ?",
                    [.real(now.timeIntervalSince1970), .real(now.timeIntervalSince1970 - Self.maxOpenAge)])
                try db.execute(
                    "DELETE FROM supervisor_brief_revisions WHERE proposal_id IN (SELECT id FROM supervisor_proposals WHERE state != 'open')")
                try db.execute("DELETE FROM supervisor_proposals WHERE state != 'open' AND updated_at < ?", [old])
            }
        }
    }
}

extension SupervisorService {
    /// How often the history is swept after the start.
    static let historyPruneInterval: TimeInterval = 24 * 3_600

    /// Sweeps the history (`SupervisorStore.pruneHistory`) when the last sweep is a day old or
    /// there was none; a failure is logged and tried again on the next tick.
    func pruneHistoryIfDue() {
        let now = clock()
        if let last = lastHistoryPrune, now.timeIntervalSince(last) < Self.historyPruneInterval { return }
        do {
            try ledger.pruneHistory(now: now)
            lastHistoryPrune = now
        } catch {
            log("supervisor: cannot prune the history: \(error)")
        }
    }
}
