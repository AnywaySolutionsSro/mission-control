import Foundation
import MCProtocol

/// The disk pressure check (spec §17.1): the free space of the home folder's volume
/// (`DiskMeter.volume`) against the low-disk threshold. Under the threshold the item is
/// `soon`; under half of it, `urgent`. Its action is "Review clean-up".
enum DiskPressureCheck {
    /// How often the service measures.
    static let interval: TimeInterval = 3600
    /// The volume is always the one the home folder is on.
    static let subject = "home"

    /// The suggestion for `free` bytes of `total` (nil when the system does not say), or nil
    /// when `free` is at or over `threshold` or the threshold is not positive. Its numbers are
    /// whole decimal gigabytes; its facts are the urgency band alone (`"soon"`, `"urgent"`),
    /// so a dismissal returns only when things get materially worse.
    static func fact(free: Int64, total: Int64?, threshold: Int64) -> SuggestionFact? {
        guard threshold > 0, free < threshold else { return nil }
        let urgency: Suggestion.Urgency = free < threshold / 2 ? .urgent : .soon
        let freeText = gigabytes(free)
        let of = total.map { " of \(gigabytes($0))" } ?? ""
        return SuggestionFact(
            kind: .diskPressure, subject: subject, projectPath: nil, title: "Only \(freeText) free on the Studio",
            detail: "\(freeText)\(of) free, under the \(gigabytes(threshold)) that sessions and builds need. "
                + "Review clean-up to free space.",
            urgency: urgency, facts: urgency.rawValue, action: .reviewCleanup)
    }

    /// `"9 GB"`: whole decimal gigabytes, rounded down; a negative count reads as 0.
    private static func gigabytes(_ bytes: Int64) -> String {
        "\(max(bytes, 0) / 1_000_000_000) GB"
    }
}
