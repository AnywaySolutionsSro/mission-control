import Foundation
import MCProtocol

/// Listing the agents that cannot be taken over, and ending what lingers: only on the
/// user's End, only what is still the same process (`HostEngine+Lingering`).
extension HostEngine {
    static let lingeringUnknown = "unknown terminal session"
    static let lingeringChanged = "the terminal session changed, so nothing was ended"
    static let lingeringNotEnded = "the terminal session did not end"
    static let lingeringNotStopped = "the agent could not be stopped"
    static let lingeringTmuxFailed = "tmux failed"
    static let lingeringInvalid = "invalid message"
    static let lingeringBusy = "session is busy"
    /// The driver codes of a Codex attach refused for a folder Codex no longer trusts.
    static let untakeableCodes: Set<String> = [CodexSession.unexpectedSandbox, CodexSession.untrustedFolder]

    // MARK: Agents that cannot be taken over

    /// An attach to the session's broker failed in its driver: a Codex thread that Codex no
    /// longer trusts the folder of (`untakeableCodes`) is listed. Any other failure is not.
    func noteRefusedAttach(_ session: SessionInfo, _ error: AgentFailure) {
        guard session.agent == .codex, Self.untakeableCodes.contains(error.logWord),
              !lingering.agents.contains(session.id)
        else { return }
        lingering.agents.append(session.id)
        log("host: the agent of session \(session.id) cannot be taken over (\(error.logWord)); listed")
        publishLingering()
    }

    /// The session's agent was taken over, stopped or forgotten: it is no longer listed.
    func forgetLingering(_ sessionId: String) {
        guard let index = lingering.agents.firstIndex(of: sessionId) else { return }
        lingering.agents.remove(at: index)
        publishLingering()
    }

    // MARK: Ending

    /// `ClientMessage.endLingeringSessions`: the user's End or End all (from a laptop, with a
    /// presence proof for exactly these ids). Each id is looked up in the engine's own list
    /// and ended only while it is still the same: a terminal by its tmux session id, its
    /// pane's pid and that process's start time, read again now; an agent by a proven stop of
    /// its broker. The requester gets the list as it is afterwards, and the first reason one
    /// was not ended.
    func endLingeringSessions(_ ids: [String]) async -> [ServerMessage] {
        guard !ids.isEmpty, ids.count <= LingeringSession.maxCount else { return [.error(Self.lingeringInvalid)] }
        var failure: String?
        var asked: Set<String> = []
        for id in ids where asked.insert(id).inserted {
            guard id.utf8.count <= LingeringSession.maxIdBytes else {
                failure = failure ?? Self.lingeringUnknown
                continue
            }
            guard lingering.ending.insert(id).inserted else { continue }
            let refusal = await endLingering(id)
            lingering.ending.remove(id)
            failure = failure ?? refusal
        }
        await listLingeringTerminals()
        return [.lingeringSessions(lingeringList())] + (failure.map { [.error($0)] } ?? [])
    }

    private func endLingering(_ id: String) async -> String? {
        if id.hasPrefix(LingeringTerminals.terminalPrefix) {
            return await endTerminal(String(id.dropFirst(LingeringTerminals.terminalPrefix.count)))
        }
        if id.hasPrefix(LingeringTerminals.agentPrefix) {
            return await endAgent(String(id.dropFirst(LingeringTerminals.agentPrefix.count)))
        }
        return Self.lingeringUnknown
    }

    /// Kills the listed terminal session `name` by its tmux id and waits until it and its
    /// process are gone (`TerminalHandoff.close(sessionId:process:)`), only while tmux still
    /// lists a live pane of that id with the listed pid that reads as the listed agent, and
    /// the kernel still gives that pid the listed start time. Returns why not, or nil.
    private func endTerminal(_ name: String) async -> String? {
        guard let listed = lingering.terminals.first(where: { $0.name == name }) else { return Self.lingeringUnknown }
        let panes: [TmuxPane]
        do {
            panes = try await tmux.panes()
        } catch {
            return Self.lingeringTmuxFailed
        }
        let pane = panes.first { $0.sessionId == listed.sessionId && $0.pid == listed.pid && !$0.dead }
        guard let pane, LingeringTerminals.reading(pane, executable: orphanProbe.executable)?.agent == listed.agent,
              let started = orphanProbe.startTime(listed.pid).flatMap(OrphanReaper.microseconds),
              started == OrphanReaper.microseconds(listed.startedAt)
        else {
            log("host: the terminal session \(name) is not what was listed; not ended")
            return Self.lingeringChanged
        }
        do throws(HandoffFailure) {
            try await handoff.close(sessionId: listed.sessionId, process: listed.identity)
        } catch {
            log("host: the terminal session \(name) did not end")
            return Self.lingeringNotEnded
        }
        log("host: ended the terminal session \(name) from before the update, as the user asked")
        return nil
    }

    /// Stops the broker of a listed session that no driver holds, with proof
    /// (`stopColdAgent`); the session stays, and its next start launches an agent of its own.
    private func endAgent(_ sessionId: String) async -> String? {
        guard lingering.agents.contains(sessionId), isKnown(sessionId) else { return Self.lingeringUnknown }
        // Taken over meanwhile (an attach went through): nothing of it lingers.
        guard registry.session(sessionId) == nil else {
            forgetLingering(sessionId)
            return nil
        }
        guard drive.starting[sessionId] == nil else { return Self.lingeringBusy }
        guard await stopColdAgent(of: sessionId) else { return Self.lingeringNotStopped }
        forgetLingering(sessionId)
        log("host: stopped the agent of session \(sessionId), which could not be taken over, as the user asked")
        return nil
    }
}
