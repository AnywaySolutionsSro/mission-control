import Foundation
import MCProtocol

/// The native commands of a Claude session (spec §9.1).
///
/// - A command runs only because the host asked for it by its `SessionCommand`. Nothing the
///   CLI lists (a catalog row, a description, an answer) starts one.
/// - Every argument is checked before it reaches the wire, and every answer is read by
///   `ClaudeReplies`: bounded and sanitized. An answer that cannot be read is
///   `refused("unreadable answer")`, never an empty result.
/// - Each is one control request with the session's deadline, or one bounded write.
/// - Whether the user must be present for a command is the engine's decision
///   (`ClaudeParity.needsPresence`); it is made before `perform` is called.
extension ClaudeSession {
    static let maxInstructionBytes = 8_000
    static let compactCommand = "compact"
    static let clearCommand = "clear"
    /// What a rewind reports when the CLI's answer does not say it was done.
    static let rewindUnconfirmed = "The rewind was sent, but the agent did not confirm it."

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
        case .mcpReconnect(let server): return try await done(.mcpReconnect(try serverName(server)))
        case .mcpToggle(let server, let enabled): return try await done(.mcpToggle(try serverName(server), enabled))
        case .mcpLogin(let server): return try await signIn(try serverName(server))
        case .context: return try readable(ClaudeReplies.context(try await contextUsage()))
        case .memoryFiles: return try readable(ClaudeReplies.memoryFiles(try await contextUsage()))
        case .usage: return try readable(ClaudeReplies.usage(try await control(.getUsage)))
        case .status: return try readable(ClaudeReplies.status(try await control(.getSettings)))
        case .permissionRules: return try readable(ClaudeReplies.rules(try await control(.listPermissionRules)))
        case .hooks: return try readable(ClaudeReplies.hooks(try await control(.getHooksListing)))
        case .stopTask(let id): return try await done(.stopTask(try Self.taskId(id)))
        case .taskOutput(let id): return try readable(ClaudeReplies.taskOutput(try await control(.getTaskOutput(try Self.taskId(id)))))
        case .reloadPlugins:
            relisted(try await control(.reloadPlugins))
            return .done
        case .reloadSkills: return try await done(.reloadSkills)
        case .review, .rewindConversation, .fork, .addDirectory, .export, .goal, .memoryMode, .queueList,
             .queueDelete, .cleanBackground, .unknown:
            throw .unsupported(command.name.rawValue)
        }
    }

    private func done(_ request: ClaudeOutbound) async throws(AgentFailure) -> CommandOutput {
        _ = try await control(request)
        return .done
    }

    /// What a reader made of an answer. An answer it could not read is counted for the log
    /// and refused: the user is told the command failed, not that there is nothing.
    func readable<Value>(_ read: Value?) throws(AgentFailure) -> Value {
        guard let read else { throw unreadable() }
        return read
    }

    func unreadable() -> AgentFailure {
        count("unreadable-answer")
        return .refused("unreadable answer")
    }

    // MARK: Typed commands

    /// The command a message's text would run: its first word, when that starts with `/`,
    /// without the slash.
    static func slashName(_ text: String) -> Substring? {
        guard let word = text.split(maxSplits: 1, whereSeparator: \.isWhitespace).first, word.hasPrefix("/") else { return nil }
        return word.dropFirst()
    }

    /// True when `text`, sent as a message, is the CLI's clear command: `/clear`, or one of
    /// the aliases the CLI listed for its `clear` built-in.
    func isClear(_ text: String) -> Bool {
        Self.slashName(text).map { builtinName($0) == Self.clearCommand } ?? false
    }

    /// The palette-only command (`ClaudeParity.notAsText`) a message's text would run, by the
    /// built-in's own name; nil when it may go as text. The typed name and the CLI's aliases
    /// are compared lower-cased: whether the CLI resolves `/Compact` as `/compact` is not
    /// known yet (live check 1.14), and a refusal too many is the safe side (Z3 M-7).
    func paletteOnlyCommand(_ text: String) -> String? {
        guard let typed = Self.slashName(text)?.lowercased() else { return nil }
        let aliased = listing?.commands.first { $0.builtin && $0.aliases.contains { $0.lowercased() == typed } }?.name
        let name = (aliased ?? typed).lowercased()
        return ClaudeParity.notAsText.contains(name) ? name : nil
    }

    /// The built-in a typed name runs: the listed built-in it is an alias of, or itself.
    func builtinName(_ typed: Substring) -> String {
        let name = String(typed)
        return listing?.commands.first { $0.builtin && $0.aliases.contains(name) }?.name ?? name
    }

    /// Sends one of the CLI's own slash commands as the user's text, with an argument the
    /// user gave. Only between turns: mid-turn the CLI would take the line into the running
    /// turn. The line is not a message of the conversation, so its id is not kept and its
    /// echo is not shown as one. The argument may have several lines; hidden characters are
    /// removed from it.
    private func typed(_ name: String, argument: String?) async throws(AgentFailure) -> CommandOutput {
        guard !mapper.turnIsRunning, !awaitingTurn else { throw .refused("turn running") }
        var text = "/" + name
        let given = (argument ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !given.isEmpty {
            guard given.utf8.count <= Self.maxInstructionBytes else { throw .refused("argument") }
            let cleaned = TextSanitizer.multiline(given, maxBytes: Self.maxInstructionBytes)
            guard !cleaned.isEmpty else { throw .refused("argument") }
            text += " " + cleaned
        }
        let hadClear = wroteClear
        awaitingTurn = true
        // Set before the write, because the process may answer before the write returns;
        // taken back when the line was not written.
        if name == Self.clearCommand { wroteClear = true }
        do {
            try await write(.user(uuid: UUID(), text: text, images: []))
        } catch {
            awaitingTurn = false
            wroteClear = hadClear
            throw error
        }
        return .done
    }

    // MARK: Rewind

    /// `rewind_files`. A dry run says what would change. The rewind itself is sent only for
    /// the message whose dry run this session last recorded, and only between turns.
    ///
    /// A dry run is recorded only when its answer lists the files, no turn runs or is
    /// awaited, and no turn began or ended while it was in flight. Any `system/init` or
    /// `result` afterwards voids it: a turn may have changed what it described.
    private func rewind(_ itemId: String, dryRun: Bool) async throws(AgentFailure) -> CommandOutput {
        guard itemId.utf8.count == ClaudeWireRead.uuidBytes, let message = UUID(uuidString: itemId)?.uuidString.lowercased()
        else { throw .refused("not a message") }
        if !dryRun {
            guard previewedRewind == message else { throw .refused("preview first") }
            guard !mapper.turnIsRunning, !awaitingTurn else { throw .refused("turn running") }
        }
        previewedRewind = nil
        let marks = turnMarks
        let reply = try await control(.rewindFiles(userMessageId: message, dryRun: dryRun))
        switch (ClaudeReplies.rewind(reply), dryRun) {
        case (.refused, _):
            throw .refused("cannot rewind")
        case (.possible, false):
            return .done
        case (.unsaid, false):
            // It was sent, and may have happened: not a success, and not a failure to retry.
            count("rewind-unconfirmed")
            return .text(Self.rewindUnconfirmed)
        case (.possible(let files?, let added, let removed), true):
            if marks == turnMarks, !mapper.turnIsRunning, !awaitingTurn { previewedRewind = message }
            return .rewindPreview(files: files, added: added, removed: removed)
        case (.possible(nil, _, _), true), (.unsaid, true):
            throw unreadable()
        }
    }

    // MARK: MCP, context and the command list

    /// `mcp_status`. The list also goes out as an `mcp` event, and into the next catalog. An
    /// answer without a list changes neither.
    private func listServers() async throws(AgentFailure) -> [McpServerInfo] {
        let listed = try readable(ClaudeReplies.servers(try await control(.mcpStatus)))
        servers = listed
        emit([.mcp(listed)])
        return listed
    }

    /// `mcp_authenticate`: the page the user opens to sign the server in, or, when it needs
    /// no sign-in, the servers as they are now. The CLI listens for the page's callback on a
    /// localhost port of the Studio and connects the server itself once it arrives.
    private func signIn(_ server: String) async throws(AgentFailure) -> CommandOutput {
        switch try readable(ClaudeReplies.signIn(try await control(.mcpAuthenticate(server)))) {
        case .page(let url, let port): return .signInPage(url: url, callbackPort: port)
        case .signedIn: return .mcp(try await listServers())
        }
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

    // MARK: Arguments

    /// Text of the user's that goes to the CLI as it is: not empty, at most `maxLength`
    /// characters, with no hidden character. Its size is checked before it is scanned.
    static func isSendable(_ text: String, maxLength: Int) -> Bool {
        text.utf8.count <= 4 * maxLength && ClaudeEventMapper.isClean(text, maxLength: maxLength)
    }

    /// A server's name that can be sent exactly as it was shown, and that the CLI listed:
    /// in its last `mcp_status` answer or its last `system/init`.
    private func serverName(_ name: String) throws(AgentFailure) -> String {
        guard Self.isSendable(name, maxLength: ClaudeEventMapper.maxNameLength) else { throw .refused("server name") }
        guard servers.contains(where: { $0.name == name }) || mapper.serverNames.contains(name) else {
            throw .refused("unknown server")
        }
        return name
    }

    private static func taskId(_ id: String) throws(AgentFailure) -> String {
        guard let checked = ClaudeWireRead.identifier(.string(id)) else { throw .refused("task id") }
        return checked
    }
}
