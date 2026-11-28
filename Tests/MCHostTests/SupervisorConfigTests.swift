import Foundation
import Testing
@testable import MCHost

@Suite struct SupervisorConfigTests {
    static let ntfy = NtfyConfig(topic: "mc-topic", enabled: false)

    @Test func theStandardLimitsAreTheCreditWithAMargin() {
        let standard = SupervisorConfig.standard
        #expect(!standard.enabled)
        #expect(standard.monthlyCapUSD == 200)
        #expect(standard.warnUSD == 160)
        #expect(standard.hardStopUSD == 190)
        #expect(standard.billingDay == 1)
        #expect(standard.problem == nil)
    }

    @Test func aConfigWrittenBeforeTheSupervisorDecodesWithItOff() throws {
        let old = #"""
        {"projectRoots":["~/code"],"ntfy":{"server":"https://ntfy.sh","topic":"mc-a","enabled":false},
         "claudePath":"/c","tmuxPath":"/t"}
        """#
        let config = try JSONDecoder().decode(HostConfig.self, from: Data(old.utf8))
        #expect(config.supervisor == .standard)
        #expect(config.projectRoots == ["~/code"])
    }

    @Test func missingSupervisorFieldsTakeTheStandardValues() throws {
        let partial = #"{"enabled":true,"billingDay":15}"#
        let config = try JSONDecoder().decode(SupervisorConfig.self, from: Data(partial.utf8))
        #expect(config == SupervisorConfig(enabled: true, monthlyCapUSD: 200, warnUSD: 160, hardStopUSD: 190, billingDay: 15))
        let empty = try JSONDecoder().decode(SupervisorConfig.self, from: Data("{}".utf8))
        #expect(empty == .standard)
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(SupervisorConfig.self, from: Data(#"{"billingDay":"15"}"#.utf8))
        }
    }

    @Test func theConfigRoundTripsThroughTheFile() throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("mc-sup-" + UUID().uuidString.prefix(8))
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("config.json")
        let supervisor = SupervisorConfig(enabled: true, monthlyCapUSD: 150, warnUSD: 100, hardStopUSD: 140, billingDay: 28)
        let config = HostConfig(projectRoots: ["~/code"], ntfy: Self.ntfy, claudePath: "/c", tmuxPath: "/t", supervisor: supervisor)
        try config.save(to: url)
        #expect(try HostConfig.load(from: url).supervisor == supervisor)
    }

    @Test(arguments: [
        (SupervisorConfig(enabled: true, monthlyCapUSD: 0, warnUSD: 160, hardStopUSD: 190, billingDay: 1), "above $0"),
        (SupervisorConfig(enabled: true, monthlyCapUSD: 200, warnUSD: -1, hardStopUSD: 190, billingDay: 1), "above $0"),
        (SupervisorConfig(enabled: true, monthlyCapUSD: .nan, warnUSD: 160, hardStopUSD: 190, billingDay: 1), "above $0"),
        (SupervisorConfig(enabled: true, monthlyCapUSD: 200, warnUSD: 160, hardStopUSD: .infinity, billingDay: 1), "above $0"),
        (SupervisorConfig(enabled: true, monthlyCapUSD: 20_000, warnUSD: 160, hardStopUSD: 190, billingDay: 1), "$10000 or less"),
        (SupervisorConfig(enabled: true, monthlyCapUSD: 200, warnUSD: 190, hardStopUSD: 190, billingDay: 1), "below the hard stop"),
        (SupervisorConfig(enabled: true, monthlyCapUSD: 200, warnUSD: 160, hardStopUSD: 210, billingDay: 1), "below the hard stop"),
        (SupervisorConfig(enabled: true, monthlyCapUSD: 200, warnUSD: 160, hardStopUSD: 190, billingDay: 0), "1 to 31"),
        (SupervisorConfig(enabled: true, monthlyCapUSD: 200, warnUSD: 160, hardStopUSD: 190, billingDay: 32), "1 to 31"),
    ])
    func unusableLimitsAreRefused(_ limits: SupervisorConfig, _ phrase: String) throws {
        let problem = try #require(limits.problem)
        #expect(problem.contains(phrase))
        let config = HostConfig(projectRoots: [], ntfy: Self.ntfy, claudePath: "/c", tmuxPath: "/t", supervisor: limits)
        #expect(throws: HostConfigError.invalidSupervisor(problem)) { try config.validate() }
    }

    @Test func theHardStopMayEqualTheCap() {
        let limits = SupervisorConfig(enabled: true, monthlyCapUSD: 200, warnUSD: 199.5, hardStopUSD: 200, billingDay: 31)
        #expect(limits.problem == nil)
    }

    // MARK: Billing periods

    static var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    static func day(_ year: Int, _ month: Int, _ day: Int, hour: Int = 0) -> Date {
        utc.date(from: DateComponents(year: year, month: month, day: day, hour: hour))!
    }

    func period(day billingDay: Int, at date: Date) -> DateInterval {
        var limits = SupervisorConfig.standard
        limits.billingDay = billingDay
        return limits.period(containing: date, calendar: Self.utc)
    }

    @Test func aPeriodRunsFromTheBillingDayToTheNextMonths() {
        let after = period(day: 15, at: Self.day(2026, 11, 28, hour: 9))
        #expect(after == DateInterval(start: Self.day(2026, 11, 15), end: Self.day(2026, 12, 15)))
        let before = period(day: 15, at: Self.day(2026, 11, 3))
        #expect(before == DateInterval(start: Self.day(2026, 10, 15), end: Self.day(2026, 11, 15)))
        let onTheDay = period(day: 15, at: Self.day(2026, 11, 15))
        #expect(onTheDay.start == Self.day(2026, 11, 15))
    }

    @Test func periodsCrossTheYearAndClampToShortMonths() {
        let december = period(day: 1, at: Self.day(2026, 12, 31, hour: 23))
        #expect(december == DateInterval(start: Self.day(2026, 12, 1), end: Self.day(2027, 1, 1)))
        let january = period(day: 31, at: Self.day(2027, 1, 5))
        #expect(january == DateInterval(start: Self.day(2026, 12, 31), end: Self.day(2027, 1, 31)))
        let february = period(day: 31, at: Self.day(2027, 2, 28, hour: 12))
        #expect(february == DateInterval(start: Self.day(2027, 2, 28), end: Self.day(2027, 3, 31)))
        let beforeShort = period(day: 31, at: Self.day(2027, 2, 27))
        #expect(beforeShort == DateInterval(start: Self.day(2027, 1, 31), end: Self.day(2027, 2, 28)))
    }

    // MARK: Live reload

    @Test func reconfiguringTheEngineAppliesNewLimits() async throws {
        let harness = try EngineHarness()
        defer { harness.cleanup() }
        #expect(await harness.engine.supervisorConfig == .standard)
        var edited = harness.config
        edited.supervisor = SupervisorConfig(enabled: true, monthlyCapUSD: 120, warnUSD: 80, hardStopUSD: 110, billingDay: 9)
        await harness.engine.reconfigure(edited, notifier: nil)
        #expect(await harness.engine.supervisorConfig == edited.supervisor)
    }
}
