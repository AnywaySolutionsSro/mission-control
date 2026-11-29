import Foundation
import MCProtocol

/// Starting a session: a launch with its handshake, or a restore from a replay
/// (`CodexSession+Restore.swift`), and what happens to the process when a start fails.
extension CodexSession {
    /// Checks the launch spec, spawns the process and completes the handshake. `ready` and
    /// `metrics` are emitted when the thread's reply is read, `catalog` and `limits` at the
    /// end. A spec that cannot be started from spawns nothing. A transport that attached to
    /// a process that was already running is asked for its replay first: the session is
    /// then restored from it (no handshake and no message is sent again; see
    /// `CodexSession+Restore.swift` for what may be), and the live stream is read only after
    /// the last record. On a later failure the process is stopped before this throws; a process
    /// that was already running is let go of instead (`refuseStart`).
    public func start() async throws(AgentFailure) {
        guard phase == .idle else { throw .refused("already started") }
        phase = .starting
        try checkLaunch()
        let lines: AsyncStream<TransportEvent>
        do {
            lines = try transport.start()
        } catch {
            note("launch failed")
            ended(Self.lostExit)
            throw .launchFailed("spawn")
        }
        unreadLines = lines
        // Until the transport says it launched the process, it may have been running before.
        var attached = true
        do {
            let replay = try await journaledReplay()
            attached = replay != nil
            if let replay {
                try fold(replay, live: true)
                // A process the journal says has exited is asked and read no more.
                if phase == .running {
                    settle()
                    read(lines)
                    armJournaledExpiry()
                    // A journal that ends inside the handshake: the reads it still owes.
                    let late = await completeReads()
                    await secure(through: late ? nil : pinSeq)
                    // The lists that changed while the journal was written are read again.
                    followWhatChanged()
                    await holdToPolicy()
                }
            } else {
                read(lines)
                try await handshake()
                await secure(through: nil)
            }
        } catch {
            throw await refuseStart(error, attached: attached, lines)
        }
    }

    /// The launch spec must be one a session can start from, or nothing is spawned or
    /// restored: the session ends at once, and the event stream with `exited`.
    func checkLaunch() throws(AgentFailure) {
        do {
            resumedThread = try launchedThread()
        } catch {
            note("launch refused: \(Self.code(of: error))")
            ended(Self.lostExit)
            throw error
        }
    }

    /// A start that failed. What `start()` throws is returned: a process that went away
    /// under the start is said as that, not as what the call says.
    /// - A process this start launched is stopped.
    /// - A process that was already running (`attached`) is stopped only when it must not
    ///   run at all (`mustStop`). For any other failure the session lets go of it
    ///   (`detach`): that this host cannot restore it is no reason to end what may be a
    ///   running turn.
    func refuseStart(_ error: AgentFailure, attached: Bool, _ lines: AsyncStream<TransportEvent>) async -> AgentFailure {
        let reason: AgentFailure = error == .notRunning ? .handshakeFailed("process ended") : error
        let stops = Self.mustStop(reason)
        if stops { failure = reason }
        note("handshake failed: \(Self.code(of: reason))")
        guard !attached || stops else {
            await detach()
            return reason
        }
        // The stream is read to its end: only `exited` on it says that the process ended.
        if pump == nil, phase != .ended { read(lines) }
        await halt(interruptFirst: false, grace: .zero)
        return reason
    }

    /// The failures after which a process that was already running is stopped: an account
    /// that would be billed per token, and a thread in a sandbox Octopod never asks for.
    static func mustStop(_ error: AgentFailure) -> Bool {
        error == .apiKeyInUse || error == .refused(sandboxNotLaunched)
    }

    /// Starts the reading of the transport's lines. From here on nothing is unread.
    func read(_ lines: AsyncStream<TransportEvent>) {
        unreadLines = nil
        pump = Task { await self.run(lines) }
    }

    /// For a shutdown that comes before the lines were ever read (a `stop()` while the
    /// replay is awaited): the stream is read to its end for its `exited` alone, because
    /// only that says the process ended. No other line is shown: nothing was restored.
    func readToEnd(_ lines: AsyncStream<TransportEvent>) async {
        for await event in lines {
            if case .exited(let exit) = event { await processExited(exit) }
        }
    }

    /// After a restore from a journal that ends inside the handshake: the reads of a start
    /// that have no answer in the journal are sent now, and then `catalog` is emitted. One
    /// an earlier host wrote is sent again, not waited for: its answer may never come, and
    /// each read has the session's request deadline. Each is optional, as at a live start. Returns false, and does nothing, when the fold already said the catalog.
    func completeReads() async -> Bool {
        guard var reads = pendingReads else { return false }
        let wanted: [CodexMethod] = [.accountRateLimitsRead, .modelList, .collaborationModeList, .skillsList(cwd: cwd)]
        // Once the session ended nothing more is asked: no answer would come.
        var asking = true
        for method in wanted where reads[method.name] == nil && asking {
            switch await call(method) {
            case .result(let value): reads[method.name] = value
            case .error: break
            // After one that timed out, or when the process is gone, the rest are not sent.
            case .failed: asking = false
            }
        }
        pendingReads = nil
        guard phase == .running else { return true }
        announce(
            limits: reads[Self.rateLimitsRead], models: reads[Self.modelList], modes: reads[Self.modeList], skills: reads[Self.skillsList],
            at: clock())
        note("ready: \(trusted ? "trusted" : "untrusted") folder")
        return true
    }
}
