import Darwin
import Foundation
import MCProtocol

/// Why a hand-off was refused or did not happen. `tmux` carries one of `TerminalHandoff`'s
/// own words for the step that failed, never text tmux wrote.
enum HandoffFailure: Error, Equatable {
    /// The session has a live agent: a terminal would be a second one on its conversation.
    case stillDriven
    /// tmux already has the session's window.
    case alreadyOpen
    /// The session has no conversation an agent could resume.
    case noConversation
    /// The session's agent has no executable on this Mac.
    case agentMissing
    case tmux(String)
}

/// The terminal side of a hand-off (spec §6.9): a session's conversation resumed in its
/// agent's own TUI, in a window of the app's tmux server named like the session.
///
/// It asks tmux itself, every time, whether the window exists: nothing here is cached.
/// The caller says whether the session has a live agent (`isDriven`, the registry's
/// answer), and no window is started while it has one. The host types nothing into the
/// window and reads nothing from it.
struct TerminalHandoff: Sendable {
    /// How often tmux and the processes are asked again while a window closes.
    static let closePolls = 40
    static let closePollInterval: Duration = .milliseconds(50)
    /// How often the processes are asked again after a kill. With the two waits before it,
    /// a close takes at most (2 × `closePolls` + `killPolls`) × `closePollInterval`: 4.5 s.
    static let killPolls = 10
    /// A hand-off window has one pane; more than this many are not followed.
    static let maxProcesses = 8

    static let listCode = "list"
    static let startCode = "start"
    static let stillOpenCode = "still open"
    static let stillRunningCode = "still running"

    private let tmux: TmuxController
    private let claude: @Sendable () async -> String?
    private let codex: @Sendable () async -> String?
    private let probe: OrphanReaper.Probe

    /// `claude` and `codex` are the agents' executables, nil when one is not installed.
    /// `probe` reads and kills the processes a window ran; without one, none is followed.
    init(
        tmux: TmuxController, claude: @escaping @Sendable () async -> String?,
        codex: @escaping @Sendable () async -> String?, probe: OrphanReaper.Probe = .none
    ) {
        self.tmux = tmux
        self.claude = claude
        self.codex = codex
        self.probe = probe
    }

    // MARK: The command

    /// What the window runs: `claude --resume <id>` in the session's mode, or
    /// `codex resume -- <threadId>`. The id must be a conversation id (a UUID) and the
    /// executable an absolute path without control characters, so neither is ever an option.
    func command(for session: SessionInfo, conversationId: String) async throws(HandoffFailure) -> [String] {
        guard HostEngine.isConversationId(conversationId) else { throw .noConversation }
        switch session.agent {
        case .claude:
            guard let path = await claude() else { throw .agentMissing }
            let command = ClaudeLaunch.terminalResume(
                executable: path, conversationId: conversationId, mode: session.permissionMode)
            guard !command.isEmpty else { throw .agentMissing }
            return command
        case .codex:
            guard let path = await codex(), Self.isSafeExecutable(path) else { throw .agentMissing }
            return CodexLaunch.terminalResume(executable: path, threadId: conversationId)
        case .unknown:
            throw .agentMissing
        }
    }

    /// An absolute path with no control character, as `ClaudeLaunch` asks of Claude's.
    static func isSafeExecutable(_ path: String) -> Bool {
        path.hasPrefix("/") && path.utf8.count <= Int(MAXPATHLEN)
            && !path.unicodeScalars.contains { $0.properties.generalCategory == .control }
    }

    // MARK: The window

    /// Whether tmux has the session's window. A tmux that cannot say counts as having it:
    /// a hand-off never takes "unknown" for "gone".
    func isOpen(_ session: SessionInfo) async -> Bool {
        (try? await hasWindow(session)) ?? true
    }

    /// tmux's own answer; `tmux(listCode)` when it gives none.
    func hasWindow(_ session: SessionInfo) async throws(HandoffFailure) -> Bool {
        try await hasWindow(named: session.name)
    }

    private func hasWindow(named name: String) async throws(HandoffFailure) -> Bool {
        do {
            return try await tmux.list().contains(name)
        } catch {
            throw .tmux(Self.listCode)
        }
    }

    /// Starts the window. Refused while the session has a live agent (`isDriven`) and while
    /// tmux has its window. A window that could not be started is not left behind.
    func open(
        _ session: SessionInfo, conversationId: String, cwd: URL, env: [String: String], isDriven: Bool
    ) async throws(HandoffFailure) {
        guard !isDriven else { throw .stillDriven }
        let command = try await command(for: session, conversationId: conversationId)
        guard try await !hasWindow(session) else { throw .alreadyOpen }
        do {
            try await tmux.start(name: session.name, cwd: cwd, env: env, command: command)
        } catch {
            _ = try? await tmux.kill(name: session.name)
            throw .tmux(Self.startCode)
        }
    }

    /// The processes the window's panes run now, as the kernel names them: what `close`
    /// later waits for. Empty when tmux or the kernel cannot say.
    func processes(of session: SessionInfo) async -> [ProcessIdentity] {
        await processes(ofWindow: session.name)
    }

    private func processes(ofWindow name: String) async -> [ProcessIdentity] {
        guard let pids = try? await tmux.panePIDs(name: name) else { return [] }
        return pids.prefix(Self.maxProcesses).compactMap { pid in
            probe.startTime(pid).map { ProcessIdentity(pid: pid, pgid: probe.pgid(pid) ?? 0, startedAt: $0) }
        }
    }

    /// Kills the window, then waits until tmux reports it gone and until the processes it
    /// ran are gone. `processes` is what the caller read when the window opened; with none,
    /// they are read from the window first. Both waits are bounded
    /// (`closePolls` × `closePollInterval`).
    ///
    /// A process that outlives its window is killed with its group, and only when it is
    /// still the same process (pid and start time) and leads that group. A window or a
    /// process that stays throws: the conversation is not free.
    func close(_ session: SessionInfo, processes known: [ProcessIdentity] = []) async throws(HandoffFailure) {
        try await close(window: session.name, processes: known)
    }

    private func close(window name: String, processes known: [ProcessIdentity]) async throws(HandoffFailure) {
        let processes = known.isEmpty ? await self.processes(ofWindow: name) : known
        // A window that is gone already makes this fail: tmux's list decides, not this.
        _ = try? await tmux.kill(name: name)
        guard try await settles({ () async throws(HandoffFailure) in try await !hasWindow(named: name) }) else {
            throw .tmux(Self.stillOpenCode)
        }
        try await settle(processes)
    }

    /// Closes the tmux session whose id is `id` (`$<n>`) as `close` closes a window: the
    /// kill names that session only, and tmux never gives its id to another one.
    /// `process` is the one the caller verified; nothing else is signalled.
    func close(sessionId id: String, process: ProcessIdentity) async throws(HandoffFailure) {
        _ = try? await tmux.kill(sessionId: id)
        let listed = { () async throws(HandoffFailure) -> Bool in
            do {
                return try await tmux.sessionIds().contains(id)
            } catch {
                throw .tmux(Self.listCode)
            }
        }
        guard try await settles({ () async throws(HandoffFailure) in try await !listed() }) else {
            throw .tmux(Self.stillOpenCode)
        }
        try await settle([process])
    }

    /// Waits until `processes` are gone; one that outlives its window is killed with its
    /// group when it still is that process and leads the group.
    private func settle(_ processes: [ProcessIdentity]) async throws(HandoffFailure) {
        if await settles({ () async in processes.allSatisfy(isGone) }) { return }
        for process in processes where !isGone(process) {
            kill(process)
        }
        // A killed process takes a moment to leave the table.
        guard await settles(polls: Self.killPolls, { () async in processes.allSatisfy(isGone) }) else {
            throw .tmux(Self.stillRunningCode)
        }
    }

    // MARK: The sign-in window

    /// The window an agent's own sign-in runs in (spec §9.3), on the same tmux server as
    /// the hand-off windows: that is the server a client's terminal can attach to, on the
    /// Studio and, through `mc-relay`, from a laptop.
    static func signInWindow(_ agent: AgentKind) -> String {
        LoginCoordinator.windowName(agent)
    }

    /// Claude's subscription sign-in. Never `--console`, which bills the API.
    static func signInCommand(claude executable: String) -> [String] {
        [executable, "auth", "login"]
    }

    /// Starts the agent's sign-in window and returns its name; a window that is already
    /// there is kept as it is, so a sign-in under way is never restarted by a second press.
    /// Calls are not serialised here: the engine runs one at a time per agent.
    /// Only Claude signs in in a terminal: any other agent is `agentMissing`, and so is a
    /// Claude without a safe executable. The host types nothing into the window and reads
    /// nothing from it.
    func openSignIn(_ agent: AgentKind, cwd: URL, env: [String: String]) async throws(HandoffFailure) -> String {
        guard agent == .claude, let path = await claude(), Self.isSafeExecutable(path) else { throw .agentMissing }
        let name = Self.signInWindow(agent)
        guard try await !hasWindow(named: name) else { return name }
        do {
            try await tmux.start(name: name, cwd: cwd, env: env, command: Self.signInCommand(claude: path))
        } catch {
            // Another caller may have started it meanwhile: a window that is there is the
            // sign-in, and it is never killed here.
            guard try await hasWindow(named: name) else { throw .tmux(Self.startCode) }
        }
        return name
    }

    /// Whether the agent's sign-in window is there; nil when tmux cannot say.
    func signInIsOpen(_ agent: AgentKind) async -> Bool? {
        try? await hasWindow(named: Self.signInWindow(agent))
    }

    /// Closes the agent's sign-in window as `close` closes a session's.
    func closeSignIn(_ agent: AgentKind) async throws(HandoffFailure) {
        try await close(window: Self.signInWindow(agent), processes: [])
    }

    /// Whether any of `processes` still runs, by pid and start time.
    func isRunning(_ processes: [ProcessIdentity]) -> Bool {
        !processes.allSatisfy(isGone)
    }

    /// Asks `check` until it holds, at most `polls` times.
    private func settles<Failure: Error>(
        polls: Int = TerminalHandoff.closePolls, _ check: () async throws(Failure) -> Bool
    ) async throws(Failure) -> Bool {
        for attempt in 1...polls {
            if try await check() { return true }
            if attempt < polls { try? await tmux.sleep(Self.closePollInterval) }
        }
        return false
    }

    /// No process with this pid started when this one did: the kernel has no such pid, or
    /// another program got it since (another start time). A recorded start time that
    /// cannot be compared proves nothing, so such a process never counts as gone.
    private func isGone(_ process: ProcessIdentity) -> Bool {
        guard let recorded = OrphanReaper.microseconds(process.startedAt) else { return false }
        guard let started = probe.startTime(process.pid).flatMap(OrphanReaper.microseconds) else { return true }
        return started != recorded
    }

    /// Kills the group the process leads now. Never pid or group 0 or 1, never the host's
    /// own group, and never a group the process only belongs to.
    private func kill(_ process: ProcessIdentity) {
        guard process.pid > 1, let group = probe.pgid(process.pid), group == process.pid, group != getpgrp() else { return }
        probe.killGroup(group, SIGKILL)
    }
}
