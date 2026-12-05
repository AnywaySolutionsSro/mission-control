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

    // MARK: Messages

    /// Writes a `user` line with the message's own id. While a turn runs (or one is about to,
    /// for a message sent just before) the CLI takes it into that turn: `injected`. The
    /// images the message names are read from the session's folder and attached
    /// (`ClaudeAttachments`); one that may not be attached refuses the whole message.
    ///
    /// A message whose first word is a slash command that needs presence, a terminal, or is
    /// not offered (`ClaudeParity.notAsText`), or an alias the CLI lists for one, is refused: typed as text it would go round
    /// the checks its palette row has. Names are compared without regard to case
    /// (`paletteOnlyCommand`), so `/Compact` is refused as `/compact` is.
    public func send(_ input: AgentInput) async throws(AgentFailure) -> SendReceipt {
        try requireRunning()
        guard !input.queueForNextTurn else { throw .unsupported("queue for the next turn") }
        guard !input.text.isEmpty, input.text.utf8.count <= Self.maxInputBytes else { throw .refused("message size") }
        // The name refused is the built-in's own, also when an alias of it was typed.
        if let name = paletteOnlyCommand(input.text) { throw .refused("Use the command palette for /\(name)") }
        // Messages go out in the order they were sent: each waits for the one before it,
        // whose images may still be being read. Every step of a send is bounded in real time.
        let earlier = sendTail
        let (ended, end) = AsyncStream<Never>.makeStream()
        sendTail = Task {
            var waiting = ended.makeAsyncIterator()
            _ = await waiting.next()
        }
        defer { end.finish() }
        await earlier?.value
        let images = try await attachments(input.mentions)
        // The wait and the read may have taken a while.
        try requireRunning()
        let wasAwaiting = awaitingTurn
        let working = mapper.turnIsRunning || wasAwaiting
        let isNew = sent.insert(input.clientId)
        awaitingTurn = !mapper.turnIsRunning
        let hadClear = wroteClear
        // Only a clear that starts the turn can be what the first init answers. Set before the
        // write, because the process may answer before the write returns.
        if !working, isClear(input.text) { wroteClear = true }
        // Noted before the write too: the process may name the message before it returns.
        awaitAck(of: input.clientId)
        do {
            try await write(.user(uuid: input.clientId, text: input.text, images: images))
        } catch {
            awaitingTurn = wasAwaiting
            wroteClear = hadClear
            // Not sent: nothing the process says about that id is this message's. A write
            // that only timed out may still land, so its id stays: `timedOut("write")` means
            // "may not have been sent", never "send it again". Under a broker the same goes
            // for `notRunning`: the line may be journaled, and is repeated with its id.
            if !mayHaveLanded(error) { unacked[input.clientId] = nil }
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
        unacked[clientId] = nil
        emit([.inputState(clientId: clientId, .dropped)])
    }

    /// A message was written: until the process names it, the journal must keep its record.
    func awaitAck(of id: UUID) {
        guard unacked.count < ClaudeSentMessages.limit else { return }
        unacked[id] = results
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

    // MARK: Control requests

    /// Sends one control request and waits for its answer, at most `timeout` (the session's
    /// `requestTimeout` when nil) of awake time (`awake`): time the Mac slept does not count. Throws `timedOut(<subtype>)`,
    /// `refused(<the CLI's error code>)`, or what the session ended with. Under a broker the
    /// time counts from when the line was written: the write has the transport's own
    /// deadline, which may be longer than the request's.
    func control(_ message: ClaudeOutbound, timeout: Duration? = nil, id given: String? = nil) async throws(AgentFailure)
        -> JSONValue {
        let id = given ?? correlator.next()
        let wait = Self.seconds(timeout ?? requestTimeout)
        let deadline = durable == nil ? awake.now().addingTimeInterval(wait) : Date.distantFuture
        guard correlator.open(id, name: message.name, deadline: deadline) else { throw .refused("too many requests") }
        do {
            try await write(message, requestId: id)
        } catch {
            correlator.discard(id)
            throw error
        }
        if durable != nil { correlator.extend(id, to: awake.now().addingTimeInterval(wait)) }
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
    ///
    /// `digest` is of the CLI's request line, for an answer: see `writeId`.
    func write(_ message: ClaudeOutbound, requestId: String = "", digest: String = "") async throws(AgentFailure) {
        guard !inputStuck else { throw .timedOut(Self.writeStep) }
        let line = message.line(requestId: requestId)
        if let durable {
            let id = Self.writeId(message.writeKey(requestId: requestId), digest: digest)
            return try await write(line, id: id, named: message.name, to: durable)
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
            // A write that fails because the session was stopped for cause fails with the
            // cause: a stop releases the writes that were stuck, whichever timed out first.
            throw failure ?? .notRunning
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
            while self.expire() {
                try? await Task.sleep(for: tick)
            }
        }
    }

    /// Fails the requests past their deadline. False once none is open: the watchdog ends.
    private func expire() -> Bool {
        let late = correlator.expire(at: awake.now())
        if late > 0 { note("requests timed out: \(late)") }
        guard correlator.isEmpty else { return true }
        watchdog = nil
        return false
    }
}
