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

    public init(
        enabled: Bool, monthlyCapUSD: Double, warnUSD: Double, hardStopUSD: Double, billingDay: Int,
        scheduledIdeas: Bool = true, brain: BrainChoice = .apiOnly
    ) {
        self.brain = brain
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
        return nil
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
