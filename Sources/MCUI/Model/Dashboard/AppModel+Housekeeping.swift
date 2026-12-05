import Foundation
import MCProtocol

/// Housekeeping: the host's scan for AI leftovers, and the clean-ups the user confirms.
/// Every `cleanUpLeftovers` here is a click on a confirmation that listed the exact items;
/// the host still checks each item again before it removes anything. A recent cleanup's
/// Restore and "Delete for good" name one record of the host's log by its id.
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

    // MARK: Recent cleanups

    /// A row's Restore: asks the Studio to put the item back from the Trash, once per row
    /// until the next report.
    public func restoreCleanup(_ id: UUID) {
        guard connection == .connected, cleanupRow(id)?.canRestore == true, housekeeping.changing.insert(id).inserted else { return }
        if housekeeping.confirmingPurge == id { housekeeping.confirmingPurge = nil }
        onSend(.restoreCleanup(id: id))
    }

    /// A row's "Delete for good…": opens its confirmation.
    public func beginPurge(_ id: UUID) {
        guard connection == .connected, cleanupRow(id)?.canDelete == true, !housekeeping.changing.contains(id) else { return }
        housekeeping.confirmingPurge = id
    }

    public func cancelPurge() {
        housekeeping.confirmingPurge = nil
    }

    /// The confirmation's Delete: the Studio deletes that one item of its Trash, once. From
    /// a laptop it is proven first (Touch ID); declining sends nothing and frees the row.
    public func confirmPurge() {
        guard connection == .connected, let id = housekeeping.confirmingPurge, cleanupRow(id)?.canDelete == true,
              housekeeping.changing.insert(id).inserted
        else { return }
        housekeeping.confirmingPurge = nil
        let store = housekeeping
        sendProven(.purgeCleanup(id: id), reason: Self.purgeReason, declined: { store.changing.remove(id) }) { proof in
            .purgeCleanup(id: id, proof: proof)
        }
    }

    static let purgeReason = "delete a folder from the Studio’s Trash for good"

    /// The host answered a request with an error: a row waiting on a restore or deletion gets
    /// its buttons back (the error itself is a toast).
    func housekeepingRequestFailed() {
        housekeeping.changing = []
    }

    private func cleanupRow(_ id: UUID) -> CleanupRowModel? {
        housekeeping.card?.recent.allRows.first { $0.id == id }
    }

    // MARK: Host messages

    func applyHousekeeping(_ report: HousekeepingReport) {
        housekeeping.card = HousekeepingCardModel(report)
        housekeeping.volumeTotalBytes = report.volumeTotalBytes
        housekeeping.isWorking = false
        if housekeeping.card?.safeRows.isEmpty == true {
            housekeeping.isConfirming = false
        }
        // The report says how each record stands now: a row can be asked about again.
        housekeeping.changing = []
        if let id = housekeeping.confirmingPurge, cleanupRow(id)?.canDelete != true {
            housekeeping.confirmingPurge = nil
        }
    }

    /// The quiet summary, as a toast (`HousekeepingSummary.toast`): an error only when
    /// nothing was removed and something was left alone.
    func applyHousekeeping(_ result: HousekeepingResult) {
        showToast(result.cleanedCount == 0 && result.failedCount > 0 ? .error : .info, HousekeepingSummary.toast(result))
    }

    /// The link dropped: whatever was asked for will not be answered.
    func housekeepingLinkLost() {
        housekeeping.isWorking = false
        housekeeping.isConfirming = false
        housekeeping.changing = []
        housekeeping.confirmingPurge = nil
    }
}
