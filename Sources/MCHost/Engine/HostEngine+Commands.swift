import Foundation
import MCProtocol

/// The palette's native commands (`runCommand`, spec §9) and the `@` picker's file search.
///
/// - **Presence first.** Whether a laptop must prove presence for a command is the driver's
///   table (`ClaudeParity.needsPresence`, `CodexParity.needsPresence`), asked in
///   `presenceStatement` before anything runs (`HostEngine+Presence`).
/// - **The asking client only.** The output goes back as the reply to the request; no other
///   client sees it.
/// - **The host's own commands.** An export, a fork and an added folder are the engine's
///   work; every other command is the driver's `perform`.
extension HostEngine {
    static let exportFailed = "The conversation could not be exported."
    static let notBetweenTurns = "Wait for the turn to end first."
    static let folderRefused = "That folder cannot be added."
    static let terminalOnlyCommand = "This needs the agent's own terminal: use Open in terminal."
    static let slowDown = "slow down"
    static let codexForkUnavailable = "Fork is not available for Codex yet."
    /// Folders of the home folder that hold the agents' and the user's own configuration
    /// and keys: neither they nor anything in them is given to a session.
    static let privateHomeFolders = [".claude", ".codex", ".ssh", "Library"]
    static let maxSearchesPerSecond = 20
    /// Clients whose searches are remembered before the quiet ones are forgotten.
    static let maxSearchClients = 64
    static let maxQueryBytes = 256
    static let maxFileMatches = 200
    /// Folders one session may be given (each is one `--add-dir`).
    static let maxExtraFolders = 16
    /// Folders a session may never be given: the disk's root and the shared top folders.
    static let broadFolders: Set<String> = ["/", "/Users", "/Volumes", "/private", "/private/var", "/var", "/tmp", "/opt"]
    /// The system's own folders: neither they nor anything in them.
    static let systemFolders = ["/System", "/Library", "/Applications", "/bin", "/sbin", "/usr", "/etc", "/private/etc", "/dev", "/cores"]

    func runCommand(
        _ command: SessionCommand, in sessionId: String, requestId: UUID? = nil, client: ClientOutbox?
    ) async -> [ServerMessage] {
        let found: SessionInfo?
        do {
            found = try session(sessionId)
        } catch {
            return [.error(HostErrorText.storeFailure)]
        }
        guard let session = found else { return [.error(HostErrorText.unknownSession)] }
        if let reason = Self.driveRefusal(for: session) { return [.error(reason)] }
        do throws(CommandFailure) {
            let output = try await perform(command, for: session)
            // A sign-in page handed out: the session's servers are followed until it is done.
            if case .mcpLogin(let server) = command, Self.isSignInPage(output) { watchMcpSignIn(server, in: session.id) }
            return [.commandOutput(sessionId: session.id, command: command.name, output: output, requestId: requestId)]
        } catch {
            switch error {
            case .agent(let failure):
                log("host: \(command.name.rawValue) of session \(session.id) failed (\(failure.logWord))")
                return [.error(Self.commandFailure(failure))]
            case .host(let message):
                return [.error(message)]
            }
        }
    }

    /// Why a command did not run: its agent's failure, or the host's own refusal in fixed words.
    enum CommandFailure: Error {
        case agent(AgentFailure), host(String)
    }

    /// Runs `body`, its agent failure as a command failure.
    private func agent<Value>(_ body: () async throws(AgentFailure) -> Value) async throws(CommandFailure) -> Value {
        do throws(AgentFailure) {
            return try await body()
        } catch {
            throw .agent(error)
        }
    }

    /// What the user is told about a command that failed: the palette hint, that only the
    /// terminal can do it, or the failure's own fixed words.
    static func commandFailure(_ failure: AgentFailure) -> String {
        if let hint = paletteHint(failure) { return hint }
        if case .unsupported = failure { return terminalOnlyCommand }
        return failure.message
    }

    /// The presence check already ran (`presenceStatement`): this only runs the command.
    private func perform(_ command: SessionCommand, for session: SessionInfo) async throws(CommandFailure) -> CommandOutput {
        // A fork of a conversation an old terminal may run too copies what is not settled.
        if case .fork = command, let name = lingering.conflicts[session.id] { throw .host(Self.lingeringText(name)) }
        switch command {
        case .export:
            return try await export(session)
        case .addDirectory(let path) where session.agent == .claude:
            return try await addDirectory(path, to: session)
        case .fork(let itemId) where session.agent == .codex:
            // Off until Z1 confirms that the first process can unload the forked thread: two
            // app-server processes must never hold one thread.
            guard compose.codexForkEnabled else { throw .host(Self.codexForkUnavailable) }
            return try await fork(session, at: itemId)
        default:
            return try await agent { () async throws(AgentFailure) in try await ensureRunning(session).perform(command) }
        }
    }

    /// Claude's page with its callback port, or Codex's page.
    static func isSignInPage(_ output: CommandOutput) -> Bool {
        switch output {
        case .signInPage, .openURL: true
        default: false
        }
    }

    /// True when a laptop must prove presence to run `command` on a session of `agent`: the
    /// driver's own table decides. An agent this version does not know needs it always.
    static func commandNeedsPresence(_ command: SessionCommand, agent: AgentKind) -> Bool {
        switch agent {
        case .claude: ClaudeParity.needsPresence(command)
        case .codex: CodexParity.needsPresence(command)
        case .unknown: true
        }
    }

    // MARK: Export

    private func export(_ session: SessionInfo) async throws(CommandFailure) -> CommandOutput {
        guard let timeline else { throw .host(Self.exportFailed) }
        // The folder the session works in: its worktree, when it has one.
        let checkout = checkoutRoot(of: session).path
        let now = clock()
        let text = SessionExport.markdown(
            title: session.title ?? session.task ?? session.name, agent: session.agent,
            items: await timeline.items(of: session), at: now)
        let name = SessionExport.fileName(sessionId: session.id, at: now)
        switch await Task.detached(operation: { SessionExport.write(text, name: name, checkout: checkout) }).value {
        case .success(let path):
            log("host: exported the conversation of session \(session.id)")
            return .text("Exported to " + path)
        case .failure(let failure):
            log("host: exporting session \(session.id) failed: \(failure)")
            throw .host(Self.exportFailed)
        }
    }

    // MARK: Folders

    /// Claude's `/add-dir`: the agent is started again on its conversation with the folder
    /// added (`--add-dir`). Only between turns, and only a real folder that is not the
    /// disk's root, a system folder or a parent of one.
    private func addDirectory(_ raw: String, to session: SessionInfo) async throws(CommandFailure) -> CommandOutput {
        guard let folder = addableFolder(raw) else { throw .host(Self.folderRefused) }
        guard session.status != .working, session.status != .waitingOnMe else { throw .host(Self.notBetweenTurns) }
        let given = compose.extraDirectories[session.id] ?? []
        guard !given.contains(folder) else { return .done }
        guard given.count < Self.maxExtraFolders else { throw .host(Self.folderRefused) }
        compose.extraDirectories[session.id] = given + [folder]
        // An agent whose stop is not proven runs on without the folder: it is not given.
        guard await stopAgent(of: session.id) else {
            compose.extraDirectories[session.id] = given
            throw .agent(.refused(Self.notStoppedCode))
        }
        _ = try await agent { () async throws(AgentFailure) in try await ensureRunning(session) }
        log("host: session \(session.id) was given another folder")
        return .done
    }

    /// The folder's real path when a session may be given it: absolute, an existing folder,
    /// and none of the broad or system folders, nothing inside a system folder, and not the
    /// home folder or a parent of it.
    func addableFolder(_ raw: String) -> String? {
        guard raw.hasPrefix("/"), raw.utf8.count <= LaunchRecord.maxArgumentBytes, !Self.hasControlCharacters(raw),
              let real = TranscriptTailer.realPath(raw)
        else { return nil }
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: real, isDirectory: &isFolder), isFolder.boolValue else { return nil }
        let home = projectHome.hasSuffix("/") ? String(projectHome.dropLast()) : projectHome
        let within = { (folder: String) in real == folder || real.hasPrefix(folder + "/") }
        // Octopod's own data, its uploads among them, and the home's private folders.
        let own = [paths.root.path, attachmentService.configuration.root.path] + Self.privateHomeFolders.map { home + "/" + $0 }
        guard !Self.broadFolders.contains(real), real != home, !home.hasPrefix(real + "/"),
              !Self.systemFolders.contains(where: within), !own.contains(where: within), !Self.isOtherUsersHome(real, home: home)
        else { return nil }
        return real
    }

    /// True when `path` is in another user's home folder (`/Users/<someone else>/…`).
    static func isOtherUsersHome(_ path: String, home: String) -> Bool {
        let parts = path.split(separator: "/")
        guard parts.count >= 2, parts[0] == "Users" else { return false }
        return path != home && !path.hasPrefix(home + "/")
    }

    // MARK: Fork

    /// Codex's `thread/fork`: the driver makes the new thread, and the engine starts a
    /// session of its own on it, which records the session it came from.
    private func fork(_ session: SessionInfo, at itemId: String?) async throws(CommandFailure) -> CommandOutput {
        let output = try await agent { () async throws(AgentFailure) in try await ensureRunning(session).perform(.fork(itemId: itemId)) }
        guard case .forked(let conversation) = output else { return output }
        guard Self.isConversationId(conversation), conversationIsFree(conversation, for: "") else {
            throw .agent(.refused(Self.conversationInUseCode))
        }
        let replies = await startFork(of: session, on: conversation.lowercased())
        if let refusal = replies.first { throw .host(Self.refusalText(refusal)) }
        return output
    }

    private func startFork(of parent: SessionInfo, on conversation: String) async -> [ServerMessage] {
        let launch = storedLaunch(parent.id)
        let id = newSessionId()
        let project = URL(fileURLWithPath: parent.projectPath).lastPathComponent
        let session = SessionInfo(
            id: id, name: SessionNaming.name(project: project, id: id), projectPath: parent.projectPath, status: .idle,
            lastActivity: clock(), task: parent.task, agent: parent.agent, permissionMode: parent.permissionMode,
            drive: .structured)
        compose.forkedFrom[id] = parent.id
        let replies = await launchResumed(session, conversation: conversation, choice: launch.choice)
        if !replies.isEmpty { compose.forkedFrom[id] = nil }
        return replies
    }

    static func refusalText(_ message: ServerMessage) -> String {
        if case .error(let text) = message { return text }
        return resumeFailed
    }

    // MARK: Files

    /// The agent's own file search, for the `@` picker. At most `maxSearchesPerSecond` per
    /// client; a longer query, or one with control characters, is refused before the agent
    /// hears of it.
    func searchFiles(_ query: String, in sessionId: String, requestId: UUID, client: UUID) async -> [ServerMessage] {
        guard admitSearch(by: client) else { return [.error(Self.slowDown)] }
        guard query.utf8.count <= Self.maxQueryBytes, !Self.hasControlCharacters(query) else {
            return [.error("invalid message")]
        }
        let found: SessionInfo?
        do {
            found = try session(sessionId)
        } catch {
            return [.error(HostErrorText.storeFailure)]
        }
        guard let session = found else { return [.error(HostErrorText.unknownSession)] }
        if let reason = Self.driveRefusal(for: session) { return [.error(reason)] }
        // A session without a live agent is searched by the host itself: no agent is started
        // just to answer the picker.
        guard let driver = registry.session(session.id) else {
            let folder = checkoutRoot(of: session).path
            let limit = Self.maxFileMatches
            let found = await Task.detached { FileSearch.matches(query, in: folder, limit: limit) }.value
            return [.fileMatches(sessionId: session.id, requestId: requestId, items: found)]
        }
        do throws(AgentFailure) {
            let matches = try await driver.searchFiles(query)
            return [.fileMatches(sessionId: session.id, requestId: requestId, items: Array(matches.prefix(Self.maxFileMatches)))]
        } catch {
            log("host: a file search of session \(session.id) failed (\(error.logWord))")
            return [.error(error.message)]
        }
    }

    /// Counts a search of `client` in the last second; false past the limit.
    private func admitSearch(by client: UUID) -> Bool {
        let now = clock()
        // Clients that went quiet are forgotten, so the table stays small.
        if compose.searches.count > Self.maxSearchClients {
            compose.searches = compose.searches.filter { $0.value.contains { now.timeIntervalSince($0) < 1 } }
        }
        let recent = (compose.searches[client] ?? []).filter { now.timeIntervalSince($0) < 1 }
        guard recent.count < Self.maxSearchesPerSecond else {
            compose.searches[client] = recent
            return false
        }
        compose.searches[client] = recent + [now]
        return true
    }
}
