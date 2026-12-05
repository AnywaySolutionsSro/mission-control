import Foundation
import MCProtocol

/// Claude's subscription windows by the names it gives them: `rate_limit_event`'s
/// `rateLimitType` and the keys of its `unifiedWindows`, and the keys of `get_usage`'s
/// `rate_limits`. `five_hour` and `seven_day` count every model; `seven_day_<model>` (and
/// `five_hour_<model>`) counts one model alone, e.g. `seven_day_fable` is "Fable".
enum ClaudeWindows {
    static let lengths: [(name: String, minutes: Int)] = [("five_hour", 300), ("seven_day", 10_080)]
    /// Suffixes Claude's usage report is known to use for windows that are not one model's.
    static let notModels: Set<String> = ["oauth", "cowork", "overage", "extra"]
    /// A map with more names than this is read only this far (names in order).
    static let maxEntries = 16
    static let maxSuffixBytes = 16
    /// A reset further away than this, or not in the future, cannot be right and is dropped.
    static let maxResetAhead: TimeInterval = 31 * 24 * 60 * 60

    /// The window a name stands for, or nil for any other name: the model is the suffix,
    /// one lower-case word of letters and digits, capitalised.
    static func parse(_ name: String) -> (minutes: Int, model: String?)? {
        for length in lengths {
            if name == length.name { return (length.minutes, nil) }
            let lead = length.name + "_"
            guard name.hasPrefix(lead) else { continue }
            let suffix = String(name.dropFirst(lead.count))
            guard (1...maxSuffixBytes).contains(suffix.utf8.count), suffix.first?.isLetter == true,
                  suffix.unicodeScalars.allSatisfy({ ("a"..."z").contains($0) || ("0"..."9").contains($0) }),
                  !notModels.contains(suffix)
            else { return nil }
            return (length.minutes, suffix.prefix(1).uppercased() + suffix.dropFirst())
        }
        return nil
    }

    /// The windows of a name → window map. `scale` turns its `utilization` into a percent:
    /// 100 for a share (0…1, `rate_limit_event`), 1 for a percent (`get_usage`). The reset
    /// time is read from `resetKey`, as seconds since 1970 or an ISO 8601 date.
    static func windows(_ map: JSONValue?, scale: Double, resetKey: String, at now: Date) -> [UsageWindow] {
        guard case .object(let members)? = map else { return [] }
        return members.keys.sorted().prefix(maxEntries).compactMap { name in
            guard let (minutes, model) = parse(name), let value = members[name],
                  let used = ClaudeWireRead.number(value["utilization"]), used.isFinite, used >= 0
            else { return nil }
            return UsageWindow(
                usedPercent: used * scale, resetsAt: reset(value[resetKey], at: now), windowMinutes: minutes,
                observedAt: now, model: model)
        }
    }

    /// A reset time in the future and at most `maxResetAhead` away, else nil.
    static func reset(_ value: JSONValue?, at now: Date) -> Date? {
        let date: Date? = switch value {
        case .number(let seconds)?: seconds.isFinite ? Date(timeIntervalSince1970: seconds) : nil
        case .string(let text)?: text.utf8.count <= 64 ? ISO8601DateFormatter().date(from: text) : nil
        default: nil
        }
        return date.flatMap { $0 > now && $0 <= now + maxResetAhead ? $0 : nil }
    }

    /// `previous` with each of `fresh` put in place of the window of its length and model,
    /// shortest first.
    static func merged(_ fresh: [UsageWindow], into previous: [UsageWindow]) -> [UsageWindow] {
        var windows = previous
        for window in fresh {
            windows.removeAll { $0.windowMinutes == window.windowMinutes && $0.model == window.model }
            windows.append(window)
        }
        return AgentUsage.ordered(windows)
    }
}
