import Foundation
import MCProtocol

/// One `codex app-server`, driven over JSON-RPC through an `AgentTransport` (spec §4.3, §13).
///
/// - **Handshake.** `start()` runs `initialize`, `initialized`, `account/read`, then loads
///   the thread (`CodexSession+Handshake.swift`). The version must be the supported minor
///   and the account the ChatGPT subscription, or the process is stopped.
/// - **Folder trust.** A folder is loaded writable only when the launch spec says it is
///   trusted and Codex's own `config/read` confirms it. Otherwise the thread and every turn
///   are read-only and ask before everything, and bypass is refused (spec §7.3).
/// - **Approvals** go out only as the answer to a request the live process sent and that is
///   still open, once (`CodexSession+Requests.swift`). Nothing here answers a request by
///   itself, except to refuse one that cannot be shown.
/// - **Requests** of Octopod's each have a deadline on the injected clock. A timeout fails
///   that call and never ends the session.
/// - **Bounded.** Events wait in an `AgentEventQueue`; while it is full no line is read.
///
/// Every line of the process is untrusted. Logs name counts and codes, never its text.
public actor CodexSession: AgentSession {
    enum Phase: Sendable, Equatable {
        case idle, starting, running, ended
    }

    /// How long `stop()` waits for an interrupted turn to end, and what it gives the process
    /// to exit after its input closed.
    static let stopWait: Duration = .seconds(5)
    static let stopGrace: Duration = .seconds(5)
    /// Events that may wait for the consumer before the session stops reading lines.
    static let maxQueuedEvents = 4_096
    /// Refusals that could not be written yet; past that the oldest is dropped.
    static let maxUnsentReplies = 256
    /// How long a refusal that could not be written waits before it is tried again.
    static let refusalRetry: Duration = .seconds(1)
    static let maxTick: Duration = .milliseconds(100)
    static let minTick: Duration = .milliseconds(1)
    /// How the process "ended" when the transport never ran it, or lost it without saying how.
    static let lostExit = AgentExit(status: nil, signal: nil, reason: .crashed, stderrTail: "")
    /// `account.type` and `authMode` of the ChatGPT subscription: the only account a session runs on.
    static let subscriptionAccount = "chatgpt"
    static let turnStartMethod = "turn/start"

    public nonisolated let events: AsyncStream<AgentEvent>

    let spec: AgentLaunchSpec
    let transport: any AgentTransport
    let clock: @Sendable () -> Date
    let requestTimeout: Duration
    let hooksEnabled: Bool
    let log: @Sendable (String) -> Void
    nonisolated let queue: AgentEventQueue
    /// How often the deadlines are checked against the clock.
    let tick: Duration
    /// The folder as Codex is told it: the thread's `cwd`, and where trust is looked up.
    let cwd: String

    var mapper: CodexEventMapper
    var correlator = RPCCorrelator()
    var phase = Phase.idle
    /// Why the session was stopped for good. Every later call throws it.
    var failure: AgentFailure?
    /// The spec says the folder is trusted and Codex confirmed it. False until then.
    var trusted = false
    var mode: PermissionMode
    /// What the next turn runs with: the spec's, else the thread's own.
    var model: String?
    var effort: String?
    /// The session's thread, once it is loaded.
    var thread = ""
    /// The turn a `turn/start` answered with, until its `turn/started` arrives.
    var startingTurnId: String?
    var lastStartedTurn: String?
    /// A `turn/start` of Octopod's was written and its turn has not begun.
    var awaitingOwnTurn = false
    var turnIsOurs = false
    /// The requests app-server waits on, as they were shown: what an answer is checked against.
    var shown: [String: ApprovalRequest] = [:]
    var unsentReplies: [JSONRPCMessage] = []
    private var refusalsHeldUntil: Date?
    /// One message or interrupt is sent at a time; the others wait here, in order.
    var sending = false
    var waitingSenders: [CheckedContinuation<Void, Never>] = []
    var watchdog: Task<Void, Never>?
    private var exit: AgentExit?
    private var pump: Task<Void, Never>?
    private var stopping: Task<AgentExit, Never>?
    private var counts: [String: Int] = [:]

    /// `clock` is what request deadlines are measured on. `hooksEnabled` must be what the
    /// transport was launched with (`make` keeps the two together). `log` gets counts and codes.
    public init(
        spec: AgentLaunchSpec, transport: any AgentTransport, clock: @escaping @Sendable () -> Date,
        requestTimeout: Duration = .seconds(30), hooksEnabled: Bool = true, log: @escaping @Sendable (String) -> Void
    ) {
        self.spec = spec
        self.transport = transport
        self.clock = clock
        self.requestTimeout = requestTimeout
        self.hooksEnabled = hooksEnabled
        self.log = log
        tick = min(max(requestTimeout / 8, Self.minTick), Self.maxTick)
        cwd = spec.workingDirectory.path
        mode = spec.mode
        model = spec.model
        effort = spec.effort
        mapper = CodexEventMapper(sessionId: spec.sessionId)
        let queue = AgentEventQueue(limit: Self.maxQueuedEvents)
        self.queue = queue
        // A consumer that cancels takes the process with it.
        events = AsyncStream(unfolding: { await queue.next() }, onCancel: {
            queue.abandon()
            Task { _ = await transport.stop(grace: Self.stopGrace) }
        })
    }

    /// A session over a transport made for `spec`: the launch line of `CodexLaunch`, and an
    /// environment scrubbed of every API key and of `CODEX_HOME` (`AgentEnvironment.scrubbed`)
    /// whatever the caller passed.
    public static func make(
        spec: AgentLaunchSpec, makeTransport: @Sendable (TransportSpec) -> any AgentTransport,
        clock: @escaping @Sendable () -> Date, requestTimeout: Duration = .seconds(30), hooksEnabled: Bool = true,
        log: @escaping @Sendable (String) -> Void
    ) -> CodexSession {
        let launch = CodexLaunch.transportSpec(spec, hooksEnabled: hooksEnabled)
        let scrubbed = TransportSpec(
            executable: launch.executable, arguments: launch.arguments,
            environment: AgentEnvironment.scrubbed(launch.environment, path: nil), workingDirectory: launch.workingDirectory)
        return CodexSession(
            spec: spec, transport: makeTransport(scrubbed), clock: clock, requestTimeout: requestTimeout,
            hooksEnabled: hooksEnabled, log: log)
    }

    // MARK: Start

    /// Spawns the process and completes the handshake, then emits `ready`, `metrics`,
    /// `catalog` and `limits`. On any failure the process is stopped before this throws.
    public func start() async throws(AgentFailure) {
        guard phase == .idle else { throw .refused("already started") }
        phase = .starting
        let lines: AsyncStream<TransportEvent>
        do {
            lines = try transport.start()
        } catch {
            note("launch failed")
            ended(Self.lostExit)
            throw .launchFailed("spawn")
        }
        pump = Task { await self.run(lines) }
        do {
            try await handshake()
        } catch {
            // The process went away under the handshake: say that, not what the call says.
            let reason: AgentFailure = error == .notRunning ? .handshakeFailed("process ended") : error
            if reason == .apiKeyInUse { failure = reason }
            note("handshake failed: \(Self.code(of: reason))")
            await halt(interruptFirst: false, grace: .zero)
            throw reason
        }
    }

    // MARK: Lines

    /// Reads the transport to its end. Before each line it waits for room in the event queue.
    private func run(_ lines: AsyncStream<TransportEvent>) async {
        for await event in lines {
            await queue.room()
            switch event {
            case .line(let data): await received(data)
            case .oversizedLine(let bytes):
                count("oversized")
                publish([.notice(.oversizedLine(max(0, bytes)))])
            case .exited(let exit): ended(exit)
            }
        }
        // A stream that ends without `exited`: the process is gone all the same.
        ended(Self.lostExit)
    }

    private func received(_ data: Data) async {
        guard let message = JSONRPCMessage.decode(data) else { return count("undecodable") }
        // A session stopped for cause shows nothing more of its process.
        guard failure == nil else { return }
        switch message {
        case .result(let id, let value): answered(id, .result(value))
        case .error(let id?, let code, let text): answered(id, .error(code: code, message: text))
        case .error(nil, _, _): count("error-without-id")
        case .notification(let method, let params):
            guard admit(method, params) else { return }
            await mapped(message)
        case .request: await mapped(message)
        }
    }

    /// The answer to one of Octopod's requests.
    private func answered(_ id: JSONRPCID, _ reply: RPCCorrelator.Reply) {
        guard case .number(let number) = id, let method = correlator.resolve(number, reply) else {
            return count("unexpected-response")
        }
        if method == Self.turnStartMethod { turnStartAnswered(reply) }
    }

    /// What a `turn/start` was answered with is noted here, in line order, and not when the
    /// caller wakes up: the lines after it are read first. Its turn is the one a message
    /// sent right after steers, unless that turn was already seen to start. A refused
    /// `turn/start` starts nothing, so a turn that follows it is not Octopod's.
    private func turnStartAnswered(_ reply: RPCCorrelator.Reply) {
        guard case .result(let value) = reply else {
            awaitingOwnTurn = false
            return
        }
        if let turn = WireField.id(value["turn"], "id"), CodexEventMapper.isItemId(turn), turn != lastStartedTurn {
            startingTurnId = turn
        }
    }

    /// `account/updated` must keep naming the subscription. Any other way of signing in
    /// (an API key above all) stops the session at once. A signed-out account is not a
    /// way of paying: the turn's own `unauthorized` error says so.
    private func admit(_ method: String, _ params: JSONValue) -> Bool {
        guard method == "account/updated", let authMode = WireField.string(params, "authMode"),
              authMode != Self.subscriptionAccount
        else { return true }
        fail(.apiKeyInUse)
        return false
    }

    /// One notification or request of app-server's, through the mapper. The refusals the
    /// mapper queued for requests it does not show are written right after.
    private func mapped(_ message: JSONRPCMessage) async {
        count(message.isRequest ? "request" : "notification")
        publish(mapper.map(message, at: clock()))
        await writeRefusals()
    }

    /// Writes the mapper's refusals, oldest first. One that cannot be written is kept and
    /// tried again with a later line, so a request that is not shown is not left without its
    /// "no" while the process can be written to. After a failed write nothing is tried for
    /// `refusalRetry`: a failing write is slow, and it must not hold every line back.
    private func writeRefusals() async {
        unsentReplies += mapper.takeReplies()
        if unsentReplies.count > Self.maxUnsentReplies { unsentReplies.removeFirst(unsentReplies.count - Self.maxUnsentReplies) }
        let now = clock()
        guard !unsentReplies.isEmpty, refusalsHeldUntil.map({ now >= $0 }) ?? true else { return }
        refusalsHeldUntil = nil
        var written = 0
        for reply in unsentReplies {
            guard (try? await write(reply, name: "refusal")) != nil else {
                refusalsHeldUntil = now.addingTimeInterval(Self.seconds(Self.refusalRetry))
                break
            }
            written += 1
        }
        unsentReplies.removeFirst(min(written, unsentReplies.count))
        count("refused-request", by: written)
    }

    /// Stops the session for good: `reason` is what every waiting and later call throws.
    private func fail(_ reason: AgentFailure) {
        failure = reason
        note("stopped: \(Self.code(of: reason))")
        correlator.failAll(reason)
        Task { await self.halt(interruptFirst: false, grace: .zero) }
    }

    /// Sends events to the consumer and keeps what the session itself needs of them: the
    /// requests that are open, the turn that runs, and who started it.
    func publish(_ events: [AgentEvent]) {
        queue.append(events.map(track))
    }

    private func track(_ event: AgentEvent) -> AgentEvent {
        switch event {
        case .approval(let request): shown[request.id.raw] = request
        case .approvalCancelled(let id): shown[id.raw] = nil
        case .turnStarted(let id):
            lastStartedTurn = id
            startingTurnId = nil
            turnIsOurs = awaitingOwnTurn
            awaitingOwnTurn = false
        case .turnEnded(let end):
            // The mapper cannot tell who started a turn; the session wrote the `turn/start` or did not.
            let ours = turnIsOurs
            turnIsOurs = false
            return .turnEnded(TurnEnd(outcome: end.outcome, startedByAgent: !ours))
        default: break
        }
        return event
    }

    // MARK: Stop

    /// Interrupts a running turn and waits at most `stopWait` for it to end, then stops the
    /// process with `stopGrace`. Safe to call at any time and more than once.
    public func stop() async -> AgentExit {
        await halt(interruptFirst: true, grace: Self.stopGrace)
    }

    /// One shutdown, whoever asks: later callers get the same exit.
    @discardableResult
    private func halt(interruptFirst: Bool, grace: Duration) async -> AgentExit {
        if let stopping { return await stopping.value }
        let task = Task { await self.shutDown(interruptFirst: interruptFirst, grace: grace) }
        stopping = task
        return await task.value
    }

    private func shutDown(interruptFirst: Bool, grace: Duration) async -> AgentExit {
        if interruptFirst, phase == .running, let turn = currentTurnId {
            let deadline = clock().addingTimeInterval(Self.seconds(Self.stopWait))
            _ = await call(.turnInterrupt(threadId: thread, turnId: turn), timeout: Self.stopWait)
            while phase == .running, currentTurnId != nil, clock() < deadline {
                try? await Task.sleep(for: tick)
            }
        }
        queue.drain()
        let reported = await transport.stop(grace: grace)
        // The pump delivers `exited` when the transport's stream ends.
        await pump?.value
        return ended(reported)
    }

    /// The process is gone: every waiter fails, every open request is withdrawn, the turn
    /// ends, and `exited` is the last event. The first exit reported stands.
    @discardableResult
    private func ended(_ reported: AgentExit) -> AgentExit {
        if let exit { return exit }
        let cleaned = AgentExit(
            status: reported.status, signal: reported.signal, reason: reported.reason,
            stderrTail: CodexShown.tail(reported.stderrTail, maxBytes: CodexEventMapper.maxStderrBytes))
        exit = cleaned
        phase = .ended
        correlator.failAll(failure ?? .notRunning)
        publish(mapper.processEnded(reported, at: clock()))
        queue.finish()
        shown = [:]
        startingTurnId = nil
        unsentReplies = []
        // Whoever waited to send finds the session ended.
        for sender in waitingSenders { sender.resume() }
        waitingSenders = []
        let seen = counts.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " ")
        note("exited: \(cleaned.reason.rawValue)" + (seen.isEmpty ? "" : " lines: " + seen))
        return cleaned
    }

    // MARK: State and the log

    /// The turn that runs, or the one a `turn/start` just answered with.
    var currentTurnId: String? {
        mapper.activeTurnId ?? startingTurnId
    }

    /// Throws what a call on a session that is not running must throw.
    func requireRunning() throws(AgentFailure) {
        if let failure { throw failure }
        guard phase == .running else { throw .notRunning }
    }

    /// Counts a kind of line for the log. The kinds are Octopod's own words.
    func count(_ kind: String, by amount: Int = 1) {
        guard amount > 0 else { return }
        counts[kind, default: 0] += amount
    }

    func note(_ text: String) {
        log("codex session \(spec.sessionId): \(text)")
    }

    /// A failure as a word for the log: never text of the agent's.
    static func code(of failure: AgentFailure) -> String {
        switch failure {
        case .notRunning: "not running"
        case .launchFailed(let step), .handshakeFailed(let step), .refused(let step), .unsupported(let step): step
        case .timedOut(let method): "timed out: " + method
        case .apiKeyInUse: "api key in use"
        case .versionUnsupported: "version unsupported"
        }
    }

    static func seconds(_ duration: Duration) -> TimeInterval {
        Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
    }
}

extension JSONRPCMessage {
    /// A request of app-server's, which waits for an answer.
    var isRequest: Bool {
        if case .request = self { true } else { false }
    }
}
