import Foundation
import MCProtocol

/// What the engine knows of the agents that run on the Studio without it (`LingeringSession`).
struct LingeringState {
    /// The TUIs of the last good listing of the tmux server (`LingeringTerminals`).
    var terminals: [LingeringTerminal] = []
    /// Codex sessions whose broker runs a thread this host cannot take over, in the order
    /// they were found.
    var agents: [String] = []
    /// False from the start of `start(after:)` until a listing succeeds: meanwhile no
    /// conversation is resumed. The host serves no client before its engine's start
    /// (`HostRuntime`); an engine that is never started (tests) lists nothing.
    var checked = true
    /// The last listing failed: the reconcile tick lists again.
    var unlisted = false
    /// Listings that failed one after the other.
    var failures = 0
    /// Clients were told the check is stuck (`lingeringCheckFailed`).
    var stuck = false
    /// When tmux was last asked for its panes.
    var listedAt: Date?
    /// Sessions whose conversation a listed TUI may run too, with that TUI's name: they are
    /// held (`conflictRefusal`) until it leaves the list.
    var conflicts: [String: String] = [:]
    /// Conversations this run started new: no TUI listed before ran them, so a TUI's folder
    /// does not hold them (its id still does). Forgotten with the run.
    var fresh: Set<String> = []
    /// What clients were last told.
    var shown: [LingeringSession] = []
    /// Ids an End is under way for: a second End of one waits for nothing and does nothing.
    var ending: Set<String> = []
}

/// Agents that still run on the Studio and that the engine does not drive:
/// - **Terminal sessions from before the update.** A build from before structured sessions
///   ran each session's TUI in the app's tmux server. Migration 18 reset the sessions, so
///   the store no longer knows them, and their TUIs may still run any conversation of their
///   agent in their folder. Such a conversation is not resumed (`lingeringHold`), and a
///   session that holds one already is held (`conflictRefusal`).
/// - **Agents that cannot be taken over.** A Codex broker whose thread was loaded writable
///   in a folder Codex no longer trusts: every attach is refused by the driver and lets go.
///
/// Both are listed to the user, who ends one with End (`HostEngine+LingeringEnd`). Nothing
/// here ends anything on its own.
extension HostEngine {
    /// A refusal's code (`AgentFailure.refused`) for a conversation a lingering terminal
    /// may hold, followed by the terminal's name.
    static let lingeringCodePrefix = "conversation in old terminal "
    /// The refusal while no listing has succeeded yet.
    static let lingeringCheckingCode = "checking old terminals"
    static let lingeringTextPrefix = "This conversation is still open in the terminal session "
    static let lingeringChecking = "Octopod is still checking for terminal sessions from before the update. Try again in a moment."

    /// The refusal of a launch on a conversation the terminal `name` may hold.
    static func lingeringRefusal(_ name: String) -> AgentFailure {
        .refused(lingeringCodePrefix + name)
    }

    /// What the user reads for it. `name` passed `TmuxController.validate`: letters,
    /// digits, `_` and `-`.
    static func lingeringText(_ name: String) -> String {
        lingeringTextPrefix + name + " from before the update. End it first."
    }

    /// The notice a held session gets.
    static func lingeringNotice(_ name: String) -> String {
        "The terminal session \(name) from before the update may run this conversation too. "
            + "Octopod holds this session until you end that terminal in the banner at the top of the window."
    }

    /// The terminal that holds `conversation` by its id, if one does.
    func lingeringHolder(of conversation: String) -> String? {
        let id = conversation.lowercased()
        return lingering.terminals.first { $0.conversationId == id }?.name
    }

    /// Throws when conversation `conversation` of `agent` in `folder` may not be resumed
    /// now: no listing has succeeded yet, or a listed TUI may run it (`lingeringTerminal`).
    func lingeringHold(agent: AgentKind, conversation: String, folder: String?) throws(AgentFailure) {
        guard lingering.checked else { throw .refused(Self.lingeringCheckingCode) }
        if let name = lingeringTerminal(agent: agent, conversation: conversation, folder: folder) {
            throw Self.lingeringRefusal(name)
        }
    }

    /// The listed TUI that may run conversation `conversation` of `agent` in `folder`
    /// (`LingeringTerminal.holds`); for a conversation this run started new, only one that
    /// names it.
    func lingeringTerminal(agent: AgentKind, conversation: String, folder: String?) -> String? {
        if lingering.fresh.contains(conversation.lowercased()) { return lingeringHolder(of: conversation) }
        return lingering.terminals.first { $0.holds(agent: agent, conversation: conversation, folder: folder) }?.name
    }

    /// The agent of a launch on a new conversation reported `conversation`.
    func noteFreshConversation(_ conversation: String) {
        lingering.fresh.insert(conversation.lowercased())
    }

    // MARK: Listing

    /// Lists the TUIs on the tmux server, except the windows of sessions in a terminal (I4's
    /// hand-offs) and the sign-in windows, then marks the sessions they may hold and tells
    /// clients when the list changed. A listing that fails keeps the last one and is tried
    /// again on the tick.
    func listLingeringTerminals() async {
        let panes: [TmuxPane]
        let handedOff: Set<String>
        lingering.listedAt = clock()
        do {
            handedOff = Set(try store.sessions().filter { $0.drive == .terminal }.map(\.name))
            panes = try await listedPanes()
        } catch {
            lingering.unlisted = true
            log("host: listing the terminal sessions failed: \(error)")
            await listingFailed()
            return
        }
        let signIns = Set([AgentKind.claude, .codex].map(LoginCoordinator.windowName))
        lingering.unlisted = false
        lingering.checked = true
        lingering.failures = 0
        setStuck(false)
        lingering.terminals = LingeringTerminals.find(in: panes, excluding: handedOff.union(signIns), probe: orphanProbe)
        await markConflicts()
        publishLingering()
    }

    /// tmux's panes. A listing that fails while no tmux can run this server (its program is
    /// missing, or its socket is not there) is a good, empty one: nothing runs there. Any
    /// other failure throws.
    private func listedPanes() async throws -> [TmuxPane] {
        do {
            return try await tmux.panes()
        } catch {
            guard tmux.serverIsAbsent() else { throw error }
            return []
        }
    }

    /// The reconcile tick: while something is listed, or the last listing failed, lists
    /// again, so a terminal that ended by itself leaves the list.
    func refreshLingering() async {
        guard !lingering.terminals.isEmpty || lingering.unlisted else { return }
        await listLingeringTerminals()
    }

    /// Whether the window `name` is a listed TUI: the hand-off tick leaves it alone.
    func isLingering(_ name: String) -> Bool {
        lingering.terminals.contains { $0.name == name }
    }

    // MARK: Sessions a TUI may hold

    /// Marks each stored session whose conversation (stored, or its live agent's) a listed
    /// TUI may run, with a notice for each newly marked one. A mark goes with its TUI. Neither
    /// agent is ever ended here. A store that cannot answer keeps the marks.
    func markConflicts() async {
        guard let sessions = try? store.sessions() else { return }
        var marks: [String: String] = [:]
        for session in sessions where session.drive != .terminal {
            let record = try? store.launchRecord(sessionId: session.id)
            guard let conversation = record?.conversationId ?? registry.conversation(of: session.id),
                  let name = lingeringTerminal(agent: session.agent, conversation: conversation, folder: record?.workingDirectory)
            else { continue }
            marks[session.id] = name
        }
        let added = marks.filter { lingering.conflicts[$0.key] != $0.value }
        lingering.conflicts = marks
        for (sessionId, name) in added.sorted(by: { $0.key < $1.key }) {
            log("host: the terminal session \(name) may run the conversation of session \(sessionId); the session is held")
            await note(Self.lingeringNotice(name), in: sessionId)
        }
    }

    /// The refusal for a session a listed TUI may hold, or nil. Before the first good
    /// listing, a session whose live agent runs a conversation this run did not start new
    /// (one re-attached at start) is refused too: no TUI was looked for yet.
    func conflictRefusal(_ sessionId: String) -> [ServerMessage]? {
        if let name = lingering.conflicts[sessionId] { return [.error(Self.lingeringText(name))] }
        guard !lingering.checked, let conversation = registry.conversation(of: sessionId),
              !lingering.fresh.contains(conversation.lowercased())
        else { return nil }
        return [.error(Self.lingeringChecking)]
    }

    // MARK: The list

    /// What clients are shown: the terminals, then the agents of sessions still stored.
    func lingeringList() -> [LingeringSession] {
        let agents = lingering.agents.compactMap(lingeringAgent)
        return LingeringSession.bounded(lingering.terminals.map(\.wire) + agents)
    }

    /// A listed agent as shown. A session the store says is gone is not; one the store
    /// cannot read is kept, with what is known.
    private func lingeringAgent(_ sessionId: String) -> LingeringSession? {
        let id = LingeringTerminals.agentPrefix + sessionId
        let session: SessionInfo?
        do {
            session = try self.session(sessionId)
        } catch {
            log("host: reading session \(sessionId) for the lingering list failed: \(error)")
            return LingeringSession(id: id, kind: .agent, agent: .codex, name: "session", conversationId: nil, cwd: nil)
        }
        guard let session else { return nil }
        let record = try? store.launchRecord(sessionId: sessionId)
        return LingeringSession(
            id: id, kind: .agent, agent: session.agent, name: session.title ?? session.name,
            conversationId: record?.conversationId, cwd: record?.workingDirectory)
    }

    /// Tells every client the list, when it is not what they were told last.
    func publishLingering() {
        let list = lingeringList()
        guard list != lingering.shown else { return }
        lingering.shown = list
        broadcast(.lingeringSessions(list))
    }
}
