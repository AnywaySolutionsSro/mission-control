import Foundation
import MCProtocol

/// What the host asks of a running session: messages, interrupts, settings, and the control
/// requests under them. Every value is checked before it reaches the wire, and every request
/// has a deadline.
extension ClaudeSession {
    static let maxInputBytes = 1 << 20
    /// `timedOut`'s text for a line that was not written in time.
    static let writeStep = "write"
    static let maxThinkingTokens = 1_000_000
    static let maxCatalogEntries = 512
    static let maxAliases = 8
    static let maxEfforts = 16
    static let maxCommandNameLength = 128
    static let maxSummaryLength = 200
    static let maxHintLength = 120

    // MARK: Messages

    /// Writes a `user` line with the message's own id. While a turn runs (or one is about to,
    /// for a message sent just before) the CLI takes it into that turn: `injected`.
    public func send(_ input: AgentInput) async throws(AgentFailure) -> SendReceipt {
        try requireRunning()
        guard !input.queueForNextTurn else { throw .unsupported("queue for the next turn") }
        guard !input.text.isEmpty, input.text.utf8.count <= Self.maxInputBytes else { throw .refused("message size") }
        let wasAwaiting = awaitingTurn
        let working = mapper.turnIsRunning || wasAwaiting
        let isNew = sent.insert(input.clientId)
        awaitingTurn = !mapper.turnIsRunning
        do {
            try await write(.user(uuid: input.clientId, text: input.text, images: []))
        } catch {
            awaitingTurn = wasAwaiting
            // Not sent: nothing the process says about that id is this message's. A write
            // that only timed out may still land, so its id stays: `timedOut("write")` means
            // "may not have been sent", never "send it again". Under a broker the same goes
            // for `notRunning`: the line may be journaled, and is repeated with its id.
            if isNew, !mayHaveLanded(error) { sent.remove(input.clientId) }
            throw error
        }
        return working ? .injected : .startedTurn
    }

    /// Takes back a message the CLI still holds. Only when the CLI says it cancelled it is
    /// the message reported `dropped`.
    public func cancelInput(_ clientId: UUID) async throws(AgentFailure) {
        try requireRunning()
        guard sent.contains(clientId) else { throw .refused("unknown message") }
        let reply = try await control(.cancelAsyncMessage(clientId))
        guard reply["cancelled"] == .bool(true) else { throw .refused("not cancelled") }
        mapper.dequeued(clientId)
        emit([.inputState(clientId: clientId, .dropped)])
    }

    public func interrupt() async throws(AgentFailure) {
        try requireRunning()
        _ = try await control(.interrupt)
    }

    // MARK: Settings

    /// Model, effort, mode and thinking budget are control requests. Bypass can only be
    /// entered by a session that was launched in it: any other needs a restart (spec §13).
    public func apply(_ change: SessionSettingsChange) async throws(AgentFailure) {
        try requireRunning()
        switch change {
        case .model(let model):
            guard LaunchRecord.isSafeOption(model) else { throw .refused("unsafe model") }
            _ = try await control(.setModel(model))
        case .effort(let effort):
            guard LaunchRecord.isSafeOption(effort) else { throw .refused("unsafe effort") }
            _ = try await control(.applyFlagSettings(effort: effort))
        case .mode(let mode):
            guard mode != .bypass || spec.mode == .bypass else { throw .unsupported("restart required") }
            _ = try await control(.setPermissionMode(ClaudeLaunch.modeValue(mode)))
        case .thinkingTokens(let tokens):
            guard (0...Self.maxThinkingTokens).contains(tokens ?? 0) else { throw .refused("thinking tokens") }
            _ = try await control(.setMaxThinkingTokens(tokens))
        }
    }

    // MARK: Commands, search and history

    /// Not offered by this driver yet: each throws `unsupported`.
    public func perform(_ command: SessionCommand) async throws(AgentFailure) -> CommandOutput {
        throw .unsupported("commands")
    }

    public func searchFiles(_ query: String) async throws(AgentFailure) -> [FileMatch] {
        throw .unsupported("file search")
    }

    public func history() async throws(AgentFailure) -> [TimelineItem] {
        throw .unsupported("history")
    }

    // MARK: Control requests

    /// Sends one control request and waits for its answer, at most `timeout` (the session's
    /// `requestTimeout` when nil) on the injected clock. Throws `timedOut(<subtype>)`,
    /// `refused(<the CLI's error code>)`, or what the session ended with.
    func control(_ message: ClaudeOutbound, timeout: Duration? = nil, id given: String? = nil) async throws(AgentFailure)
        -> JSONValue {
        let id = given ?? correlator.next()
        let deadline = clock().addingTimeInterval(Self.seconds(timeout ?? requestTimeout))
        guard correlator.open(id, name: message.name, deadline: deadline) else { throw .refused("too many requests") }
        do {
            try await write(message, requestId: id)
        } catch {
            correlator.discard(id)
            throw error
        }
        watch()
        let reply = await withCheckedContinuation { correlator.await(id, $0) }
        return try reply.get()
    }

    /// Under a broker (`ClaudeSession+Durable.swift`) the line goes out with a write id and
    /// the transport's own deadline; the rest of this is for a process of this host's own.
    ///
    /// Writes one line, waiting at most `writeTimeout` of real time: a process that stopped
    /// reading its input blocks the transport's write, and must not block the caller. A
    /// line the transport cannot carry is `refused`, one that was not written in time is
    /// `timedOut("write")` (it may still be written later), and any other failure means the
    /// process is not there. The first write that times out ends the session
    /// (`unresponsive`); after it no write is tried.
    func write(_ message: ClaudeOutbound, requestId: String = "") async throws(AgentFailure) {
        guard !inputStuck else { throw .timedOut(Self.writeStep) }
        let line = message.line(requestId: requestId)
        if let durable {
            return try await write(line, id: writeId(message.writeKey(requestId: requestId)), named: message.name, to: durable)
        }
        let outcome = await BoundedWork.run(within: writeTimeout) { [transport] () -> TransportFailure? in
            do throws(TransportFailure) {
                try await transport.write(line)
                return nil
            } catch {
                return error
            }
        }
        switch outcome {
        case .finished(nil): return
        case .finished(.lineTooLong?):
            note("write failed: \(message.name)")
            throw .refused("line too long")
        case .finished:
            note("write failed: \(message.name)")
            throw .notRunning
        case .late:
            note("write timed out: \(message.name)")
            unresponsive()
            throw .timedOut(Self.writeStep)
        }
    }

    /// Runs the deadline check every `tick` while a request is open.
    private func watch() {
        guard watchdog == nil else { return }
        watchdog = Task { [tick] in
            while await self.expire() {
                try? await Task.sleep(for: tick)
            }
        }
    }

    /// Fails the requests past their deadline. False once none is open: the watchdog ends.
    private func expire() -> Bool {
        let late = correlator.expire(at: clock())
        if late > 0 { note("requests timed out: \(late)") }
        guard correlator.isEmpty else { return true }
        watchdog = nil
        return false
    }

    // MARK: Catalog

    /// What the `initialize` reply offers, cleaned and bounded. Every command is sent as
    /// typed. A name that would have to be cleaned is left out: it is what gets sent.
    static func catalog(sessionId: String, reply: ClaudeInitializeReply, launched: PermissionMode) -> SessionCatalog {
        var commandNames: Set<String> = []
        let commands = reply.commands.prefix(maxCatalogEntries).compactMap { entry -> AgentCommandInfo? in
            guard isName(entry.name), commandNames.insert(entry.name).inserted else { return nil }
            let hint = plain(entry.argumentHint, maxLength: maxHintLength)
            return AgentCommandInfo(
                name: entry.name, summary: plain(entry.description, maxLength: maxSummaryLength),
                argumentHint: hint.isEmpty ? nil : hint, aliases: entry.aliases.prefix(maxAliases).filter(isName),
                source: entry.builtin ? .builtin : .custom, route: .passthrough, changesUserConfig: false)
        }
        var agentNames: Set<String> = []
        let agents = reply.agents.prefix(maxCatalogEntries).map(\.name).filter { isName($0) && agentNames.insert($0).inserted }
        var modelIds: Set<String> = []
        let models = reply.models.prefix(maxCatalogEntries).compactMap { entry -> AgentModelOption? in
            guard LaunchRecord.isSafeOption(entry.value), modelIds.insert(entry.value).inserted else { return nil }
            let label = plain(entry.displayName ?? "", maxLength: maxCommandNameLength)
            return AgentModelOption(
                id: entry.value, label: label.isEmpty ? entry.value : label,
                efforts: entry.effortLevels.prefix(maxEfforts).filter(LaunchRecord.isSafeOption), defaultEffort: nil)
        }
        return SessionCatalog(
            sessionId: sessionId, commands: commands, agents: agents, models: models,
            modes: PermissionMode.allCases.filter { $0 != .bypass || launched == .bypass }, mcp: [])
    }

    private static func isName(_ name: String) -> Bool {
        ClaudeEventMapper.isClean(name, maxLength: maxCommandNameLength)
    }

    private static func plain(_ text: String, maxLength: Int) -> String {
        TextSanitizer.plain(String(text.prefix(4 * maxLength)), maxLength: maxLength)
    }
}
