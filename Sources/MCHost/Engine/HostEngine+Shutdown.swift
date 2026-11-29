import Foundation
import MCProtocol

/// How agents end: by themselves, by a broker that was lost, and when the host quits.
extension HostEngine {
    static let agentGoneReason = "cancelled: the agent is not running"
    static let crashNotice = "The agent stopped unexpectedly."
    static let endedMidTurnNotice = "The agent ended during the turn."
    static let endedNotice = "The agent ended. Send a message or resume the session to continue."
    static let lostContactNotice = "Octopod lost contact with the agent. The session can be resumed after the next check."
    /// The last line of an agent's stderr is shown cut to this.
    static let maxCrashDetail = 120

    /// The agent's process is gone (`exited` is a driver's last event): it leaves the
    /// registry, its recorded process is forgotten and nothing of the session stays pending.
    ///
    /// - A crash shows the session errored (`SessionReducer`), with a notice that ends with
    ///   the last line of its stderr, cleaned; the phone hears of it.
    /// - An agent that ended by itself is interrupted: mid-turn by the reducer, and while
    ///   idle here, so the session reads as needing a resume and never as a live, idle one.
    /// - An agent the host stopped changes nothing: whoever stopped it sets the status.
    func agentExited(_ exit: AgentExit, was session: SessionInfo, now updated: SessionInfo) async {
        registry.remove(session.id)
        expireDecisions(of: session, reason: Self.agentGoneReason)
        do {
            try store.saveProcess(nil, executable: nil, sessionId: session.id)
        } catch {
            log("host: forgetting the process of session \(session.id) failed: \(error)")
        }
        switch exit.reason {
        case .requested:
            await flushTimeline(of: session.id)
        case .crashed:
            await closeTimeline(of: session.id, reason: Self.crashNotice(stderrTail: exit.stderrTail))
            if !drive.gate.suppressesSideEffects(session.id) { notify(.errored, session: updated) }
        case .endOfStream:
            let midTurn = session.status == .working || session.status == .waitingOnMe
            await closeTimeline(of: session.id, reason: midTurn ? Self.endedMidTurnNotice : Self.endedNotice)
            if session.status == .idle { _ = setStatus(of: session.id, to: .interrupted) }
        }
        // A journal that is being collected is deleted by its collection.
        if !drive.collecting.contains(session.id) { removeFolderWhenFree(of: session.id) }
        log("host: the agent of session \(session.id) exited (\(exit.reason.rawValue))")
    }

    /// The crash notice: fixed words, then the last non-empty line of the agent's stderr.
    /// That line is the agent's own text: cleaned, cut, and shown only as text.
    static func crashNotice(stderrTail: String) -> String {
        let last = stderrTail.split(whereSeparator: \.isNewline).last.map(String.init) ?? ""
        let detail = TextSanitizer.plain(last, maxLength: maxCrashDetail)
        return detail.isEmpty ? crashNotice : crashNotice + " " + detail
    }

    /// True when the agent ran under a broker that was lost (`DurableTransport.failure`):
    /// the stream's end then says nothing about the agent, which may still run. It is not a
    /// crash. The session is interrupted, and nothing is started for it until the brokers
    /// were scanned (`DriveState.unreachable`): a second agent on its conversation would
    /// write the same transcript.
    func lostContact(_ session: SessionInfo) async -> Bool {
        // With `.gone`, an `exited` that reaches the engine is the journal's own: proof.
        // (Without one in the journal the driver lets go instead: `eventsEnded`.)
        guard let durable = registry.transport(session.id) as? any DurableTransport,
              let failure = await durable.failure(), failure != .gone
        else { return false }
        registry.remove(session.id)
        drive.unreachable.insert(session.id)
        expireDecisions(of: session, reason: Self.agentGoneReason)
        await closeTimeline(of: session.id, reason: Self.lostContactNotice)
        _ = setStatus(of: session.id, to: .interrupted)
        log("host: lost the broker of session \(session.id) (\(failure)); its agent may still run")
        return true
    }

    // MARK: Quitting

    /// The quit (spec §6.2): every agent is let go of, all at once (`release`: a durable one
    /// is detached and runs on under its broker, any other is stopped), and this returns
    /// when that is done or `limit` has passed, whichever is first. From its first line on
    /// nothing is started any more. A launch that is under way lets go of its agent when it
    /// sees that. An agent of the host's own that outlives the limit is found and killed by
    /// the next run (`reapOrphans`).
    public func shutdownSessions(within limit: Duration = .seconds(10)) async {
        drive.stopping = true
        let drivers = registry.liveIds.sorted().compactMap { registry.remove($0)?.0 }
        guard !drivers.isEmpty else { return log("host: let go of 0 agents for the quit") }
        let releases = drivers.map { driver in Task { await self.release(driver) } }
        let (finished, signal) = AsyncStream<Void>.makeStream()
        let all = Task {
            for release in releases { await release.value }
            signal.yield()
        }
        let timer = Task {
            try? await Task.sleep(for: limit)
            signal.yield()
        }
        for await _ in finished { break }
        all.cancel()
        timer.cancel()
        log("host: let go of \(drivers.count) agents for the quit")
    }
}
