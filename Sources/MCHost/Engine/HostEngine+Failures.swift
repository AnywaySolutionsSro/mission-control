import Foundation
import MCProtocol

/// Failures the user can see through (spec §7a rows 5–9): an agent that crashes, a full
/// disk, and a host whose own event log cannot be written. Each one shows what failed and
/// what the user can do, in Octopod's own words: no text of the agent's is shown as the
/// host's. Sign-in and the subscription's limits are `HostEngine+DriveEvents` and
/// `HostEngine+Usage`; a crash's notice and status are `HostEngine+Shutdown`.
extension HostEngine {
    static let diskFullNotice = "The Studio's disk is full. Sessions are paused."
    static let pausedNotice = "The Studio can't save this session's record. It is paused."
    static let resumedNotice = "The Studio can save again. The session continues."
    /// One push for the whole Studio, whichever sessions are paused (`PushGate` keys).
    static let diskPushKey = "studio-disk"
    static let storeWriteFailed =
        "The Studio can't save its records. Is its disk full? Sessions go on, and requests it can't record are refused."

    // MARK: Crash loops

    /// The session's agent crashed `CrashLoop.limit` times within `CrashLoop.window`:
    /// nothing starts it again by itself. The user's own Resume clears the count
    /// (`resumeInterrupted`).
    func isCrashLooping(_ sessionId: String) -> Bool {
        drive.crashes[sessionId]?.isLooping(at: clock()) ?? false
    }

    /// Counts a crash of the session's agent. True while it may still be started again by
    /// itself.
    @discardableResult
    func noteCrash(of sessionId: String) -> Bool {
        drive.crashes[sessionId, default: CrashLoop()].note(at: clock())
    }

    /// The agent crashed: clients show it (`SessionLifecycleState.crashed`) until an agent
    /// runs for the session again.
    func markCrashed(_ session: SessionInfo) async {
        drive.crashed.insert(session.id)
        await announceLifecycle(of: session)
    }

    /// An agent completed its handshake: the session's crash is over.
    func agentRuns(_ session: SessionInfo) async {
        guard drive.crashed.remove(session.id) != nil else { return }
        await announceLifecycle(of: session)
    }

    // MARK: A full disk

    /// The session's broker said what it can do (`AgentNotice.paused`). A change pauses or
    /// continues the session: a notice in its conversation, its lifecycle state, and a
    /// pause pushes once for the whole Studio. A report that changes nothing does nothing.
    func pauseReported(_ reason: SessionPause?, session: SessionInfo) async {
        guard drive.paused[session.id] != reason else { return }
        drive.paused[session.id] = reason
        if let reason {
            log("host: session \(session.id) is paused (\(reason.rawValue))")
            await note(Self.pauseNotice(reason), in: session.id)
            notify(.errored, sessionId: Self.diskPushKey, headline: AttentionPush.pausedHeadline(reason))
        } else {
            log("host: session \(session.id) continues")
            await note(Self.resumedNotice, in: session.id)
        }
        await announceLifecycle(of: session)
    }

    static func pauseNotice(_ reason: SessionPause) -> String {
        switch reason {
        case .diskFull: diskFullNotice
        case .unknown: pausedNotice
        }
    }

    /// What a message to a paused session gets: why it is paused. Nil while it runs.
    func pauseRefusal(_ sessionId: String) -> [ServerMessage]? {
        drive.paused[sessionId].map { [.error(Self.pauseNotice($0))] }
    }

    /// The agent is gone: so is what its broker said. A new broker says again.
    func forgetPause(of session: SessionInfo) async {
        guard drive.paused.removeValue(forKey: session.id) != nil else { return }
        await announceLifecycle(of: session)
    }

    // MARK: The host's own record

    /// Writes one event to the host's log (`Store.append`). The first write that fails tells
    /// every client once, in fixed words, and the caller hears the error as before: what it
    /// could not record it refuses. The next write that succeeds ends the state.
    func appendEvent(_ event: HostEvent) throws -> Int64 {
        do {
            let seq = try store.append(event)
            drive.storeFailing = false
            return seq
        } catch {
            if !drive.storeFailing {
                drive.storeFailing = true
                log("host: the event log cannot be written: \(error)")
                broadcast(.error(Self.storeWriteFailed))
            }
            throw error
        }
    }
}
