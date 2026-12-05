import Foundation
import MCProtocol

/// The supervisor's monthly budget, set by the user (`SupervisorConfig` in the host's config
/// file). It spends only the plan's monthly API credit, so the cap can never be above it.
/// The warning and the hard stop are the user's own figures when given, never above the
/// cap; without them they are fixed shares of the cap ($160 and $190 of $200).
public struct SupervisorBudgetConfig: Codable, Sendable, Equatable {
    /// The Ultra plan's monthly API credit.
    public static let creditUSD = 200.0
    public static let warnFraction = 0.80
    public static let hardStopFraction = 0.95

    /// The user's switch: off, nothing runs and the supervisor reads as not configured.
    public var enabled: Bool
    public var monthlyCapUSD: Double
    /// The day of the month the plan's billing cycle (and the credit) resets, 1...31. `nil`
    /// until the user enters it: the supervisor stays `notConfigured`.
    public var billingDay: Int?
    /// Past this only on-demand runs start; `nil` means `warnFraction` of the cap.
    public var warnUSD: Double?
    /// Past this nothing runs; `nil` means `hardStopFraction` of the cap.
    public var hardStopUSD: Double?
    /// Whether scheduled ideas runs may start (`SupervisorConfig.scheduledIdeas`).
    public var scheduledIdeas: Bool
    /// When briefings run, if at all (`SupervisorConfig.briefings`).
    public var briefings: BriefingConfig
    /// Whether standing grants may be given and used (`SupervisorConfig.grantsEnabled`).
    public var grantsEnabled: Bool

    public init(
        monthlyCapUSD: Double = SupervisorBudgetConfig.creditUSD, billingDay: Int? = nil,
        enabled: Bool = true, warnUSD: Double? = nil, hardStopUSD: Double? = nil, scheduledIdeas: Bool = true,
        briefings: BriefingConfig = .standard, grantsEnabled: Bool = false
    ) {
        self.grantsEnabled = grantsEnabled
        self.enabled = enabled
        self.briefings = briefings
        self.scheduledIdeas = scheduledIdeas
        self.monthlyCapUSD = monthlyCapUSD
        self.billingDay = billingDay
        self.warnUSD = warnUSD
        self.hardStopUSD = hardStopUSD
    }

    /// The budget the user set in Settings.
    public init(_ config: SupervisorConfig) {
        self.init(
            monthlyCapUSD: config.monthlyCapUSD, billingDay: config.billingDay, enabled: config.enabled,
            warnUSD: config.warnUSD, hardStopUSD: config.hardStopUSD, scheduledIdeas: config.scheduledIdeas,
            briefings: config.briefings, grantsEnabled: config.grantsEnabled)
    }

    /// The cap, at most the credit; `nil` when it is not a positive number.
    var effectiveCapUSD: Double? {
        guard monthlyCapUSD.isFinite, monthlyCapUSD > 0 else { return nil }
        return min(monthlyCapUSD, Self.creditUSD)
    }

    /// Where nothing more runs: the user's figure or the cap's share, never above the cap.
    /// `nil` without a usable cap.
    var effectiveHardStopUSD: Double? {
        effectiveCapUSD.map { cap in min(Self.amount(hardStopUSD) ?? cap * Self.hardStopFraction, cap) }
    }

    /// Where scheduled runs stop: the user's figure or the cap's share, never above the
    /// hard stop. `nil` without a usable cap.
    var effectiveWarnUSD: Double? {
        guard let cap = effectiveCapUSD, let hardStop = effectiveHardStopUSD else { return nil }
        return min(Self.amount(warnUSD) ?? cap * Self.warnFraction, hardStop)
    }

    /// A positive, finite amount; anything else counts as not given.
    private static func amount(_ value: Double?) -> Double? {
        value.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
    }

    var validBillingDay: Int? {
        billingDay.flatMap { (1...31).contains($0) ? $0 : nil }
    }
}

/// Pure budget arithmetic: billing periods, states and admission.
enum BudgetPolicy {
    /// Costs are estimates from token counts and list prices, not the bill: every request is
    /// charged 5 % more than its estimate.
    static let costMargin = 1.05

    enum Decision: Equatable, Sendable {
        case admit
        case refuse(String)
    }

    /// Everything the state depends on. `spentUSD` includes requests in flight.
    struct Inputs: Equatable, Sendable {
        var hasKey: Bool
        /// The API answered 401/403 for the stored key.
        var keyRejected = false
        /// The API refused for credit or billing reasons this period (its message).
        var billingStop: String?
        var config: SupervisorBudgetConfig
        var spentUSD: Double
    }

    /// The billing period holding `date`: from the billing day (the month's last day when it
    /// is shorter, so 31 means 28 February) at midnight, to the next one.
    static func period(containing date: Date, billingDay: Int, calendar: Calendar) -> DateInterval {
        let month = calendar.dateInterval(of: .month, for: date)!.start
        let anchor = self.anchor(inMonthOf: month, billingDay: billingDay, calendar: calendar)
        if date >= anchor {
            let next = calendar.date(byAdding: .month, value: 1, to: month)!
            return DateInterval(start: anchor, end: self.anchor(inMonthOf: next, billingDay: billingDay, calendar: calendar))
        }
        let previous = calendar.date(byAdding: .month, value: -1, to: month)!
        return DateInterval(start: self.anchor(inMonthOf: previous, billingDay: billingDay, calendar: calendar), end: anchor)
    }

    private static func anchor(inMonthOf monthStart: Date, billingDay: Int, calendar: Calendar) -> Date {
        let days = calendar.range(of: .day, in: .month, for: monthStart)!.count
        return calendar.date(byAdding: .day, value: min(billingDay, days) - 1, to: monthStart)!
    }

    /// The state and why.
    static func state(_ inputs: Inputs) -> (SupervisorBudget.State, String?) {
        guard inputs.config.enabled else { return (.notConfigured, "the supervisor is turned off") }
        guard inputs.hasKey else { return (.notConfigured, "no API key stored") }
        guard !inputs.keyRejected else { return (.notConfigured, "API key rejected") }
        guard let cap = inputs.config.effectiveCapUSD else { return (.notConfigured, "no monthly cap set") }
        guard inputs.config.validBillingDay != nil else { return (.notConfigured, "no billing day set") }
        if let billingStop = inputs.billingStop { return (.stopped, "the API refused: \(billingStop)") }
        let spent = inputs.spentUSD
        let hardStop = inputs.config.effectiveHardStopUSD!
        if spent >= hardStop {
            return (.stopped, "hard stop reached: \(usd(spent)) of \(usd(hardStop)) spent; resumes next period")
        }
        if spent >= inputs.config.effectiveWarnUSD! {
            return (.limited, "warning threshold passed: \(usd(spent)) of \(usd(cap)); only on-demand runs")
        }
        return (.active, nil)
    }

    /// Whether a request that could cost `reservationUSD` may start now. It never may when it
    /// could take the period's spending past the hard stop, however many are in flight.
    static func admit(_ inputs: Inputs, origin: SupervisorRunOrigin, reservationUSD: Double) -> Decision {
        let (state, reason) = state(inputs)
        switch state {
        case .notConfigured, .stopped:
            return .refuse(reason!)
        case .limited where !origin.isAttended:
            return .refuse(reason!)
        case .limited, .active:
            let hardStop = inputs.config.effectiveHardStopUSD!
            guard inputs.spentUSD + reservationUSD <= hardStop else {
                return .refuse("this request could pass the hard stop of \(usd(hardStop))")
            }
            return .admit
        }
    }

    static func usd(_ value: Double) -> String {
        String(format: "$%.2f", value)
    }
}
