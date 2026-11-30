import Foundation
import MCProtocol

/// A check for terminal sessions from before the update that keeps failing: shown, and two
/// ways out, both the user's (`HostEngine+Lingering`).
extension HostEngine {
    /// After this many failed listings in a row, before any good one, the check is shown stuck.
    static let lingeringStuckAfter = 3
    static func lingeringStuckNotice() -> String {
        "Octopod can't check for terminal sessions from before the update (tmux failed), so this session waits. "
            + "Use Retry or Continue without checking in the banner at the top of the window."
    }

    /// One more listing failed. The third in a row while nothing was ever listed tells every
    /// client, and each session that waits for the check (a live agent on a conversation
    /// this run did not start new) gets a notice.
    func listingFailed() async {
        lingering.failures += 1
        guard !lingering.checked, lingering.failures >= Self.lingeringStuckAfter, !lingering.stuck else { return }
        setStuck(true)
        log("host: the check for terminal sessions from before the update failed \(lingering.failures) times; shown")
        for sessionId in registry.liveIds.sorted() where conflictRefusal(sessionId) != nil {
            await note(Self.lingeringStuckNotice(), in: sessionId)
        }
    }

    /// Tells every client whether the check is stuck, when that changed.
    func setStuck(_ stuck: Bool) {
        guard lingering.stuck != stuck else { return }
        lingering.stuck = stuck
        broadcast(.lingeringCheckFailed(stuck))
    }

    /// A Retry this soon after the last listing lists nothing.
    static let lingeringRetryPause: TimeInterval = 1

    /// `ClientMessage.retryLingeringCheck`: lists now. The requester gets the state and the
    /// list. A retry while the check is not stuck, or within `lingeringRetryPause` of the last
    /// listing, lists nothing and gets the state alone.
    func retryLingeringCheck() async -> [ServerMessage] {
        // Stuck means listings were tried (`listingFailed`), so the last one has a time.
        guard lingering.stuck, let last = lingering.listedAt, clock().timeIntervalSince(last) >= Self.lingeringRetryPause else {
            return [.lingeringCheckFailed(lingering.stuck)]
        }
        await listLingeringTerminals()
        return [.lingeringCheckFailed(lingering.stuck), .lingeringSessions(lingeringList())]
    }

    /// `ClientMessage.skipLingeringCheck` (from a laptop with a presence proof): conversations
    /// are resumed without a listing. Logged. The tick goes on listing; what a later listing
    /// finds is held as ever.
    func skipLingeringCheck() async -> [ServerMessage] {
        if !lingering.checked {
            log("host: the user chose to continue without checking for terminal sessions from before the update")
        }
        lingering.checked = true
        lingering.failures = 0
        setStuck(false)
        return [.lingeringCheckFailed(false)]
    }
}
