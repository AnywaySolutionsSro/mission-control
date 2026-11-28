import Foundation
import MCProtocol

/// Claude Code's `statusLine` command input (`model`, `context_window`, `cost`,
/// `rate_limits`), reduced to what the host stores, and the short line printed back.
enum StatusLine {
    /// Printed when the input reports nothing usable.
    static let fallback = "AI Mission Control"
    static let separator = " · "

    static func report(from input: JSONValue) -> StatusReport {
        let limits = input["rate_limits"]
        return StatusReport(
            model: HookFields.modelName(input["model"]?["display_name"]) ?? HookFields.modelName(input["model"]?["id"]),
            contextUsedPercent: HookFields.percent(input["context_window"]?["used_percentage"]),
            costUSD: HookFields.cost(input["cost"]?["total_cost_usd"]),
            fiveHourPercent: HookFields.percent(limits?["five_hour"]?["used_percentage"]),
            fiveHourResetsAt: HookFields.epochSeconds(limits?["five_hour"]?["resets_at"]),
            sevenDayPercent: HookFields.percent(limits?["seven_day"]?["used_percentage"]),
            sevenDayResetsAt: HookFields.epochSeconds(limits?["seven_day"]?["resets_at"])
        )
    }

    /// For example `Opus 5.5 · ctx 42% · 5h 23% · 7d 41%`. Plain text only: the model name
    /// was sanitised and the rest are numbers.
    static func line(for report: StatusReport) -> String {
        let parts = [
            report.model,
            report.contextUsedPercent.map { "ctx \(whole($0))%" },
            report.fiveHourPercent.map { "5h \(whole($0))%" },
            report.sevenDayPercent.map { "7d \(whole($0))%" },
        ].compactMap { $0 }
        return parts.isEmpty ? fallback : parts.joined(separator: separator)
    }

    /// Percentages are already clamped to 0...100, so the conversion cannot trap.
    private static func whole(_ percent: Double) -> Int {
        Int(percent.rounded())
    }
}
