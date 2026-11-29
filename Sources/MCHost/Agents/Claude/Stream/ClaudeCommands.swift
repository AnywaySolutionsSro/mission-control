import Foundation
import MCProtocol

/// The native commands of a Claude session (spec §9.1), the `@` picker's file search, and
/// the conversation's history.
///
/// - A command runs only because the host asked for it by its `SessionCommand`. Nothing the
///   CLI lists (a catalog row, a description, an answer) starts one.
/// - Every argument is checked before it reaches the wire, and every answer is read by
///   `ClaudeReplies`: bounded and sanitized.
/// - Each is one control request with the session's deadline, or one bounded write.
/// - Whether the user must be present for a command is the engine's decision
///   (`ClaudeParity.needsPresence`); it is made before `perform` is called.
extension ClaudeSession {
    static let maxQueryBytes = 256
    static let maxInstructionLength = 2_000
    static let compactCommand = "compact"
    static let clearCommand = "clear"
    /// The CLI's names for the command that begins a new conversation.
    static let clearNames: Set<Substring> = ["/clear", "/reset", "/new"]

    /// True when `text`, sent as a message, is the CLI's clear command: its first word is one
    /// of the command's names.
    static func isClear(_ text: String) -> Bool {
        text.split(whereSeparator: \.isWhitespace).first.map(clearNames.contains) ?? false
    }

    // MARK: Commands

    /// Runs one native command. A command this driver has no request for throws
    /// `unsupported(<its name>)`: the engine does some of those itself (a fork, a folder
    /// added and an export are a relaunch or the host's own work), the others need a terminal.
    public func perform(_ command: SessionCommand) async throws(AgentFailure) -> CommandOutput {
        try requireRunning()
        switch command {
        case .compact(let instructions): return try await typed(Self.compactCommand, argument: instructions)
        case .newConversation: return try await typed(Self.clearCommand, argument: nil)
        case .rewindFiles(let itemId, let dryRun): return try await rewind(itemId, dryRun: dryRun)
        case .mcpList: return .mcp(try await listServers())
        case .mcpReconnect(let server): return try await done(.mcpReconnect(try Self.serverName(server)))
        case .mcpToggle(let server, let enabled): return try await done(.mcpToggle(try Self.serverName(server), enabled))
        case .context: return ClaudeReplies.context(try await contextUsage())
        case .memoryFiles: return ClaudeReplies.memoryFiles(try await contextUsage())
        case .usage: return ClaudeReplies.usage(try await control(.getUsage))
        case .status: return ClaudeReplies.status(try await control(.getSettings))
        case .permissionRules: return ClaudeReplies.rules(try await control(.listPermissionRules))
        case .hooks: return ClaudeReplies.hooks(try await control(.getHooksListing))
        case .stopTask(let id): return try await done(.stopTask(try Self.taskId(id)))
        case .taskOutput(let id): return ClaudeReplies.taskOutput(try await control(.getTaskOutput(try Self.taskId(id))))
        case .reloadPlugins:
            relisted(try await control(.reloadPlugins))
            return .done
        case .reloadSkills: return try await done(.reloadSkills)
        case .review, .rewindConversation, .fork, .mcpLogin, .addDirectory, .export, .goal, .memoryMode, .queueList,
             .queueDelete, .cleanBackground, .unknown:
            throw .unsupported(command.name.rawValue)
        }
    }

    private func done(_ request: ClaudeOutbound) async throws(AgentFailure) -> CommandOutput {
        _ = try await control(request)
        return .done
    }

    /// Sends one of the CLI's own slash commands as the user's text, with an argument the
    /// user gave. Only between turns: mid-turn the CLI would take the line into the running
    /// turn. The line is not a message of the conversation, so its id is not kept and its
    /// echo is not shown as one.
    private func typed(_ name: String, argument: String?) async throws(AgentFailure) -> CommandOutput {
        guard !mapper.turnIsRunning, !awaitingTurn else { throw .refused("turn running") }
        var text = "/" + name
        let given = (argument ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !given.isEmpty {
            guard Self.isSendable(given, maxLength: Self.maxInstructionLength) else { throw .refused("argument") }
            text += " " + given
        }
        awaitingTurn = true
        if Self.isClear(text) { wroteClear = true }
        do {
            try await write(.user(uuid: UUID(), text: text, images: []))
        } catch {
            awaitingTurn = false
            throw error
        }
        return .done
    }

    /// `rewind_files`. A dry run says what would change. The rewind itself is sent only for
    /// the message whose dry run this session saw succeed last, with no turn begun since, and
    /// only between turns.
    private func rewind(_ itemId: String, dryRun: Bool) async throws(AgentFailure) -> CommandOutput {
        guard itemId.utf8.count == ClaudeWireRead.uuidBytes, let message = UUID(uuidString: itemId)?.uuidString.lowercased()
        else { throw .refused("not a message") }
        if !dryRun {
            guard previewedRewind == message else { throw .refused("preview first") }
            guard !mapper.turnIsRunning, !awaitingTurn else { throw .refused("turn running") }
        }
        previewedRewind = nil
        let reply = try await control(.rewindFiles(userMessageId: message, dryRun: dryRun))
        guard let change = ClaudeReplies.rewind(reply) else { throw .refused("cannot rewind") }
        guard dryRun else { return .done }
        previewedRewind = message
        return .rewindPreview(files: change.files, added: change.added, removed: change.removed)
    }

    /// `mcp_status`. The list also goes out as an `mcp` event, and into the next catalog.
    private func listServers() async throws(AgentFailure) -> [McpServerInfo] {
        let listed = ClaudeReplies.servers(try await control(.mcpStatus))
        servers = listed
        emit([.mcp(listed)])
        return listed
    }

    /// `get_context_usage`. The share it reports goes out as `metrics`.
    private func contextUsage() async throws(AgentFailure) -> JSONValue {
        let reply = try await control(.getContextUsage)
        if let percent = ClaudeReplies.contextPercent(reply) { emit(mapper.contextMeasured(percent)) }
        return reply
    }

    /// The CLI listed its commands again (`commands_changed`, the answer to
    /// `reload_plugins`): the catalog is built again from the lists the body carries, and
    /// sent when it differs. Before the handshake there is no catalog to change.
    func relisted(_ body: JSONValue) {
        guard var fresh = listing, let listed = ClaudeInitializeReply(body) else { return count("relisted-unread") }
        if case .array = body["commands"] { fresh.commands = listed.commands }
        if case .array = body["agents"] { fresh.agents = listed.agents }
        guard fresh != listing else { return }
        listing = fresh
        emit([.catalog(ClaudeCatalog.make(sessionId: spec.sessionId, listing: fresh, mcp: servers, launched: spec.mode))])
    }

    /// Text of the user's that goes to the CLI as it is: not empty, at most `maxLength`
    /// characters, with no hidden character. Its size is checked before it is scanned.
    static func isSendable(_ text: String, maxLength: Int) -> Bool {
        text.utf8.count <= 4 * maxLength && ClaudeEventMapper.isClean(text, maxLength: maxLength)
    }

    /// A server's name that can be sent exactly as it was shown.
    private static func serverName(_ name: String) throws(AgentFailure) -> String {
        guard isSendable(name, maxLength: ClaudeEventMapper.maxNameLength) else { throw .refused("server name") }
        return name
    }

    private static func taskId(_ id: String) throws(AgentFailure) -> String {
        guard let checked = ClaudeWireRead.identifier(.string(id)) else { throw .refused("task id") }
        return checked
    }

    // MARK: File search

    /// The CLI's own `@` completion for `query`: paths under the session's folder.
    public func searchFiles(_ query: String) async throws(AgentFailure) -> [FileMatch] {
        try requireRunning()
        guard query.isEmpty || Self.isSendable(query, maxLength: Self.maxQueryBytes), query.utf8.count <= Self.maxQueryBytes
        else { throw .refused("query") }
        let reply = try await control(.fileSuggestions(query))
        let folder = spec.workingDirectory.path
        let folders = Set([folder, TranscriptTailer.realPath(folder), mapper.lastCwd].compactMap { $0 })
        return ClaudeReplies.fileMatches(reply, folders: folders)
    }

    // MARK: History

    /// The conversation as the CLI's transcript has it (`ClaudeHistory`), read once and off
    /// the session's own executor. The conversation is the one the process last named; before
    /// that, the one that was launched, and for a fork its source up to the fork's point.
    /// Works for a session that has ended. Throws `unsupported` when the session's
    /// environment names no place the transcripts could be.
    public func history() async throws(AgentFailure) -> [TimelineItem] {
        guard let projects = ClaudeHistory.projects(environment: spec.environment) else { throw .unsupported("history") }
        let launched: (id: String, cut: String?) = switch spec.conversation {
        case .new(let id), .resume(let id): (id, nil)
        case .fork(let id, let at): (id, at)
        }
        let source = mapper.conversation.map { (id: $0, cut: String?.none) } ?? launched
        let cwd = spec.workingDirectory.path
        let items = await Task.detached { ClaudeHistory.read(conversationId: source.id, cwd: cwd, projects: projects) }.value
        return ClaudeHistory.cut(items, after: source.cut)
    }
}
