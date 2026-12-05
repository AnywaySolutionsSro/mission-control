import Foundation
import MCProtocol

/// How agents end: by themselves, by a broker that was lost, and when the host quits.
extension HostEngine {
    static let agentGoneReason = "cancelled: the agent is not running"
    static let crashNotice = "The agent stopped unexpectedly."
    static let crashLoopNotice = "The agent stopped unexpectedly three times within a minute. Octopod will not start it again by itself. Resume the session to try again."
    static let endedMidTurnNotice = "The agent ended during the turn."
    static let endedNotice = "The agent ended. Send a message or resume the session to continue."
    static let lostContactNotice = "Octopod lost contact with the agent. The session can be resumed after the next check."
    /// What comes before the agent's own last line of stderr.
    static let crashDetailLead = "It last wrote: "
    /// The last line of an agent's stderr is shown cut to this.
    static let maxCrashDetail = 120

    /// The agent's process is gone (`exited` is a driver's last event): it leaves the
    /// registry, its recorded process is forgotten and nothing of the session stays pending.
    ///
    /// - A crash shows the session errored (`SessionReducer`), with a notice that ends with
    ///   the last line of its stderr, cleaned; the phone hears that the agent crashed. The
    ///   third crash within a minute says instead that the agent is not started again by
    ///   itself (spec §6.6, `CrashLoop`). The conversation stays: Resume continues it.
    /// - An agent that ended by itself is interrupted: mid-turn by the reducer, and while
    ///   idle here, so the session reads as needing a resume and never as a live, idle one.
    /// - An agent the host stopped changes nothing: whoever stopped it sets the status.
    ///
    /// The exit is its own driver's (`generation`): a driver registered by a later launch is
    /// never removed by it, nor is that launch's recorded process forgotten.
    func agentExited(
        _ exit: AgentExit, was session: SessionInfo, now updated: SessionInfo, generation: Int?
    ) async {
        // An open in a terminal that waits for this agent to be gone hears of it here.
        noteExitHandled(of: session.id, generation: generation)
        let registered = registry.generation(of: session.id)
        if registered == generation { registry.remove(session.id) }
        if registered == nil || registered == generation {
            drive.agentModes[session.id] = nil
            forgetProcess(of: session.id)
        }
        expireDecisions(of: session, reason: Self.agentGoneReason)
        await forgetPause(of: updated)
        switch exit.reason {
        case .requested:
            await flushTimeline(of: session.id)
        case .crashed:
            let looping = !noteCrash(of: session.id)
            await markCrashed(updated)
            await closeTimeline(
                of: session.id, reason: looping ? Self.crashLoopNotice : Self.crashNotice(stderrTail: exit.stderrTail))
            if !drive.gate.suppressesSideEffects(session.id) {
                let project = URL(fileURLWithPath: session.projectPath).lastPathComponent
                notify(.errored, sessionId: session.id, headline: AttentionPush.crashedHeadline(project: project))
            }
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
    /// That line is the agent's own text: cleaned, cut, shown only as text, and quoted as
    /// what the agent wrote, never as the host's words.
    static func crashNotice(stderrTail: String) -> String {
        let last = stderrTail.split(whereSeparator: \.isNewline).last.map(String.init) ?? ""
        let detail = TextSanitizer.plain(last, maxLength: maxCrashDetail)
        return detail.isEmpty ? crashNotice : crashNotice + " " + crashDetailLead + "“" + detail + "”"
    }

    /// True when the agent ran under a broker that was lost (`DurableTransport.failure`):
    /// the stream's end then says nothing about the agent, which may still run. It is not a
    /// crash. The session is interrupted, and nothing is started for it until the brokers
    /// were scanned (`DriveState.unreachable`): a second agent on its conversation would
    /// write the same transcript.
    ///
    /// A broker that is gone (`.gone`) hands over its journal's exit: one that is not a
    /// crash is the broker's own record that the agent ended, so it is an exit like any
    /// other (`agentExited`: the recorded process is forgotten), not a lost contact. A crash
    /// there may mean "no exit was recorded", and stays a lost contact.
    func lostContact(_ sessionId: String, exit: AgentExit) async -> Bool {
        guard let durable = registry.transport(sessionId) as? any DurableTransport,
              let failure = await durable.failure()
        else { return false }
        if failure == .gone, exit.reason != .crashed { return false }
        registry.remove(sessionId)
        drive.unreachable.insert(sessionId)
        log("host: lost the broker of session \(sessionId) (\(failure)); its agent may still run")
        // Read after the wait, so what is stored is what the session is now.
        if let session = try? session(sessionId) {
            expireDecisions(of: session, reason: Self.agentGoneReason)
            await closeTimeline(of: sessionId, reason: Self.lostContactNotice)
            _ = setStatus(of: sessionId, to: .interrupted)
        }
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
