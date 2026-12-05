import Foundation
import MCProtocol

/// The supervisor's monthly spend limits against the API credit. Only the supervisor uses
/// the API key; work sessions never do.
public struct SupervisorConfig: Codable, Sendable, Equatable {
    public static let standard = SupervisorConfig(
        enabled: false, monthlyCapUSD: 200, warnUSD: 160, hardStopUSD: 190, billingDay: 1, brain: .apiOnly
    )
    /// Far above the credit, but low enough that a typo of an extra digit is refused.
    public static let maxCapUSD = SupervisorBudgetConfig.creditUSD
    public static let billingDays = 1...31

    /// Off until the user turns it on (and stores a key).
    public var enabled: Bool
    /// The credit for one billing period.
    public var monthlyCapUSD: Double
    /// Past this, only work the user asks for runs.
    public var warnUSD: Double
    /// Past this, nothing runs until the period resets.
    public var hardStopUSD: Double
    /// The day of the month the period starts (clamped to short months).
    public var billingDay: Int
    /// Whether the supervisor proposes ideas for active projects by itself (scheduled ideas,
    /// spec §17.2). On by default; off, no scheduled run starts.
    public var scheduledIdeas: Bool
    /// Which brain answers. Only stored so far: every run is answered by the API key
    /// (`APIBrain`) whatever it says.
    public var brain: BrainChoice
    /// The daily and weekly briefings (assistant spec §8.5, owner decision §16.4): on by default; the user can turn them off.
    public var briefings: BriefingConfig
    /// Whether the user may give standing grants (assistant spec §7, owner decision §16.2).
    /// Off by default; off, no grant can be given or used, and turning it off revokes every
    /// live grant.
    public var grantsEnabled: Bool

    public init(
        enabled: Bool, monthlyCapUSD: Double, warnUSD: Double, hardStopUSD: Double, billingDay: Int,
        scheduledIdeas: Bool = true, brain: BrainChoice = .apiOnly, briefings: BriefingConfig = .standard,
        grantsEnabled: Bool = false
    ) {
        self.grantsEnabled = grantsEnabled
        self.brain = brain
        self.briefings = briefings
        self.enabled = enabled
        self.scheduledIdeas = scheduledIdeas
        self.monthlyCapUSD = monthlyCapUSD
        self.warnUSD = warnUSD
        self.hardStopUSD = hardStopUSD
        self.billingDay = billingDay
    }

    /// Missing fields (an older or hand-edited file) take the standard values.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let standard = Self.standard
        enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? standard.enabled
        monthlyCapUSD = try container.decodeIfPresent(Double.self, forKey: .monthlyCapUSD) ?? standard.monthlyCapUSD
        warnUSD = try container.decodeIfPresent(Double.self, forKey: .warnUSD) ?? standard.warnUSD
        hardStopUSD = try container.decodeIfPresent(Double.self, forKey: .hardStopUSD) ?? standard.hardStopUSD
        billingDay = try container.decodeIfPresent(Int.self, forKey: .billingDay) ?? standard.billingDay
        scheduledIdeas = try container.decodeIfPresent(Bool.self, forKey: .scheduledIdeas) ?? standard.scheduledIdeas
        brain = try container.decodeIfPresent(BrainChoice.self, forKey: .brain) ?? standard.brain
        briefings = try container.decodeIfPresent(BriefingConfig.self, forKey: .briefings) ?? standard.briefings
        grantsEnabled = try container.decodeIfPresent(Bool.self, forKey: .grantsEnabled) ?? standard.grantsEnabled
    }

    /// What is wrong with the limits, in a line for Settings, or nil when they are usable.
    public var problem: String? {
        let amounts = [monthlyCapUSD, warnUSD, hardStopUSD]
        if amounts.contains(where: { !$0.isFinite || $0 <= 0 }) {
            return "The cap, warning and hard stop must be amounts above $0."
        }
        if monthlyCapUSD > Self.maxCapUSD {
            return "Keep the monthly cap at $\(Int(Self.maxCapUSD)) or less."
        }
        if !(warnUSD < hardStopUSD && hardStopUSD <= monthlyCapUSD) {
            return "The warning must be below the hard stop, and the hard stop no higher than the cap."
        }
        if !Self.billingDays.contains(billingDay) {
            return "The billing day must be from 1 to 31."
        }
        return briefings.problem
    }

    /// The billing period holding `date`: from the billing day of one month to the
    /// billing day of the next, both at midnight in `calendar`'s time zone. A day past a
    /// month's end means its last day.
    public func period(containing date: Date, calendar: Calendar) -> DateInterval {
        let month = calendar.dateComponents([.year, .month], from: date)
        let thisStart = start(year: month.year!, month: month.month!, calendar: calendar)
        let offset = date < thisStart ? -1 : 0
        let first = start(year: month.year!, month: month.month! + offset, calendar: calendar)
        let next = start(year: month.year!, month: month.month! + offset + 1, calendar: calendar)
        return DateInterval(start: first, end: next)
    }

    private func start(year: Int, month: Int, calendar: Calendar) -> Date {
        let firstOfMonth = calendar.date(from: DateComponents(year: year, month: month, day: 1))!
        let days = calendar.range(of: .day, in: .month, for: firstOfMonth)!.count
        return calendar.date(byAdding: .day, value: min(billingDay, days) - 1, to: firstOfMonth)!
    }
}

/// When the Supervisor writes its briefings (assistant spec §8.5, owner decision §16.4): one a
/// day, the first time a client is connected after `dailyHour`, and on `weeklyDay` the weekly
/// one instead. On by default (owner decision §16.4); the user can turn them off in Settings.
public struct BriefingConfig: Codable, Sendable, Equatable {
    public static let standard = BriefingConfig(enabled: true, dailyHour: 8, weeklyDay: 2)
    public static let hours = 0...23
    /// The calendar's weekdays: 1 is Sunday, 2 Monday, 7 Saturday.
    public static let weekdays = 1...7

    public var enabled: Bool
    /// The hour of the day (local time) from which the day's briefing may run.
    public var dailyHour: Int
    /// The weekday of the weekly briefing (`weekdays`).
    public var weeklyDay: Int

    public init(enabled: Bool, dailyHour: Int, weeklyDay: Int) {
        self.enabled = enabled
        self.dailyHour = dailyHour
        self.weeklyDay = weeklyDay
    }

    /// Missing fields take the standard values.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let standard = Self.standard
        enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? standard.enabled
        dailyHour = try container.decodeIfPresent(Int.self, forKey: .dailyHour) ?? standard.dailyHour
        weeklyDay = try container.decodeIfPresent(Int.self, forKey: .weeklyDay) ?? standard.weeklyDay
    }

    /// What is wrong with the times, in a line for Settings, or nil when they are usable.
    public var problem: String? {
        guard Self.hours.contains(dailyHour) else { return "The briefing hour must be from 0 to 23." }
        guard Self.weekdays.contains(weeklyDay) else { return "The weekly briefing's day must be a day of the week." }
        return nil
    }
}
