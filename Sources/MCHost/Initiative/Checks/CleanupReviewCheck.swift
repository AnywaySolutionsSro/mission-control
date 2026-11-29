import Foundation
import MCProtocol

/// The clean-up to review check (spec §17.1): after each housekeeping scan, one item with the
/// total size of the leftovers housekeeping does not remove by itself (class `needsReview`,
/// spec §16). Its action is "Review clean-up".
enum CleanupReviewCheck {
    /// The item is always the same one: its size is its facts.
    static let subject = "leftovers"
    /// Less than this is not worth the user's look.
    static let minimumBytes: Int64 = 100_000_000

    /// The suggestion for `needsReviewBytes`, or nil under `minimumBytes`. The size is in
    /// whole decimal units, rounded down (`"2 GB"`, `"320 MB"`), so the facts, and with them
    /// a dismissal, do not change with every byte.
    static func fact(needsReviewBytes: Int64) -> SuggestionFact? {
        guard needsReviewBytes >= minimumBytes else { return nil }
        let size = needsReviewBytes >= 1_000_000_000
            ? "\(needsReviewBytes / 1_000_000_000) GB" : "\(needsReviewBytes / 1_000_000) MB"
        return SuggestionFact(
            kind: .cleanupReview, subject: subject, projectPath: nil, title: "\(size) of leftovers are worth a look",
            detail: "Housekeeping found leftovers it does not remove by itself. Look through them in Housekeeping.",
            urgency: .info, facts: size, action: .reviewCleanup)
    }
}
