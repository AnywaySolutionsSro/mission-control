import Foundation
import MCProtocol

/// What the engine knows of the agents that run on the Studio without it (`LingeringSession`).
struct LingeringState {
    /// The TUIs of the last good listing of the tmux server (`LingeringTerminals`).
    var terminals: [LingeringTerminal] = []
    /// Codex sessions whose broker runs a thread this host cannot take over, in the order
    /// they were found.
    var agents: [String] = []
    /// The last listing failed: the reconcile tick lists again.
    var unlisted = false
    /// What clients were last told.
    var shown: [LingeringSession] = []
    /// Ids an End is under way for: a second End of one waits for nothing and does nothing.
    var ending: Set<String> = []
}

/// Agents that still run on the Studio and that the engine does not drive:
/// - **Terminal sessions from before the update.** A build from before structured sessions
///   ran each session's TUI in the app's tmux server. Migration 18 reset the sessions, so
///   the store no longer knows them, and their TUIs may still hold conversations. A
///   conversation one of them names is in use (`conversationIsFree`, `launchConversation`).
/// - **Agents that cannot be taken over.** A Codex broker whose thread was loaded writable
///   in a folder Codex no longer trusts: every attach is refused by the driver and lets go.
///
/// Both are listed to the user, who ends one with End (`endLingeringSessions`). Nothing here
/// ends anything on its own.
extension HostEngine {
    static let lingeringUnknown = "unknown terminal session"
    static let lingeringChanged = "the terminal session changed, so nothing was ended"
    static let lingeringNotEnded = "the terminal session did not end"
    static let lingeringNotStopped = "the agent could not be stopped"
    static let lingeringTmuxFailed = "tmux failed"
    static let lingeringInvalid = "invalid message"
    static let lingeringBusy = "session is busy"
    /// A refusal's code (`AgentFailure.refused`) for a conversation a lingering terminal
    /// holds, followed by the terminal's name.
    static let lingeringCodePrefix = "conversation in old terminal "
    /// The driver codes of a Codex attach refused for a folder Codex no longer trusts.
    static let untakeableCodes: Set<String> = [CodexSession.unexpectedSandbox, CodexSession.untrustedFolder]

    /// The refusal of a launch on a conversation the terminal `name` holds.
    static func lingeringRefusal(_ name: String) -> AgentFailure {
        .refused(lingeringCodePrefix + name)
    }

    /// What the user reads for it. `name` passed `TmuxController.validate`: letters,
    /// digits, `_` and `-`.
    static func lingeringText(_ name: String) -> String {
        lingeringTextPrefix + name + " from before the update. End it first."
    }

    static let lingeringTextPrefix = "This conversation is still open in the terminal session "


    /// The terminal that holds `conversation`, if one does.
    func lingeringHolder(of conversation: String) -> String? {
        let id = conversation.lowercased()
        return lingering.terminals.first { $0.conversationId == id }?.name
    }

    // MARK: Listing

    /// Lists the TUIs on the tmux server that are not the stored sessions' windows (I4's
    /// hand-offs, and the windows the tick closes) and not a sign-in window, then tells
    /// clients when the list changed. A listing that fails keeps the last one and is tried
    /// again on the tick.
    func listLingeringTerminals() async {
        let panes: [TmuxPane]
        let names: Set<String>
        do {
            panes = try await tmux.panes()
            names = Set(try store.sessions().map(\.name))
        } catch {
            lingering.unlisted = true
            log("host: listing the terminal sessions failed: \(error)")
            return
        }
        let signIns = Set([AgentKind.claude, .codex].map(LoginCoordinator.windowName))
        lingering.unlisted = false
        lingering.terminals = LingeringTerminals.find(in: panes, excluding: names.union(signIns), startTime: orphanProbe.startTime)
        publishLingering()
    }

    /// The reconcile tick: while something is listed, or the last listing failed, lists
    /// again, so a terminal that ended by itself leaves the list.
    func refreshLingering() async {
        guard !lingering.terminals.isEmpty || lingering.unlisted else { return }
        await listLingeringTerminals()
    }

    /// What clients are shown: the terminals, then the agents of sessions still stored.
    func lingeringList() -> [LingeringSession] {
        let agents = lingering.agents.compactMap(lingeringAgent)
        return LingeringSession.bounded(lingering.terminals.map(\.wire) + agents)
    }

    private func lingeringAgent(_ sessionId: String) -> LingeringSession? {
        guard let session = (try? session(sessionId)) ?? nil else { return nil }
        let record = try? store.launchRecord(sessionId: sessionId)
        return LingeringSession(
            id: LingeringTerminals.agentPrefix + sessionId, kind: .agent, agent: session.agent, name: session.title ?? session.name,
            conversationId: record?.conversationId, cwd: record?.workingDirectory)
    }

    /// Tells every client the list, when it is not what they were told last.
    func publishLingering() {
        let list = lingeringList()
        guard list != lingering.shown else { return }
        lingering.shown = list
        broadcast(.lingeringSessions(list))
    }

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

    /// `ClientMessage.endLingeringSessions`: the user's End or End all. Each id is looked up
    /// in the engine's own list and ended only while it is still the same: a terminal by its
    /// name, its pane's pid and that process's start time, read again now; an agent by a
    /// proven stop of its broker. The requester gets the list as it is afterwards, and the
    /// first reason one was not ended.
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

    /// Kills the terminal session `name` and waits until it and its process are gone
    /// (`TerminalHandoff.close`), only while tmux still lists a live pane of it with the
    /// listed pid running an agent, and the kernel still gives that pid the listed start
    /// time. Returns why not, or nil once it ended.
    private func endTerminal(_ name: String) async -> String? {
        guard let listed = lingering.terminals.first(where: { $0.name == name }) else { return Self.lingeringUnknown }
        let panes: [TmuxPane]
        do {
            panes = try await tmux.panes()
        } catch {
            return Self.lingeringTmuxFailed
        }
        let pane = panes.first { $0.session == name && $0.pid == listed.pid && !$0.dead }
        guard let pane, LingeringTerminals.agentCommand(pane.command)?.0 == listed.agent,
              let started = orphanProbe.startTime(listed.pid).flatMap(OrphanReaper.microseconds),
              started == OrphanReaper.microseconds(listed.startedAt)
        else {
            log("host: the terminal session \(name) is not what was listed; not ended")
            return Self.lingeringChanged
        }
        do throws(HandoffFailure) {
            try await handoff.close(window: name, processes: [listed.identity])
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
