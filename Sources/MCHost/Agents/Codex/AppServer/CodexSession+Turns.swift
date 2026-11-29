import Foundation
import MCProtocol

/// What the host asks of a running session: messages, interrupts and settings, and the
/// JSON-RPC requests under them. Every value is checked before it reaches the wire, every
/// request has a deadline, and every turn carries its whole policy: Codex keeps the last
/// turn's mode otherwise (spec §4.3).
extension CodexSession {
    static let maxInputBytes = 1 << 20
    static let maxMentions = 64
    /// Messages and interrupts that may wait for the one being sent.
    static let maxWaitingSenders = 64
    /// What app-server answers a `turn/steer` that finds no turn to steer.
    static let noActiveTurnCode = -32_600
    static let noActiveTurnText = "no active turn"

    // MARK: Messages

    /// Starts a turn with the message, or hands it to the turn that runs (`turn/steer`). A
    /// steer that finds no turn is sent once more as a `turn/start`. Messages are sent one
    /// at a time, in the order they were given.
    public func send(_ input: AgentInput) async throws(AgentFailure) -> SendReceipt {
        try requireRunning()
        guard !input.queueForNextTurn else { throw .unsupported("queue for the next turn") }
        let parts = try self.parts(of: input)
        try await enter()
        defer { leave() }
        try requireRunning()
        let clientId = input.clientId.uuidString.lowercased()
        if let turn = currentTurnId {
            switch await call(.turnSteer(threadId: thread, expectedTurnId: turn, input: parts, clientId: clientId)) {
            case .result: return .injected
            case .failed(let failure): throw failure
            case .error(let code, let message):
                guard code == Self.noActiveTurnCode, message.contains(Self.noActiveTurnText) else { throw Self.refusal(code) }
                count("steer-found-no-turn")
            }
        }
        try await startTurn(parts, clientId: clientId)
        return .startedTurn
    }

    /// `turn/start` with the policy of the mode as it is now and of the folder's trust. An
    /// untrusted folder gets the read-only sandbox whatever the mode (`CodexLaunch.policy`).
    private func startTurn(_ parts: [CodexInput], clientId: String) async throws(AgentFailure) {
        guard let model else { throw .refused("no model") }
        let policy = CodexLaunch.policy(mode: mode, folderTrusted: trusted)
        let turn = CodexTurnParams(
            threadId: thread, input: parts, mode: policy.collaboration, approvalPolicy: policy.approval, sandbox: policy.sandbox,
            model: model, effort: effort, clientId: clientId)
        awaitingOwnTurn = true
        do {
            _ = try await request(.turnStart(turn))
        } catch {
            awaitingOwnTurn = false
            throw error
        }
    }

    /// The message as Codex's input parts: its text, and its image mentions as files inside
    /// the working directory. Other mentions ride in the text, as the user typed them.
    private func parts(of input: AgentInput) throws(AgentFailure) -> [CodexInput] {
        guard input.text.utf8.count <= Self.maxInputBytes, input.mentions.count <= Self.maxMentions else {
            throw .refused("message size")
        }
        var parts: [CodexInput] = input.text.isEmpty ? [] : [.text(input.text)]
        for mention in input.mentions where mention.kind == .image {
            guard let path = mention.path.flatMap(imagePath) else { throw .refused("mention path") }
            parts.append(.localImage(path: path))
        }
        guard !parts.isEmpty else { throw .refused("empty message") }
        return parts
    }

    /// `relative` under the working directory, or `nil` when it could name anything else:
    /// an absolute path, a `.` or `..` part, an empty part, or hidden characters. The path
    /// is not resolved here: the engine checks what a mention points at before it sends it.
    private func imagePath(_ relative: String) -> String? {
        let parts = relative.split(separator: "/", omittingEmptySubsequences: false)
        guard CodexShown.isClean(relative, maxLength: CodexShown.pathLength),
              !parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." })
        else { return nil }
        return cwd + "/" + relative
    }

    /// Codex cannot take back a message it was handed: a steer is part of its turn at once.
    public func cancelInput(_ clientId: UUID) async throws(AgentFailure) {
        try requireRunning()
        throw .unsupported("cancel input")
    }

    /// `turn/interrupt` for the turn that runs. With no turn there is nothing to interrupt.
    /// It waits its place behind a message that is being sent, so the turn that message
    /// starts is the one interrupted.
    public func interrupt() async throws(AgentFailure) {
        try requireRunning()
        try await enter()
        defer { leave() }
        try requireRunning()
        guard let turn = currentTurnId else { return }
        _ = try await request(.turnInterrupt(threadId: thread, turnId: turn))
    }

    // MARK: Settings

    /// Mode, model and effort are part of every `turn/start`: a change holds from the next
    /// turn on. Bypass is refused in a folder that is not trusted (spec §7.3).
    public func apply(_ change: SessionSettingsChange) async throws(AgentFailure) {
        try requireRunning()
        switch change {
        case .mode(let wanted):
            guard wanted != .bypass || trusted else { throw .refused(Self.untrustedFolder) }
            mode = wanted
        case .model(let name):
            guard LaunchRecord.isSafeOption(name) else { throw .refused("unsafe model") }
            model = name
        case .effort(let level):
            guard LaunchRecord.isSafeOption(level) else { throw .refused("unsafe effort") }
            effort = level
        case .thinkingTokens:
            throw .unsupported("thinking tokens")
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

    // MARK: One at a time

    /// Waits until no other message or interrupt is being sent. At most `maxWaitingSenders`
    /// wait; one more is refused.
    private func enter() async throws(AgentFailure) {
        guard sending else {
            sending = true
            return
        }
        guard waitingSenders.count < Self.maxWaitingSenders else { throw .refused("too many messages waiting") }
        await withCheckedContinuation { waitingSenders.append($0) }
    }

    /// Hands the turn to the next waiting sender, if there is one.
    private func leave() {
        if waitingSenders.isEmpty {
            sending = false
        } else {
            waitingSenders.removeFirst().resume()
        }
    }

    // MARK: Requests

    /// Sends one request and waits for its answer, at most `timeout` (the session's
    /// `requestTimeout` when nil) on the injected clock.
    func call(_ method: CodexMethod, timeout: Duration? = nil) async -> RPCCorrelator.Reply {
        let id = correlator.next()
        let deadline = clock().addingTimeInterval(Self.seconds(timeout ?? requestTimeout))
        guard correlator.open(id, name: method.name, deadline: deadline) else { return .failed(.refused("too many requests")) }
        do {
            try await write(.request(id: .number(id), method), name: method.name)
        } catch {
            correlator.discard(id)
            return .failed(error)
        }
        watch()
        return await withCheckedContinuation { correlator.await(id, $0) }
    }

    /// `call`, with anything but a result thrown: `timedOut(<method>)`, `refused` with
    /// app-server's error code (never its message), or what the session ended with.
    func request(_ method: CodexMethod) async throws(AgentFailure) -> JSONValue {
        switch await call(method) {
        case .result(let value): return value
        case .error(let code, _): throw Self.refusal(code)
        case .failed(let failure): throw failure
        }
    }

    static func refusal(_ code: Int) -> AgentFailure {
        .refused("rpc error \(code)")
    }

    /// Writes one line. A line the transport cannot carry is `refused`; any other failure
    /// means the process is not there.
    func write(_ message: JSONRPCMessage, name: String) async throws(AgentFailure) {
        let line = try Self.line(of: message)
        do {
            try await transport.write(line)
        } catch {
            note("write failed: \(name)")
            if case .lineTooLong = error { throw .refused("line too long") }
            throw .notRunning
        }
    }

    /// The message as one line. A value without a JSON form (an infinite number) is refused.
    static func line(of message: JSONRPCMessage) throws(AgentFailure) -> Data {
        guard let line = message.encoded() else { throw .refused("unencodable") }
        return line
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
        let late = correlator.expire(at: clock())
        if late > 0 { note("requests timed out: \(late)") }
        guard correlator.isEmpty else { return true }
        watchdog = nil
        return false
    }
}
