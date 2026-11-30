import Foundation
import MCProtocol

extension SupervisorService {
    /// Today's unattended work against its daily limits, from the ledger: scheduled runs
    /// (ideas and briefings, `ScheduledIdeasPolicy.dailyCeilingUSD`) and wakes
    /// (`WakePolicy.maxPerDay`). Nil (logged) when the ledger cannot be read.
    func unattendedToday() -> UnattendedToday? {
        let start = calendar.startOfDay(for: clock())
        do {
            return UnattendedToday(
                scheduledUSD: try ledger.scheduledSpend(since: start), scheduledCeilingUSD: ScheduledIdeasPolicy.dailyCeilingUSD,
                wakes: try ledger.eventRuns(since: start), maxWakes: WakePolicy.maxPerDay)
        } catch {
            log("supervisor: cannot read today's unattended work: \(error)")
            return nil
        }
    }
}
