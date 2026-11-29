import Foundation
import MCProtocol

/// The clean-up to review check (spec §17.1): after each housekeeping scan, one item with the
/// total size of the leftovers housekeeping does not remove by itself (class `needsReview`,
/// spec §16). Its action is "Review clean-up".
enum CleanupReviewCheck {
    /// The item is always the same one: its size tier is its facts.
    static let subject = "leftovers"
    /// Less than this is not worth the user's look.
    static let minimumBytes: Int64 = 100_000_000
    /// The tiers a dismissal is tied to, by their lower bound in bytes, largest first.
    static let tiers: [(atLeast: Int64, name: String)] = [
        (20_000_000_000, "20+ GB"), (5_000_000_000, "5-20 GB"), (1_000_000_000, "1-5 GB"), (0, "<1 GB"),
    ]

    /// The suggestion for `needsReviewBytes`, or nil under `minimumBytes`. The title gives
    /// the size in whole units, rounded down (`"2 GB"`, `"320 MB"`), and the detail the exact
    /// size. The facts are only its tier (`tiers`), so a dismissal holds while the leftovers
    /// grow a little and returns when they reach the next tier.
    static func fact(needsReviewBytes bytes: Int64) -> SuggestionFact? {
        guard bytes >= minimumBytes else { return nil }
        let size = bytes >= 1_000_000_000 ? "\(bytes / 1_000_000_000) GB" : "\(bytes / 1_000_000) MB"
        let tier = tiers.first { bytes >= $0.atLeast }!.name
        return SuggestionFact(
            kind: .cleanupReview, subject: subject, projectPath: nil, title: "\(size) of leftovers are worth a look",
            detail: "Housekeeping found \(HousekeepingFormat.bytes(bytes)) of leftovers it does not remove by itself. "
                + "Look through them in Housekeeping.",
            urgency: .info, facts: tier, action: .reviewCleanup)
    }
}
