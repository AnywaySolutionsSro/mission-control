import Foundation
import MCProtocol

/// A verdict sent to the host and not yet confirmed, with the record it was given on.
struct InFlightVerdict: Equatable {
    let record: DecisionRecord
    let verdict: Verdict
    let message: String?
    /// A plain verdict that may be re-sent as it is (see `removeOptimistically`).
    let resendable: Bool
    var resent = false

    func resending() -> InFlightVerdict {
        InFlightVerdict(record: record, verdict: verdict, message: message, resendable: resendable, resent: true)
    }
}
