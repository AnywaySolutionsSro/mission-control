import Foundation

/// Fixed, locale-independent formatting for the dashboard's numbers.
enum DashboardFormat {
    static func percent(_ value: Double) -> String {
        "\(Int(value.rounded())) %"
    }

    /// Binary units with one decimal: "12.3 GB".
    static func bytes(_ value: UInt64) -> String {
        let units = ["KB", "MB", "GB", "TB", "PB"]
        var amount = Double(value) / 1_024
        var unit = 0
        while amount >= 1_024, unit < units.count - 1 {
            amount /= 1_024
            unit += 1
        }
        return String(format: "%.1f %@", amount, units[unit])
    }

    static func dollars(_ value: Double) -> String {
        String(format: "$%.2f", value)
    }

    /// "2d 4h", "3h 12m", "5m", "<1m".
    static func duration(_ seconds: TimeInterval) -> String {
        let total = Int(max(seconds, 0) / 60)
        let (days, hours, minutes) = (total / 1_440, total / 60 % 24, total % 60)
        if days > 0 { return "\(days)d \(hours)h" }
        if hours > 0 { return "\(hours)h \(minutes)m" }
        return total > 0 ? "\(minutes)m" : "<1m"
    }

    /// "resets in 2d 4h", or "reset due" once the time has passed.
    static func resets(at date: Date?, now: Date) -> String? {
        guard let date else { return nil }
        let left = date.timeIntervalSince(now)
        return left > 0 ? "resets in " + duration(left) : "reset due"
    }
}
