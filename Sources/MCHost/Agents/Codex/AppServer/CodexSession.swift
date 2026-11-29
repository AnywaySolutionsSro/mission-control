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
/// - **Writes and `stop()`** are bounded in real time too (`writeTimeout`, `stopWait`): a
///   process that stopped reading its input ends the session instead of holding a caller.
/// - **Bounded.** Events wait in an `AgentEventQueue`; while it is full no line is read.
/// - **Restore.** Over a transport that attached to a process that was already running,
///   `start()` sends nothing: it folds the journal (`CodexSession+Restore.swift`).
/// - **Under a broker** (`DurableTransport`) the process outlives the host: writes carry
///   ids, the session can let go of the process, and an end of the stream without `exited`
///   is not an exit (`CodexSession+Durable.swift`).
///
/// Every line of the process is untrusted. Logs name counts and codes, never its text.
public actor CodexSession: AgentSession {
    enum Phase: Sendable, Equatable {
        case idle, starting, running, ended
    }

    /// What `stop()` gives the process to exit after its input closed.
    static let stopGrace: Duration = .seconds(5)
    /// Events that may wait for the consumer before the session stops reading lines.
    static let maxQueuedEvents = 4_096
    /// Refusals that may wait to be written. A process that reads its input never has that
    /// many waiting: one more ends the session, so no request is left without its "no" unseen.
    static let maxUnsentReplies = 256
    /// `AgentNotice.warning` codes, not text for a reader.
    static let unresponsiveWarning = "unresponsive"
    /// The broker that holds the process was lost, or a stop got no exit from it: the
    /// session ended, and what the process does is not known.
    static let brokerLostWarning = "broker-lost"
    /// A request of app-server's that this host will not answer: the user is told once.
    static let unanswerableRequestWarning = "unanswerable-request"
    static let extraDirectoriesWarning = "codex-extra-directories-ignored"
    static let mentionsAsTextWarning = "codex-mentions-sent-as-text"
    /// The step `timedOut` names when a write did not return.
    static let writeStep = "write"
    static let threadLoadMethods: Set = ["thread/start", "thread/resume"]
    static let resolvedMethod = "serverRequest/resolved"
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
    /// The transport again, when its process runs under a broker and outlives this host.
    let durable: (any DurableTransport)?
    let clock: @Sendable () -> Date
    let requestTimeout: Duration
    /// How long one write may take, in real time.
    let writeTimeout: Duration
    /// How long `stop()` waits for an interrupted turn to end, on the clock and in real time.
    let stopWait: Duration
    /// How long a refusal that could not be written waits before it is tried again.
    let refusalRetry: Duration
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
    private var isRefusing = false
    /// A write did not return in `writeTimeout`: no further write is tried.
    var inputStuck = false
    /// Requests whose answer is being written, and whether Codex closed them meanwhile.
    var answering: [String: Bool] = [:]
    /// The thread a resume asked for, and why the thread's reply was not accepted.
    var resumedThread: String?
    var threadFailure: AgentFailure?
    var warnedAboutMentions = false
    /// What a journal that is being folded has said so far. While `restoring.folding`,
    /// nothing is written.
    var restoring = Restoring()
    /// The requests an earlier host wrote that the journal holds no answer to, by id, with
    /// the method of those whose answer the session reads.
    var journaled: [Int64: String] = [:]
    /// The refusals a fold found no answer to, oldest first, and whether one could not be kept.
    var owed: [JSONRPCMessage] = []
    var owedOverflowed = false
    /// The requests that were answered, by this session or in the journal it was restored from.
    var closed = CodexRecentIds(limit: CodexSession.maxClosedRequests)
    /// A digest of the line of each recent request of app-server's, by id: part of the id
    /// its answer is written under.
    var requestDigests = CodexRecentTable<String>(limit: CodexSession.maxClosedRequests)
    /// Answers whose write may have reached the process, by request: only the same answer
    /// is written again.
    var pendingAnswers: [String: JSONValue] = [:]
    /// Where in the journal each open request of app-server's is: a cut stays before the oldest.
    var openSeqs: [String: Int64] = [:]
    /// The broker says its journal is full, and `journal-cut` was said.
    var journalIsFull = false
    var toldJournalCut = false
    /// `history-incomplete` was raised: it is raised once.
    private var toldIncomplete = false
    /// How many events were emitted so far.
    var emitted = 0
    /// The last place in the journal at which the session was at rest, the number the
    /// journal was last cut at, the record a fold found the handshake ends with, and the
    /// highest number a fold covered.
    var rest: CodexRestPoint?
    var cutThrough: Int64 = 0
    var pinSeq: Int64 = 0
    var foldedThrough: Int64 = 0
    var journalWatch: Task<Void, Never>?
    var gapWatch: Task<Void, Never>?
    /// The session let go of a process that runs on: nothing ended, and there is no exit.
    var released = false
    /// `stop()` began: the consumer no longer holds the reading back (`publish`).
    private var isDraining = false
    /// One message or interrupt is sent at a time; the others wait here, in order.
    var sending = false
    var waitingSenders: [CheckedContinuation<Void, Never>] = []
    var watchdog: Task<Void, Never>?
    private(set) var exit: AgentExit?
    private(set) var pump: Task<Void, Never>?
    private var stopping: Task<AgentExit, Never>?
    /// The one shutdown has begun.
    var isStopping: Bool { stopping != nil }
    private var counts: [String: Int] = [:]

    /// `clock` is what request deadlines are measured on. `hooksEnabled` must be what the
    /// transport was launched with (`make` keeps the two together). `log` gets counts and codes.
    public init(
        spec: AgentLaunchSpec, transport: any AgentTransport, clock: @escaping @Sendable () -> Date,
        requestTimeout: Duration = .seconds(30), writeTimeout: Duration = .seconds(10), stopWait: Duration = .seconds(5),
        hooksEnabled: Bool = true, log: @escaping @Sendable (String) -> Void
    ) {
        self.spec = spec
        self.transport = transport
        durable = transport as? any DurableTransport
        self.clock = clock
        self.requestTimeout = requestTimeout
        self.writeTimeout = writeTimeout
        self.stopWait = stopWait
        refusalRetry = min(max(requestTimeout / 8, Self.minTick), Self.maxTick) * 10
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
        events = AsyncStream(unfolding: { await queue.next() }, onCancel: { queue.abandon() })
        // A consumer that cancels takes the process with it, through the one shutdown. A
        // process under a broker is let go of instead: it outlives its host on purpose.
        queue.whenAbandoned { [weak self] in
            Task { await self?.abandoned() }
        }
    }

    /// A session over a transport made for `spec`: the launch line of `CodexLaunch`, and an
    /// environment scrubbed of every API key and of `CODEX_HOME` (`AgentEnvironment.scrubbed`)
    /// whatever the caller passed.
    public static func make(
        spec: AgentLaunchSpec, makeTransport: @Sendable (TransportSpec) -> any AgentTransport,
        clock: @escaping @Sendable () -> Date, requestTimeout: Duration = .seconds(30), writeTimeout: Duration = .seconds(10),
        stopWait: Duration = .seconds(5), hooksEnabled: Bool = true, log: @escaping @Sendable (String) -> Void
    ) -> CodexSession {
        let launch = CodexLaunch.transportSpec(spec, hooksEnabled: hooksEnabled)
        let scrubbed = TransportSpec(
            executable: launch.executable, arguments: launch.arguments,
            environment: AgentEnvironment.scrubbed(launch.environment, path: nil), workingDirectory: launch.workingDirectory)
        return CodexSession(
            spec: spec, transport: makeTransport(scrubbed), clock: clock, requestTimeout: requestTimeout,
            writeTimeout: writeTimeout, stopWait: stopWait, hooksEnabled: hooksEnabled, log: log)
    }

    // MARK: Start

    /// Checks the launch spec, spawns the process and completes the handshake. `ready` and
    /// `metrics` are emitted when the thread's reply is read, `catalog` and `limits` at the
    /// end. A spec that cannot be started from spawns nothing. A transport that attached to
    /// a process that was already running is asked for its replay first: the session is
    /// then restored from it, nothing is sent, and the live stream is read only after the
    /// last record. On a later failure the process is stopped before this throws; a process
    /// that was already running is let go of instead (`refuseStart`).
    public func start() async throws(AgentFailure) {
        guard phase == .idle else { throw .refused("already started") }
        phase = .starting
        try checkLaunch()
        let lines: AsyncStream<TransportEvent>
        do {
            lines = try transport.start()
        } catch {
            note("launch failed")
            ended(Self.lostExit)
            throw .launchFailed("spawn")
        }
        // Until the transport says it launched the process, it may have been running before.
        var attached = true
        do {
            let replay = try await journaledReplay()
            attached = replay != nil
            if let replay {
                try fold(replay)
                // A process the journal says has exited is asked and read no more.
                if phase == .running {
                    settle()
                    pump = Task { await self.run(lines) }
                    await secure(through: pinSeq)
                }
            } else {
                pump = Task { await self.run(lines) }
                try await handshake()
                await secure(through: nil)
            }
        } catch {
            throw await refuseStart(error, attached: attached, lines)
        }
    }

    /// The launch spec must be one a session can start from, or nothing is spawned or
    /// restored: the session ends at once, and the event stream with `exited`.
    func checkLaunch() throws(AgentFailure) {
        do {
            resumedThread = try launchedThread()
        } catch {
            note("launch refused: \(Self.code(of: error))")
            ended(Self.lostExit)
            throw error
        }
    }

    /// A start that failed. What `start()` throws is returned: a process that went away
    /// under the start is said as that, not as what the call says.
    /// - A process this start launched is stopped.
    /// - A process that was already running (`attached`) is stopped only when it must not
    ///   run at all (`mustStop`). For any other failure the session lets go of it
    ///   (`detach`): that this host cannot restore it is no reason to end what may be a
    ///   running turn.
    func refuseStart(_ error: AgentFailure, attached: Bool, _ lines: AsyncStream<TransportEvent>) async -> AgentFailure {
        let reason: AgentFailure = error == .notRunning ? .handshakeFailed("process ended") : error
        let stops = Self.mustStop(reason)
        if stops { failure = reason }
        note("handshake failed: \(Self.code(of: reason))")
        guard !attached || stops else {
            await detach()
            return reason
        }
        // The stream is read to its end: only `exited` on it says that the process ended.
        if pump == nil, phase != .ended { pump = Task { await self.run(lines) } }
        await halt(interruptFirst: false, grace: .zero)
        return reason
    }

    /// The failures after which a process that was already running is stopped: an account
    /// that would be billed per token, and a thread in a sandbox Octopod never asks for.
    static func mustStop(_ error: AgentFailure) -> Bool {
        error == .apiKeyInUse || error == .refused(sandboxNotLaunched)
    }

    // MARK: Lines

    /// Reads the transport to its end. Before each line it waits for room in the event queue.
    private func run(_ lines: AsyncStream<TransportEvent>) async {
        for await event in lines {
            await queue.room()
            switch event {
            case .line(let data):
                received(data)
                await lineHandled()
            case .oversizedLine(let bytes): dropped(bytes: bytes)
            case .exited(let exit): await processExited(exit)
            }
        }
        // A stream that ends without `exited`: the transport still knows how its process
        // ended. Not so under a broker: there it says nothing about the process. Either this
        // host let go of it, or the broker was lost, and the transport says which.
        guard let durable else {
            if exit == nil { ended(await transport.stop(grace: .zero)) }
            return
        }
        letGo(lost: await durable.failure() != nil)
    }

    /// A line of the process that was too long to keep, live or in a journal. It is shown
    /// where it was, and the first one also says that the history is incomplete.
    func dropped(bytes: Int) {
        count("oversized")
        publish([.notice(.oversizedLine(max(0, bytes)))] + incomplete())
    }

    /// `history-incomplete`, the first time: lines of the process are gone for good.
    func incomplete() -> [AgentEvent] {
        guard !toldIncomplete else { return [] }
        toldIncomplete = true
        return [.notice(.warning(Self.incompleteHistoryWarning))]
    }

    /// One line of the process. `time` is when a journal took it; a live line has the clock's.
    func received(_ data: Data, at time: Date? = nil) {
        guard let message = JSONRPCMessage.decode(data) else { return count("undecodable") }
        // A session stopped for cause shows nothing more of its process.
        guard failure == nil else { return }
        switch message {
        case .result(let id, let value): answered(id, .result(value))
        case .error(let id?, let code, let text): answered(id, .error(code: code, message: text))
        case .error(nil, _, _): count("error-without-id")
        case .notification(let method, let params):
            guard admit(method, params) else { return }
            if method == Self.resolvedMethod { closedByCodex(params) }
            mapped(message, at: time)
        case .request(let id, _, _):
            // The answer's write id is made from this very line, so it is the same for
            // every host that reads the line, live or from the journal.
            requestDigests.set(Self.idText(id), Self.digest(of: data))
            mapped(message, at: time)
        }
    }

    /// Codex closed a request whose answer is still being written: if that write fails, the
    /// request is not shown again.
    private func closedByCodex(_ params: JSONValue) {
        guard let key = JSONRPCID.decode(params["requestId"]).flatMap(CodexEventMapper.requestKey), answering[key] != nil else { return }
        answering[key] = true
    }

    /// The answer to one of Octopod's requests: one a caller of this session waits for, or
    /// one an earlier host wrote (`journaled`). The second kind has no waiter. Its answer is
    /// read for what the session keeps of it: the turn a `turn/start` began and, while a
    /// journal is folded, the handshake (`journaledReply`).
    private func answered(_ id: JSONRPCID, _ reply: RPCCorrelator.Reply) {
        guard case .number(let number) = id else { return count("unexpected-response") }
        if let method = correlator.resolve(number, reply) {
            if method == Self.turnStartMethod { turnStartAnswered(reply) }
            if Self.threadLoadMethods.contains(method), case .result(let opened) = reply { threadLoaded(opened) }
        } else if let method = journaled.removeValue(forKey: number) {
            if method == Self.turnStartMethod { turnStartAnswered(reply) }
            journaledReply(method, reply)
        } else if !restoring.folding {
            // In a journal an answer without its request is one whose request a gap holds.
            count("unexpected-response")
        }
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
    /// mapper queued for requests it does not show are handed to the refusal writer.
    private func mapped(_ message: JSONRPCMessage, at time: Date?) {
        count(message.isRequest ? "request" : "notification")
        publish(mapper.map(message, at: time ?? clock()))
        refuse(mapper.takeReplies())
    }

    /// Queues refusals and makes sure they are being written. They go out from a task of
    /// their own, one after the other: a process that does not read its input must not stop
    /// the reading of its output. More than `maxUnsentReplies` waiting ends the session
    /// rather than leave a request without its answer unnoticed. While a journal is folded
    /// nothing is written: the refusals are owed until the fold is through (`owe`).
    func refuse(_ replies: [JSONRPCMessage]) {
        guard !replies.isEmpty else { return }
        guard !restoring.folding else { return owe(replies) }
        guard unsentReplies.count + replies.count <= Self.maxUnsentReplies else { return unresponsive() }
        unsentReplies += replies
        guard !isRefusing else { return }
        isRefusing = true
        Task { await self.writeRefusals() }
    }

    /// Writes the waiting refusals, oldest first. A write that fails while the process lives
    /// is tried again after `refusalRetry`; a refusal the transport can never carry is
    /// dropped and counted. It ends with the session.
    private func writeRefusals() async {
        while let reply = unsentReplies.first, phase != .ended, failure == nil {
            do {
                try await write(reply, name: "refusal")
                count("refused-request")
            } catch {
                guard case .refused = error else {
                    try? await Task.sleep(for: refusalRetry)
                    continue
                }
                count("refusal-dropped")
            }
            // The end of the session empties the list.
            unsentReplies = Array(unsentReplies.dropFirst())
        }
        isRefusing = false
    }

    /// The process no longer reads its input (a write did not return in `writeTimeout`, or
    /// more refusals wait than `maxUnsentReplies`): the user is told, and the session is
    /// stopped for good. Every waiting and later call throws `timedOut("write")`.
    func unresponsive() {
        guard failure == nil else { return }
        inputStuck = true
        publish([.notice(.warning(Self.unresponsiveWarning))])
        fail(.timedOut(Self.writeStep))
    }

    /// Stops the session for good: `reason` is what every waiting and later call throws.
    private func fail(_ reason: AgentFailure) {
        failure = reason
        note("stopped: \(Self.code(of: reason))")
        correlator.failAll(reason)
        // A fold stops nothing itself: whoever folds ends the session when the fold throws.
        if !restoring.folding { Task { await self.halt(interruptFirst: false, grace: .zero) } }
    }

    /// Sends events to the consumer and keeps what the session itself needs of them: the
    /// requests that are open, the turn that runs, and who started it.
    func publish(_ events: [AgentEvent]) {
        let tracked = events.map(track)
        // Once `stop()` began the consumer no longer holds the reading back. Everything is
        // still told while there is room; past it, streamed text and rows are left out.
        guard isDraining, queue.count >= Self.maxQueuedEvents else {
            emitted += tracked.count
            return queue.append(tracked)
        }
        let kept = tracked.filter(Self.isKeptWhenFull)
        for _ in kept.count..<tracked.count { count("dropped-after-stop") }
        emitted += kept.count
        queue.append(kept)
    }

    /// What is told even when the queue is full after `stop()` began: everything but
    /// streamed text and rows. A row that closes a tool call is kept.
    private static func isKeptWhenFull(_ event: AgentEvent) -> Bool {
        switch event {
        case .textDelta: return false
        case .item(let item):
            guard case .toolCall(let call) = item.kind else { return false }
            return call.status != .running
        default: return true
        }
    }

    private func track(_ event: AgentEvent) -> AgentEvent {
        switch event {
        case .approval(let request):
            shown[request.id.raw] = request
            reopened(request.id.raw)
        case .approvalCancelled(let id):
            shown[id.raw] = nil
            pendingAnswers[id.raw] = nil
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
    /// process with `stopGrace`. Safe to call at any time and more than once. Nothing in it
    /// waits on the process without a bound in real time, and the transport is always stopped.
    public func stop() async -> AgentExit {
        await halt(interruptFirst: true, grace: Self.stopGrace)
    }

    /// One shutdown, whoever asks: later callers get the same exit.
    @discardableResult
    func halt(interruptFirst: Bool, grace: Duration) async -> AgentExit {
        await shutdown { await self.shutDown(interruptFirst: interruptFirst, grace: grace) }
    }

    /// Runs `end` unless an end is already under way: then that one's result is returned.
    func shutdown(_ end: @escaping @Sendable () async -> AgentExit) async -> AgentExit {
        if let stopping { return await stopping.value }
        let task = Task { await end() }
        stopping = task
        return await task.value
    }

    /// `stop()` began: the consumer no longer holds the reading back.
    func drain() {
        isDraining = true
        queue.drain()
    }

    private func shutDown(interruptFirst: Bool, grace: Duration) async -> AgentExit {
        // From here on a consumer that is behind no longer holds the reading back, so the
        // interrupted turn's end is read even when nobody takes events.
        drain()
        if interruptFirst, phase == .running, let turn = currentTurnId {
            // The interrupt goes out in its own task: its write and its answer are not waited for.
            Task { _ = await self.call(.turnInterrupt(threadId: self.thread, turnId: turn), timeout: self.stopWait) }
            let deadline = clock().addingTimeInterval(Self.seconds(stopWait))
            let realDeadline = ContinuousClock.now + stopWait
            while phase == .running, currentTurnId != nil, clock() < deadline, ContinuousClock.now < realDeadline {
                try? await Task.sleep(for: tick)
            }
        }
        let reported = await transport.stop(grace: grace)
        // The pump delivers `exited` when the transport's stream ends.
        await pump?.value
        // Under a broker, what `stop` returns is no proof that the process ended: only
        // `exited` on the stream is. Without it the session has lost the process.
        guard let durable else { return ended(reported) }
        return letGo(lost: await durable.failure() != nil)
    }

    /// The process is gone: every waiter fails, every open request is withdrawn, the turn
    /// ends, and `exited` is the last event. The first exit reported stands.
    @discardableResult
    func ended(_ reported: AgentExit) -> AgentExit {
        if let exit { return exit }
        let cleaned = AgentExit(
            status: reported.status, signal: reported.signal, reason: reported.reason,
            stderrTail: CodexShown.tail(reported.stderrTail, maxBytes: CodexEventMapper.maxStderrBytes), lost: reported.lost)
        exit = cleaned
        phase = .ended
        journalWatch?.cancel()
        gapWatch?.cancel()
        correlator.failAll(failure ?? .notRunning)
        publish((cleaned.lost > 0 ? incomplete() : []) + mapper.processEnded(reported, at: clock()))
        // Logged before the events end: whoever saw `exited` finds the summary written.
        let seen = counts.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " ")
        note("exited: \(cleaned.reason.rawValue)" + (seen.isEmpty ? "" : " lines: " + seen))
        queue.finish()
        shown = [:]
        startingTurnId = nil
        unsentReplies = []
        journaled = [:]
        pendingAnswers = [:]
        // Whoever waited to send finds the session ended.
        for sender in waitingSenders { sender.resume() }
        waitingSenders = []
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
    func count(_ kind: String) {
        counts[kind, default: 0] += 1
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
