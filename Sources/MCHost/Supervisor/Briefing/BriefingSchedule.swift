import Foundation

/// When a briefing is due (assistant spec §8.5, owner decision §16.4). Pure: the service
/// passes when the last of each kind started (from the ledger, so a restart changes nothing)
/// and whether a client is connected.
///
/// At most one briefing a day: from `dailyHour`, the first time a client is connected, the
/// daily one, or on `weeklyDay` the weekly one instead. Nothing is caught up: a day without a
/// client has no briefing, and the next one does not make up for it.
enum BriefingSchedule {
    enum Due: String, Sendable, Equatable, CaseIterable {
        case daily, weekly

        /// How far back its news reaches at most.
        var window: TimeInterval {
            switch self {
            case .daily: 86_400
            case .weekly: 7 * 86_400
            }
        }
    }

    /// The briefing due at `now`, or nil: briefings off or their times unusable, no client,
    /// before the hour, or a briefing of either kind already started today (or, after the
    /// clock went back, later than today began).
    static func due(
        now: Date, lastDaily: Date?, lastWeekly: Date?, config: BriefingConfig, calendar: Calendar, clientActive: Bool
    ) -> Due? {
        guard config.enabled, config.problem == nil, clientActive else { return nil }
        let today = calendar.startOfDay(for: now)
        guard let hour = calendar.date(bySettingHour: config.dailyHour, minute: 0, second: 0, of: today), now >= hour,
              [lastDaily, lastWeekly].allSatisfy({ ($0 ?? .distantPast) < today })
        else { return nil }
        return calendar.component(.weekday, from: now) == config.weeklyDay ? .weekly : .daily
    }

    /// Whether a briefing fits under the day's ceiling of scheduled spending, which it shares
    /// with scheduled ideas (`ScheduledIdeasPolicy.dailyCeilingUSD`, $1.50): what scheduled runs
    /// spent today plus its own cap ($0.50). A spending that is not a finite, non-negative
    /// number leaves no room.
    static func hasRoom(scheduledSpentTodayUSD spent: Double) -> Bool {
        guard spent.isFinite, spent >= 0 else { return false }
        return spent + SupervisorRunKind.briefing.runCapUSD <= ScheduledIdeasPolicy.dailyCeilingUSD
    }

    /// Where the briefing's news starts: the last briefing it follows on (the last of either
    /// kind for a daily one, the last weekly one for a weekly one), but never before its
    /// window, and never after `now`.
    static func since(_ due: Due, now: Date, lastDaily: Date?, lastWeekly: Date?) -> Date {
        let last = due == .weekly ? lastWeekly : [lastDaily, lastWeekly].compactMap { $0 }.max()
        return min(max(last ?? .distantPast, now.addingTimeInterval(-due.window)), now)
    }
}
