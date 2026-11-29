import Foundation
import MCProtocol

/// Housekeeping: the host's scan for AI leftovers, and the clean-ups the user confirms.
/// Every `cleanUpLeftovers` here is a click on a confirmation that listed the exact items;
/// the host still checks each item again before it removes anything.
extension AppModel {
    public var canKeepHouse: Bool {
        connection == .connected && !housekeeping.isWorking
    }

    /// "Scan now".
    public func scanLeftovers() {
        guard canKeepHouse else { return }
        housekeeping.isWorking = true
        onSend(.scanLeftovers)
    }

    /// "Clean up…": opens the confirmation that lists what would be removed.
    public func beginCleanup() {
        guard canKeepHouse, housekeeping.card?.safeRows.isEmpty == false else { return }
        housekeeping.isConfirming = true
    }

    public func cancelCleanup() {
        housekeeping.isConfirming = false
    }

    /// The confirmation's button: removes the safe leftovers it listed.
    public func confirmCleanup() {
        guard canKeepHouse, housekeeping.isConfirming, let rows = housekeeping.card?.safeRows else { return }
        housekeeping.isConfirming = false
        housekeeping.isWorking = true
        onSend(.cleanUpLeftovers(ids: rows.map(\.id)))
    }

    /// The button of a clean-up the supervisor proposed in a thread.
    public func confirmProposedCleanup(messageId: UUID, proposal: CleanupProposalModel) {
        guard canKeepHouse, housekeeping.confirmed.insert(messageId).inserted else { return }
        housekeeping.isWorking = true
        onSend(.cleanUpLeftovers(ids: proposal.rows.map(\.id)))
    }

    // MARK: Host messages

    func applyHousekeeping(_ report: HousekeepingReport) {
        housekeeping.card = HousekeepingCardModel(report)
        housekeeping.isWorking = false
        if housekeeping.card?.safeRows.isEmpty == true {
            housekeeping.isConfirming = false
        }
    }

    /// The quiet summary, as a toast (`HousekeepingSummary.toast`): an error only when
    /// nothing was removed and something was left alone.
    func applyHousekeeping(_ result: HousekeepingResult) {
        let text = HousekeepingSummary.toast(result, records: housekeeping.card?.records ?? [])
        showToast(result.cleanedCount == 0 && result.failedCount > 0 ? .error : .info, text)
    }

    /// The link dropped: whatever was asked for will not be answered.
    func housekeepingLinkLost() {
        housekeeping.isWorking = false
        housekeeping.isConfirming = false
    }
}
